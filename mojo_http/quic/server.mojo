"""A worker's QUIC endpoint: one UDP socket, its connections, and the loop
that drives them.

The loop's work is synchronous (`QuicServer.step`): read every datagram
waiting, hand each to its connection (by Destination Connection ID; a new
one for a client's first Initial), run due timers, let the application
(HTTP/3, or a test's) act on each connection's streams, and send what the
connections have. The coroutine around it (`serve_quic`) only waits on the
socket until the next deadline, as the async envelope needs (rules 3, 6,
7: one loop, left by returning).

A client's first Initial must come in a datagram of at least 1200 bytes
(RFC 9000 14.1), and only QUIC v1 is spoken: other versions are dropped
(no Version Negotiation yet).
"""

from std.collections import Dict
from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.net.udp import NO_DATAGRAM, PEER_SIZE, UdpSocket
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED
from mojo_http.platform.clock import monotonic_ns
from mojo_http.tls.crypto import random_bytes

from .conn import CID_LEN, MIN_INITIAL_DATAGRAM, QuicConn
from .packet import FORM_LONG, HEADER_OK, INITIAL, Header, parse_header
from .protection import QUIC_V1

comptime QuicApp = def(Int) thin -> None
"""The application's turn on one connection (the address of its
`QuicConn`): read the streams with news (`events`), write answers."""

comptime _RECV_BUF = 65536
comptime _SEND_BUF = 1500
comptime _MAX_PER_STEP = 512
"""Datagrams read in one step before the rest wait for the next (the
other tasks on the worker get their turn)."""

comptime STEP_STOPPED = -1


@always_inline
def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _cid_key(addr: Int, n: Int) -> Int:
    """A connection ID of ours (CID_LEN bytes) as a table key; a client's
    first one, of any length, folded into one too."""
    var k = 0
    for i in range(n):
        k = (k * 1099511628211) ^ _byte(addr + i)
    return k ^ n


def _list_key(cid: List[UInt8]) -> Int:
    """By reference, so `cid` lives while it's read (runtime finding R3)."""
    return _cid_key(Int(cid.unsafe_ptr()), len(cid))


comptime ConnPtr = Pointer[QuicConn, MutUntrackedOrigin]


