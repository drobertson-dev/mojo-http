"""A worker's QUIC endpoint: one UDP socket, its connections, and the loop
that drives them.

The loop's work is synchronous (`QuicServer.step`): read every datagram
waiting, hand each to its connection (by Destination Connection ID; a new
one for a client's first Initial), run due timers, let the application
(HTTP/3, or a test's) act on each connection's streams, and send what the
connections have. The coroutine around it (`serve_quic`) only waits, as
the async envelope needs (rules 3, 6, 7: one loop, left by returning):
for a datagram, the next deadline, the application's tasks returning
(`joining`), or a `wake` (a handler wrote to a stream).

A client's first Initial must come in a datagram of at least 1200 bytes
(RFC 9000 14.1), and only QUIC v1 is spoken: other versions are dropped
(no Version Negotiation yet).

Address validation (RFC 9000 8.1, token.mojo): with `retry`, a client's
first Initial without a token of ours gets a Retry (stateless: a token
with its original Destination Connection ID), and only the Initial that
brings it back opens a connection, its address proven. Every connection
gives its client a NEW_TOKEN token once the handshake is confirmed; a
later connection from that address that presents it skips the Retry and
the amplification limit. A Retry token that doesn't open (forged, from
elsewhere, or older than 10 s) drops the Initial: the client won't take a
second Retry (8.1.2 lets the server drop it rather than close).
"""

from std.collections import Dict
from std.memory import alloc, dealloc, Layout, ThinAllocation

from std.sys.info import CompilationTarget

from mojo_http.net.udp import (
    GSO_MAX,
    GSO_SCRATCH_WORDS,
    GSO_UNSUPPORTED,
    IOV_SIZE,
    MMSG_SIZE,
    NO_DATAGRAM,
    PEER_SIZE,
    UdpSocket,
    batch_length,
)
from mojo_http.platform.clock import monotonic_ns
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import RawTask, exec_at, raw_done, raw_set_joiner
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_slot, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at
from mojo_http.tls.crypto import random_bytes

from .conn import CID_LEN, MIN_INITIAL_DATAGRAM, PMTU_MAX, STATE_CLOSED, QuicConn
from .packet import FORM_LONG, HEADER_OK, INITIAL, Header, parse_header
from .protection import QUIC_V1, TAG_LEN, retry_tag
from .token import TOKEN_BAD_RETRY, TOKEN_KEY_LEN, TOKEN_NEW, TOKEN_RETRY, TokenKey, make_token, open_token

comptime QuicApp = def(Int, Int) thin -> None
"""The application's turn on one connection: its context (`app_ctx`) and
the connection's address. It reads the streams with news and writes
answers."""
comptime QuicAppFree = def(Int, Int) thin -> None
"""The connection is going: let go of its `app_state`."""


def _no_app_free(app_ctx: Int, conn: Int):
    pass

comptime _RECV_BUF = 65536
comptime _SEND_BUF = PMTU_MAX
comptime _BATCH = 32
"""Datagrams one `recvmmsg` takes (Linux)."""
comptime _SLOT = 2048
"""Room for each of them: more than any datagram we accept (RECEIVE_MAX)."""
comptime _GSO_BYTES = 65000
"""The most one GSO send carries (an IP datagram's limit, less headers)."""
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