struct QuicServer(Movable):
    var sock: UdpSocket
    var config: Int
    """The TLS configuration (a TlsConfig's address, ALPN included)."""
    var app: QuicApp
    var conns: List[Int]
    """Each connection's address (heap)."""
    var by_cid: Dict[Int, Int]
    """Connection IDs (ours, and each client's first) to connections."""
    var recv_buf: List[UInt8]
    var send_buf: List[UInt8]
    var peer: List[UInt8]
    var stopping: Bool

    def __init__(out self, sock: UdpSocket, config: Int, app: QuicApp):
        self.sock = sock
        self.config = config
        self.app = app
        self.conns = List[Int]()
        self.by_cid = Dict[Int, Int]()
        self.recv_buf = List[UInt8](length=_RECV_BUF, fill=0)
        self.send_buf = List[UInt8](length=_SEND_BUF, fill=0)
        self.peer = List[UInt8](length=PEER_SIZE, fill=0)
        self.stopping = False

    def __deinit__(deinit self):
        for i in range(len(self.conns)):
            _free_conn(self.conns[i])

    def connection_count(self) -> Int:
        return len(self.conns)

    def _lookup(self, key: Int) -> Int:
        var found = self.by_cid.get(key)
        return found.value() if found else 0

    def _datagram(mut self, n: Int, now: Int):
        var data = Int(self.recv_buf.unsafe_ptr())
        var h = Header.empty()
        if parse_header(data, n, CID_LEN, h) != HEADER_OK:
            return
        var conn = self._lookup(_cid_key(data + h.dcid, h.dcid_len))
        if conn == 0:
            # Only a client's first Initial opens a connection.
            var first = _byte(data)
            if (first & FORM_LONG) == 0 or h.type != INITIAL or h.version != QUIC_V1:
                return
            if n < MIN_INITIAL_DATAGRAM or h.dcid_len < 8:
                return
            conn = self._accept(data, h, now)
            if conn == 0:
                return
        ConnPtr(unsafe_from_address=conn)[].on_datagram(data, n, now)

    def _accept(mut self, data: Int, h: Header, now: Int) -> Int:
        var scid = List[UInt8](length=CID_LEN, fill=0)
        if not random_bytes(Int(scid.unsafe_ptr()), CID_LEN):
            return 0
        var odcid = List[UInt8](capacity=h.dcid_len)
        for i in range(h.dcid_len):
            odcid.append(UInt8(_byte(data + h.dcid + i)))
        var client = List[UInt8](capacity=h.scid_len)
        for i in range(h.scid_len):
            client.append(UInt8(_byte(data + h.scid + i)))
        var conn = _new_conn(self.config, scid, odcid, client, self.peer, now)
        if conn == 0:
            return 0
        self.conns.append(conn)
        self.by_cid[_list_key(scid)] = conn
        self.by_cid[_list_key(odcid)] = conn
        return conn

    def step(mut self) -> Int:
        """One turn: STEP_STOPPED once stopping and every connection is
        gone, else the next deadline (0: none)."""
        var now = monotonic_ns()
        var count = 0
        while count < _MAX_PER_STEP:
            var n = self.sock.recv_from(Int(self.recv_buf.unsafe_ptr()), _RECV_BUF, Int(self.peer.unsafe_ptr()))
            if n < 0:
                break  # NO_DATAGRAM, or an error the next wait reports
            self._datagram(n, now)
            count += 1
        now = monotonic_ns()
        var i = 0
        while i < len(self.conns):
            var c = ConnPtr(unsafe_from_address=self.conns[i])
            if self.stopping:
                c[].close(0, 0, True)
            var due = c[].deadline()
            if due != 0 and due <= now:
                c[].on_timer(now)
            if not c[].is_closed():
                self.app(self.conns[i])
                c[].retire_done_streams()
                self._flush(c, now)
            if c[].is_closed():
                self._remove(i)
                continue
            i += 1
        if self.stopping and len(self.conns) == 0:
            return STEP_STOPPED
        var next = 0
        for k in range(len(self.conns)):
            var d = ConnPtr(unsafe_from_address=self.conns[k])[].deadline()
            if d != 0 and (next == 0 or d < next):
                next = d
        return next

    def _flush(mut self, c: ConnPtr, now: Int):
        var out = Int(self.send_buf.unsafe_ptr())
        var sent = 0
        while sent < 64:
            var n = c[].next_datagram(out, _SEND_BUF, now)
            if n <= 0:
                break
            _ = self.sock.send_to(out, n, Int(c[].peer.unsafe_ptr()))
            sent += 1

    def _remove(mut self, i: Int):
        var conn = self.conns[i]
        var c = ConnPtr(unsafe_from_address=conn)
        try:
            _ = self.by_cid.pop(_list_key(c[].scid))
            _ = self.by_cid.pop(_list_key(c[].odcid))
        except:
            pass
        _ = self.conns.pop(i)
        _free_conn(conn)


def _new_conn(config: Int, scid: List[UInt8], odcid: List[UInt8], client: List[UInt8], peer: List[UInt8], now: Int) -> Int:
    """A connection on the heap: its address, or 0."""
    try:
        var c = QuicConn(config, scid, odcid, client, peer, now)
        var mem = alloc(Layout[QuicConn].single())
        mem.unsafe_ptr().unsafe_write(c^)
        return Int(mem^.unsafe_leak())
    except:
        return 0


def _free_conn(conn: Int):
    var c = ConnPtr(unsafe_from_address=conn)
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[QuicConn].single()))


comptime ServerPtr = Pointer[QuicServer, MutUntrackedOrigin]


@no_inline
def _step(server: Int) -> Int:
    return ServerPtr(unsafe_from_address=server)[].step()


@no_inline
def _src(server: Int) -> Int:
    return ServerPtr(unsafe_from_address=server)[].sock.src


@no_inline
def _gen(server: Int) -> Int:
    return ServerPtr(unsafe_from_address=server)[].sock.gen


@always_inline
__async def serve_quic(server: Int) -> Int:
    """Drive the QuicServer at `server` until it stops (0), or its socket
    fails (the error)."""
    while True:
        var next = _step(server)
        if next == STEP_STOPPED:
            return 0
        var w = __await UdpSocket(_src(server), _gen(server)).wait(next if next != 0 else -1)
        if w == ERR_CANCELLED or w == ERR_CLOSED:
            return w