def _same(a: List[UInt8], addr: Int, n: Int) -> Bool:
    if len(a) != n:
        return False
    for i in range(n):
        if Int(a[i]) != _byte(addr + i):
            return False
    return True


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
    var draining: Bool
    """A graceful shutdown (`drain`): no new connections; the application
    closes each one once its requests are done (HTTP/3: GOAWAY first), and
    the loop stops when none is left."""
    var app_ctx: Int
    var app_free: QuicAppFree
    var executor: Int
    var notify: WaitToken
    """The loop's wait while it waits (rec 0 otherwise): `wake` ends it."""
    var joining: List[RawTask]
    """The application's tasks whose return should wake the loop."""
    var next_deadline: Int
    var gso: Bool
    """Linux's UDP GSO works here (until the kernel says otherwise)."""
    var rx_bufs: List[UInt8]
    var rx_peers: List[UInt8]
    var gso_scratch: List[Int]
    var rx_hdrs: List[UInt8]
    var rx_iovs: List[UInt8]
    var gso_buf: List[UInt8]
    var gso_sizes: List[Int]
    var retry: Bool
    """Validate every new client's address with a Retry first."""
    var token_key: TokenKey
    var token: List[UInt8]
    var token_odcid: List[UInt8]
    var token_rscid: List[UInt8]
    """Scratch for `_datagram`'s tokens."""

    def __init__(
        out self,
        sock: UdpSocket,
        config: Int,
        app: QuicApp,
        app_ctx: Int = 0,
        app_free: QuicAppFree = _no_app_free,
        retry: Bool = False,
        token_key: Int = 0,
    ):
        """`token_key`: TOKEN_KEY_LEN bytes every endpoint of the process
        shares (so a token works on any worker's); 0 for one of its own."""
        self.sock = sock
        self.retry = retry
        var key = List[UInt8](length=TOKEN_KEY_LEN, fill=0)
        if token_key != 0:
            for i in range(TOKEN_KEY_LEN):
                key[i] = UInt8(_byte(token_key + i))
        else:
            _ = random_bytes(Int(key.unsafe_ptr()), TOKEN_KEY_LEN)
        self.token_key = TokenKey(Int(key.unsafe_ptr()))
        _ = key^
        self.token = List[UInt8]()
        self.token_odcid = List[UInt8]()
        self.token_rscid = List[UInt8]()
        self.config = config
        self.app_ctx = app_ctx
        self.app_free = app_free
        self.executor = src_at(sock.src)[].executor
        self.notify = WaitToken(0, 0, 0)
        self.joining = List[RawTask]()
        self.next_deadline = 0
        self.gso = CompilationTarget.is_linux()
        var batch = _BATCH if CompilationTarget.is_linux() else 1
        self.rx_bufs = List[UInt8](length=batch * _SLOT, fill=0)
        self.rx_peers = List[UInt8](length=batch * PEER_SIZE, fill=0)
        self.gso_scratch = List[Int](length=GSO_SCRATCH_WORDS, fill=0)
        self.rx_hdrs = List[UInt8](length=batch * MMSG_SIZE, fill=0)
        self.rx_iovs = List[UInt8](length=batch * IOV_SIZE, fill=0)
        self.gso_buf = List[UInt8](length=_GSO_BYTES + _SEND_BUF if CompilationTarget.is_linux() else 0, fill=0)
        self.gso_sizes = List[Int]()
        self.app = app
        self.conns = List[Int]()
        self.by_cid = Dict[Int, Int]()
        self.recv_buf = List[UInt8](length=_RECV_BUF, fill=0)
        self.send_buf = List[UInt8](length=_SEND_BUF, fill=0)
        self.peer = List[UInt8](length=PEER_SIZE, fill=0)
        self.stopping = False
        self.draining = False

    def __deinit__(deinit self):
        for i in range(len(self.conns)):
            if ConnPtr(unsafe_from_address=self.conns[i])[].app_state != 0:
                self.app_free(self.app_ctx, self.conns[i])
            _free_conn(self.conns[i])

    def connection_count(self) -> Int:
        return len(self.conns)

    def _lookup(self, key: Int) -> Int:
        var found = self.by_cid.get(key)
        return found.value() if found else 0

    def _datagram(mut self, data: Int, n: Int, peer: Int, now: Int):
        var h = Header.empty()
        if parse_header(data, n, CID_LEN, h) != HEADER_OK:
            return
        var conn = self._lookup(_cid_key(data + h.dcid, h.dcid_len))
        if conn == 0:
            if self.draining:
                return  # shutting down: no new connections
            # Only a client's first Initial opens a connection.
            var first = _byte(data)
            if (first & FORM_LONG) == 0 or h.type != INITIAL or h.version != QUIC_V1:
                return
            if n < MIN_INITIAL_DATAGRAM or h.dcid_len < 8:
                return
            var kind = open_token(
                self.token_key, data + h.token, h.token_len, peer, now, self.token_odcid, self.token_rscid
            )
            if kind == TOKEN_RETRY and not _same(self.token_rscid, data + h.dcid, h.dcid_len):
                kind = TOKEN_BAD_RETRY  # not the ID that Retry gave
            if kind == TOKEN_BAD_RETRY:
                return
            if self.retry and kind != TOKEN_RETRY and kind != TOKEN_NEW:
                self._send_retry(data, h, peer, now)
                return
            if kind != TOKEN_RETRY:
                self.token_odcid.clear()
            conn = self._accept(data, h, peer, now, kind == TOKEN_RETRY or kind == TOKEN_NEW)
            if conn == 0:
                return
        ConnPtr(unsafe_from_address=conn)[].on_datagram(data, n, now)

    def _send_retry(mut self, data: Int, h: Header, peer: Int, now: Int):
        """A Retry (RFC 9000 17.2.5) to the client's first Initial: a new
        connection ID for its next one, and a token with the first one."""
        var rscid = List[UInt8](length=CID_LEN, fill=0)
        if not random_bytes(Int(rscid.unsafe_ptr()), CID_LEN):
            return
        var odcid = List[UInt8](capacity=h.dcid_len)
        for i in range(h.dcid_len):
            odcid.append(UInt8(_byte(data + h.dcid + i)))
        if not make_token(self.token_key, TOKEN_RETRY, peer, now, odcid, rscid, self.token):
            return
        var out = self.send_buf.unsafe_ptr()
        var at = 0
        out[unsafe_offset=at] = 0xF0  # long header, fixed bit, Retry; the four unused bits 0
        out[unsafe_offset=at + 1] = 0
        out[unsafe_offset=at + 2] = 0
        out[unsafe_offset=at + 3] = 0
        out[unsafe_offset=at + 4] = 1  # QUIC v1
        at += 5
        out[unsafe_offset=at] = UInt8(h.scid_len)  # to the client's Source Connection ID
        at += 1
        for i in range(h.scid_len):
            out[unsafe_offset=at + i] = UInt8(_byte(data + h.scid + i))
        at += h.scid_len
        out[unsafe_offset=at] = UInt8(CID_LEN)
        at += 1
        for i in range(CID_LEN):
            out[unsafe_offset=at + i] = rscid[i]
        at += CID_LEN
        for i in range(len(self.token)):
            out[unsafe_offset=at + i] = self.token[i]
        at += len(self.token)
        var base = Int(out)
        if not retry_tag(Int(odcid.unsafe_ptr()), len(odcid), base, at, base + at):
            return
        _ = self.sock.send_to(base, at + TAG_LEN, peer)
        _ = odcid^
        _ = rscid^

    def _accept(mut self, data: Int, h: Header, peer: Int, now: Int, validated: Bool) -> Int:
        var scid = List[UInt8](length=CID_LEN, fill=0)
        if not random_bytes(Int(scid.unsafe_ptr()), CID_LEN):
            return 0
        var odcid = List[UInt8](capacity=h.dcid_len)
        for i in range(h.dcid_len):
            odcid.append(UInt8(_byte(data + h.dcid + i)))
        var client = List[UInt8](capacity=h.scid_len)
        for i in range(h.scid_len):
            client.append(UInt8(_byte(data + h.scid + i)))
        var from_ = List[UInt8](capacity=PEER_SIZE)
        for i in range(PEER_SIZE):
            from_.append(UInt8(_byte(peer + i)))
        var conn = _new_conn(self.config, scid, odcid, client, from_, now, self.token_odcid, validated)
        if conn == 0:
            return 0
        var c = ConnPtr(unsafe_from_address=conn)
        _ = make_token(self.token_key, TOKEN_NEW, peer, now, List[UInt8](), List[UInt8](), c[].new_token)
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
            comptime if CompilationTarget.is_linux():
                var got = self.sock.recv_batch(
                    Int(self.rx_hdrs.unsafe_ptr()),
                    Int(self.rx_iovs.unsafe_ptr()),
                    Int(self.rx_bufs.unsafe_ptr()),
                    _SLOT,
                    Int(self.rx_peers.unsafe_ptr()),
                    _BATCH,
                )
                if got <= 0:
                    break  # NO_DATAGRAM, or an error the next wait reports
                for k in range(got):
                    self._datagram(
                        Int(self.rx_bufs.unsafe_ptr()) + k * _SLOT,
                        min(batch_length(Int(self.rx_hdrs.unsafe_ptr()), k), _SLOT),
                        Int(self.rx_peers.unsafe_ptr()) + k * PEER_SIZE,
                        now,
                    )
                count += got
            else:
                var n = self.sock.recv_from(Int(self.recv_buf.unsafe_ptr()), _RECV_BUF, Int(self.peer.unsafe_ptr()))
                if n < 0:
                    break  # NO_DATAGRAM, or an error the next wait reports
                self._datagram(Int(self.recv_buf.unsafe_ptr()), n, Int(self.peer.unsafe_ptr()), now)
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
                self.app(self.app_ctx, self.conns[i])
                c[].retire_done_streams()
                self._flush(c, now)
            if self.stopping:
                c[].state = STATE_CLOSED  # its close is sent: no drain when stopping
            if c[].is_closed():
                self._remove(i)
                continue
            i += 1
        if (self.stopping or self.draining) and len(self.conns) == 0:
            return STEP_STOPPED
        var next = 0
        for k in range(len(self.conns)):
            var d = ConnPtr(unsafe_from_address=self.conns[k])[].deadline()
            if d != 0 and (next == 0 or d < next):
                next = d
        self.next_deadline = next
        return next

    def drain(mut self):
        """Start a graceful shutdown (`draining`), from the worker's own
        thread; `stop` (cancelling the loop's task) still ends it at once."""
        self.draining = True
        self.wake()

    def wake(mut self):
        """Have the loop take its turn soon (from a handler's task)."""
        if self.notify.rec != 0:
            _ = exec_at(self.executor)[].wake(self.notify, WAKE_NOTIFY)
            self.notify = WaitToken(0, 0, 0)

    def _flush(mut self, c: ConnPtr, now: Int):
        # A path MTU probe goes alone, at its own size.
        var probe = c[].probe_datagram(Int(self.send_buf.unsafe_ptr()), _SEND_BUF, now)
        if probe > 0:
            _ = self.sock.send_to(Int(self.send_buf.unsafe_ptr()), probe, Int(c[].peer.unsafe_ptr()))
        comptime if CompilationTarget.is_linux():
            if self.gso:
                self._flush_gso(c, now)
                return
        var out = Int(self.send_buf.unsafe_ptr())
        var sent = 0
        while sent < 64:
            var n = c[].next_datagram(out, _SEND_BUF, now)
            if n <= 0:
                break
            _ = self.sock.send_to(out, n, Int(c[].peer.unsafe_ptr()))
            sent += 1

    def _flush_gso(mut self, c: ConnPtr, now: Int):
        """Bursts of same-size datagrams (the last may be shorter), each in
        one `sendmsg` (UDP GSO); one by one if the kernel refuses."""
        var base = Int(self.gso_buf.unsafe_ptr())
        var peer = Int(c[].peer.unsafe_ptr())
        var size = c[].datagram_size()
        var bursts = 0
        while bursts < 4:
            bursts += 1
            var total = 0
            var seg = 0
            self.gso_sizes.clear()
            while len(self.gso_sizes) < GSO_MAX and total + size <= _GSO_BYTES:
                var n = c[].next_datagram(base + total, size, now, fill=True)
                if n <= 0:
                    break
                if seg == 0:
                    seg = n
                elif n > seg:
                    # Larger than the burst's: it starts the next one.
                    self._send_burst(base, total, seg, peer)
                    for k in range(n):
                        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base + k)[] = UInt8(_byte(base + total + k))
                    total = 0
                    seg = n
                    self.gso_sizes.clear()
                self.gso_sizes.append(n)
                total += n
                if n < seg:
                    break  # a shorter one ends the burst
            if total == 0:
                return
            self._send_burst(base, total, seg, peer)

    def _send_burst(mut self, base: Int, total: Int, seg: Int, peer: Int):
        if total == 0:
            return
        if len(self.gso_sizes) > 1 and self.gso:
            var r = self.sock.send_segments(base, total, seg, peer, Int(self.gso_scratch.unsafe_ptr()))
            if r != GSO_UNSUPPORTED:
                return
            self.gso = False  # this kernel won't: one by one from now on
        var at = 0
        for k in range(len(self.gso_sizes)):
            _ = self.sock.send_to(base + at, self.gso_sizes[k], peer)
            at += self.gso_sizes[k]

    def _remove(mut self, i: Int):
        var conn = self.conns[i]
        var c = ConnPtr(unsafe_from_address=conn)
        try:
            _ = self.by_cid.pop(_list_key(c[].scid))
            _ = self.by_cid.pop(_list_key(c[].odcid))
        except:
            pass
        _ = self.conns.pop(i)
        if c[].app_state != 0:
            self.app_free(self.app_ctx, conn)
        _free_conn(conn)


def _new_conn(
    config: Int,
    scid: List[UInt8],
    odcid: List[UInt8],
    client: List[UInt8],
    peer: List[UInt8],
    now: Int,
    retry_odcid: List[UInt8],
    validated: Bool,
) -> Int:
    """A connection on the heap: its address, or 0."""
    try:
        var c = QuicConn(config, scid, odcid, client, peer, now, retry_odcid, validated)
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
def _wait_step(server: Int, resumed: Bool) -> Int:
    """Wait for whatever moves the endpoint on (see the module docs): 0 to
    take a turn, IO_PENDING, or ERR_CANCELLED (stop)."""
    var q = ServerPtr(unsafe_from_address=server)
    var ex = exec_at(q[].executor)
    if resumed:
        q[].notify = WaitToken(0, 0, 0)
        var w = io_wake_check(q[].executor)
        return ERR_CANCELLED if w == ERR_CANCELLED else 0
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    var s = src_at(q[].sock.src)
    if s[].gen != q[].sock.gen or not s[].open:
        return ERR_CLOSED
    if s[].readable:
        # The last read didn't drain the socket: another turn, but after the
        # worker's other tasks have had theirs. (With a sender that never stops,
        # this task would otherwise never suspend: a turn takes 512 datagrams,
        # and only an empty socket clears the flag.)
        ex[].requeue_current()
        return IO_PENDING
    for k in range(len(q[].joining)):
        if raw_done(q[].joining[k]):
            return 0  # a task returned already: its turn now
    var tok = ex[].begin_wait()
    s[].set_reader(tok)
    q[].notify = tok
    for k in range(len(q[].joining)):
        raw_set_joiner(q[].joining[k], tok)
    if q[].next_deadline > 0:
        ex[].arm_timer(q[].next_deadline, tok)
    return IO_PENDING


struct _Wait:
    var server: Int

    def __init__(out self, server: Int):
        self.server = server

    @always_inline
    def __await__(self) -> Int:
        var code = _wait_step(self.server, False)
        while code == IO_PENDING:
            suspend_into(io_slot(ServerPtr(unsafe_from_address=self.server)[].executor))
            code = _wait_step(self.server, True)
        return code


@no_inline
def _stop(server: Int):
    ServerPtr(unsafe_from_address=server)[].stopping = True


@always_inline
__async def serve_quic(server: Int) -> Int:
    """Drive the QuicServer at `server` until it stops (0): cancelling the
    task (a server's `stop`, or the end of a shutdown's grace period) closes
    every connection first."""
    while True:
        if _step(server) == STEP_STOPPED:
            return 0
        if __await _Wait(server) != 0:
            _stop(server)
