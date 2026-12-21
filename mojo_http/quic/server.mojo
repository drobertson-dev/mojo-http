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
(RFC 9000 14.1), and QUIC v1 and v2 are spoken: a datagram that large in another
version gets a Version Negotiation packet.

Several workers share the port (SO_REUSEPORT), and the first two bytes of every
connection ID of ours say whose it is (`worker`), which is how the kernel gives each
packet to the right one whatever address it came from (`route_by_connection_id`). If
that's set up (`routed`), a short header packet for no connection we know is one we've lost,
and gets a stateless reset (RFC 9000 10.3), its token derived from the ID and a key
every worker shares. If not, it may just be another worker's, and is dropped.

Address validation (RFC 9000 8.1, token.mojo): with `retry`, a client's
first Initial without a token of ours gets a Retry (stateless: a token
with its original Destination Connection ID), and only the Initial that
brings it back opens a connection, its address proven. Every connection
gives its client a NEW_TOKEN token once its handshake is complete; a
later connection from that address that presents it skips the Retry and
the amplification limit, once: the process remembers which of its tokens
have been presented (`TokenLog`, shared by its workers' endpoints as the key
is), and one that comes again, or that the log is too short to vouch for, is
no token: its client is treated as one that brought none (RFC 9000 8.1.3,
8.1.4). A Retry token that doesn't open (forged, from
elsewhere, or older than 10 s) drops the Initial: the client won't take a
second Retry (8.1.2 lets the server drop it rather than close). Without
`retry`, an endpoint asks for a Retry all the same while `RETRY_HALF_OPEN`
of its connections are half open (held, their handshake not complete:
`half_open`): a connection is made before a packet of it is opened, so
datagrams from made-up addresses would otherwise open them without end.
A connection whose handshake fails is counted for as long as it is held (its
closing or draining period: an Initial that closes its own connection can be
sealed by anyone, RFC 9001 5.2, so it must not be a way to be held uncounted).
Connections whose handshake is complete don't count, however many: a busy
endpoint asks nothing more of its new clients. A token of either kind is
proof of the address, which is all a Retry establishes, so a client that
brings one (a NEW_TOKEN token for the first time) is not asked.
"""

from std.collections import Dict
from std.memory import alloc, dealloc, Layout, ThinAllocation

from std.sys.info import CompilationTarget

from mojo_http.net.udp import (
    CONTROL_SIZE,
    GSO_MAX,
    GSO_UNSUPPORTED,
    IOV_SIZE,
    MMSG_SIZE,
    NO_DATAGRAM,
    PEER_SIZE,
    UdpSocket,
    batch_ecn,
    batch_length,
    report_ecn,
)
from mojo_http.platform.clock import monotonic_ns
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import RawTask, exec_at, raw_done, raw_set_joiner
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_slot, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at
from mojo_http.tls.crypto import hmac, random_bytes, sha256

from .conn import CID_LEN, MIN_INITIAL_DATAGRAM, PMTU_MAX, STATE_CLOSED, QuicConn
from .frames import RESET_TOKEN_LEN
from .packet import FORM_LONG, HEADER_OK, INITIAL, QUIC_V2, Header, parse_header
from .protection import QUIC_V1, TAG_LEN, retry_tag
from .token import (
    TOKEN_BAD_RETRY,
    TOKEN_KEY_LEN,
    TOKEN_NEW,
    TOKEN_NONE,
    TOKEN_RETRY,
    TokenKey,
    TokenLog,
    make_token,
    open_token,
)
from mojo_http.http.buffer import bytes_equal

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

comptime RETRY_HALF_OPEN = 100
"""While an endpoint holds this many connections whose handshake is not complete,
every new client is asked to prove its address first (a Retry), whether or not
`retry` is set: datagrams with made-up source addresses then open no more of
them. HAProxy's default (`tune.quic.fe.sec.retry-threshold`). A connection leaves
the count when its handshake completes, or else when the endpoint lets go of it:
one that has closed, is draining or has timed out is counted until then."""

comptime STEP_STOPPED = -1

comptime _RESET_MIN = 21
"""The smallest a stateless reset can be: it must look like a short header packet."""
comptime _RESET_SIZE = 43
"""About a short header packet carrying little, so it doesn't stand out, unless what
it answers is smaller (RFC 9000 10.3.3: it must be, or two endpoints could go on for ever)."""
comptime _GREASE_VERSION = 0x1A2A3A4A
"""A reserved version offered with ours, keeping clients ready for more (RFC 9000 15)."""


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
    var _input_step: Int
    """Number of input batches processed on this endpoint. Incremented
    after receiving the last datagram and before calling the application
    on any connection."""
    var next_deadline: Int
    var gso: Bool
    """Linux's UDP GSO works here (until the kernel says otherwise)."""
    var rx_bufs: List[UInt8]
    var rx_peers: List[UInt8]
    var rx_hdrs: List[UInt8]
    var rx_iovs: List[UInt8]
    var rx_controls: List[UInt8]
    var gso_buf: List[UInt8]
    var gso_sizes: List[Int]
    var retry: Bool
    """Validate every new client's address with a Retry first."""
    var half_open: Int
    """How many of `conns` have not completed their handshake (each has its
    `QuicConn.half_open` set; `_count`, `_uncount`): at `RETRY_HALF_OPEN`, new
    clients get a Retry."""
    var worker: Int
    """This endpoint's place in its SO_REUSEPORT group."""
    var routed: Bool
    """Every packet of a connection of ours reaches its endpoint."""
    var reset_key: List[UInt8]
    var token_key: TokenKey
    var token_log: TokenLog
    """The NEW_TOKEN tokens made under `token_key` that have been presented."""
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
        worker: Int = 0,
        routed: Bool = True,
        token_log: Int = 0,
    ):
        """`token_key`: TOKEN_KEY_LEN bytes every endpoint of the process
        shares (so a token works on any worker's); 0 for one of its own.
        `token_log`: with a shared key, the address of the `TokenLog` its
        endpoints share (so a token works once on all of them together); 0
        for one of its own.
        `worker`, `routed`: see the module docs; alone on its socket, the defaults."""
        self.sock = sock
        self.retry = retry
        self.half_open = 0
        self.worker = worker
        self.routed = routed
        var key = List[UInt8](length=TOKEN_KEY_LEN, fill=0)
        if token_key != 0:
            for i in range(TOKEN_KEY_LEN):
                key[i] = UInt8(_byte(token_key + i))
        else:
            _ = random_bytes(Int(key.unsafe_ptr()), TOKEN_KEY_LEN)
        self.token_key = TokenKey(Int(key.unsafe_ptr()))
        if token_log != 0:
            self.token_log = Pointer[TokenLog, ImmUntrackedOrigin](unsafe_from_address=token_log)[].copy()
        else:
            self.token_log = TokenLog()
        self.reset_key = List[UInt8](length=32, fill=0)
        var label = String("mojo-http stateless reset")
        _ = hmac(Int(self.reset_key.unsafe_ptr()), sha256(), Int(key.unsafe_ptr()), TOKEN_KEY_LEN, Int(label.unsafe_ptr()), label.byte_length())
        _ = label^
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
        self._input_step = 0
        self.next_deadline = 0
        self.gso = CompilationTarget.is_linux()
        var batch = _BATCH if CompilationTarget.is_linux() else 1
        self.rx_bufs = List[UInt8](length=batch * _SLOT, fill=0)
        self.rx_peers = List[UInt8](length=batch * PEER_SIZE, fill=0)
        self.rx_hdrs = List[UInt8](length=batch * MMSG_SIZE, fill=0)
        self.rx_iovs = List[UInt8](length=batch * IOV_SIZE, fill=0)
        self.rx_controls = List[UInt8](length=batch * CONTROL_SIZE, fill=0)
        report_ecn(src_at(sock.src)[].fd)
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

    def _count(mut self, c: ConnPtr):
        """A new connection is half open."""
        c[].half_open = True
        self.half_open += 1

    def _uncount(mut self, c: ConnPtr):
        """It no longer is (once: the connection's own flag says whether it counts)."""
        if c[].half_open:
            c[].half_open = False
            self.half_open -= 1

    def _settle(mut self, c: ConnPtr, now: Int):
        """A connection counted half open leaves the count once its handshake is
        complete, and is given its token then. Asked after everything that can
        move a connection on (a datagram, its turn in `step`). One whose
        handshake ends any other way (an error, the client's close, the idle
        timeout, the server stopping) is counted while it is in `conns`, its
        closing or draining period included: `_remove` takes it out of both."""
        if c[].half_open and c[].handshake_done:
            self._uncount(c)
            self._give_token(c, now)

    def _give_token(mut self, c: ConnPtr, now: Int):
        """A token for the client's next connection, with a number of its own.
        Made when the handshake is complete and not before, so that only a client
        that completed one moves the log on."""
        c[].new_token_pending = make_token(
            self.token_key,
            TOKEN_NEW,
            Int(c[].peer.unsafe_ptr()),
            now,
            List[UInt8](),
            List[UInt8](),
            c[].new_token,
            self.token_log.issue(),
        )

    def _lookup(self, key: Int) -> Int:
        var found = self.by_cid.get(key)
        return found.value() if found else 0

    def _datagram(mut self, data: Int, n: Int, peer: Int, now: Int, ecn: Int = 0):
        if n < 1:
            return
        var first = _byte(data)
        if (first & FORM_LONG) != 0 and n >= 6:
            var version = (_byte(data + 1) << 24) | (_byte(data + 2) << 16) | (_byte(data + 3) << 8) | _byte(data + 4)
            if version != QUIC_V1 and version != QUIC_V2:
                if version != 0 and n >= MIN_INITIAL_DATAGRAM and not self.draining:
                    self._version_negotiation(data, n, peer)
                return
        var h = Header.empty()
        if parse_header(data, n, CID_LEN, h) != HEADER_OK:
            return
        var conn = self._lookup(_cid_key(data + h.dcid, h.dcid_len))
        if conn == 0:
            if (first & FORM_LONG) == 0:
                self._stateless_reset(data + h.dcid, n, peer)
                return
            if self.draining:
                return  # shutting down: no new connections
            # Only a client's first Initial opens a connection.
            if h.type != INITIAL:
                return
            if n < MIN_INITIAL_DATAGRAM or h.dcid_len < 8:
                return
            var number = 0
            var kind = open_token(
                self.token_key, data + h.token, h.token_len, peer, now, self.token_odcid, self.token_rscid, number
            )
            if kind == TOKEN_NEW and not self.token_log.take(number):
                kind = TOKEN_NONE  # presented before, or too old to tell: as if it brought none
            if kind == TOKEN_RETRY and (len(self.token_rscid) != h.dcid_len or not bytes_equal(Int(self.token_rscid.unsafe_ptr()), data + h.dcid, h.dcid_len)):
                kind = TOKEN_BAD_RETRY  # not the ID that Retry gave
            if kind == TOKEN_BAD_RETRY:
                return
            if (self.retry or self.half_open >= RETRY_HALF_OPEN) and kind != TOKEN_RETRY and kind != TOKEN_NEW:
                self._send_retry(data, h, peer, now)
                return
            if kind != TOKEN_RETRY:
                self.token_odcid.clear()
            conn = self._accept(data, h, peer, now, kind == TOKEN_RETRY or kind == TOKEN_NEW)
            if conn == 0:
                return
            self._count(ConnPtr(unsafe_from_address=conn))
        ConnPtr(unsafe_from_address=conn)[].on_datagram(data, n, peer, now, ecn)
        self._settle(ConnPtr(unsafe_from_address=conn), now)

    def _version_negotiation(mut self, data: Int, n: Int, peer: Int):
        """The versions we speak (RFC 9000 17.2.1), to a long header packet in one we
        don't, whose connection IDs may be of any length: they're sent back swapped."""
        var dcid_len = _byte(data + 5)
        if 6 + dcid_len >= n:
            return
        var scid_len = _byte(data + 6 + dcid_len)
        if 7 + dcid_len + scid_len > n:
            return
        var out = self.send_buf.unsafe_ptr()
        out[unsafe_offset=0] = UInt8(0xC0 | (_byte(data) & 0x3F))
        for i in range(1, 5):
            out[unsafe_offset=i] = 0
        var at = 5
        out[unsafe_offset=at] = UInt8(scid_len)
        at += 1
        for i in range(scid_len):
            out[unsafe_offset=at + i] = UInt8(_byte(data + 7 + dcid_len + i))
        at += scid_len
        out[unsafe_offset=at] = UInt8(dcid_len)
        at += 1
        for i in range(dcid_len):
            out[unsafe_offset=at + i] = UInt8(_byte(data + 6 + i))
        at += dcid_len
        for version in [QUIC_V1, QUIC_V2, _GREASE_VERSION]:
            for shift in [24, 16, 8, 0]:
                out[unsafe_offset=at] = UInt8((version >> shift) & 0xFF)
                at += 1
        _ = self.sock.send_to(Int(out), at, peer)

    def _reset_token(self, cid: Int, mut token: List[UInt8]):
        """A connection ID of ours' stateless reset token: only this server can tell
        it from the ID."""
        var mac = List[UInt8](length=32, fill=0)
        _ = hmac(Int(mac.unsafe_ptr()), sha256(), Int(self.reset_key.unsafe_ptr()), len(self.reset_key), cid, CID_LEN)
        token.clear()
        for i in range(RESET_TOKEN_LEN):
            token.append(mac[i])
        _ = mac^

    def _stateless_reset(mut self, cid: Int, n: Int, peer: Int):
        """A short header packet of `n` bytes for no connection here, at the address
        `cid` of its ID: `the connection's gone`, smaller than it was."""
        if not self.routed:
            return  # it may be another worker's
        var size = min(n - 1, _RESET_SIZE)
        if size < _RESET_MIN:
            return
        var token = List[UInt8]()
        self._reset_token(cid, token)
        var out = self.send_buf.unsafe_ptr()
        if not random_bytes(Int(out), size):
            return
        out[unsafe_offset=0] = (out[unsafe_offset=0] & 0x3F) | 0x40
        for i in range(RESET_TOKEN_LEN):
            out[unsafe_offset=size - RESET_TOKEN_LEN + i] = token[i]
        _ = self.sock.send_to(Int(out), size, peer)
        _ = token^

    def _fresh_cid(self, mut cid: List[UInt8]) -> Bool:
        """A new connection ID of ours: whose it is (the module docs), then random."""
        cid.resize(CID_LEN, 0)
        if not random_bytes(Int(cid.unsafe_ptr()), CID_LEN):
            return False
        cid[0] = UInt8((self.worker >> 8) & 0xFF)
        cid[1] = UInt8(self.worker & 0xFF)
        return True

    def _sync_cids(mut self, c: ConnPtr, conn: Int):
        """Connection IDs the connection wants made, and those it's done with."""
        while c[].wants_cid():
            var cid = List[UInt8]()
            var token = List[UInt8]()
            if not self._fresh_cid(cid):
                break
            self._reset_token(Int(cid.unsafe_ptr()), token)
            self.by_cid[_list_key(cid)] = conn
            c[].add_cid(cid^, token^)
        if len(c[].cids_gone) > 0:
            for i in range(len(c[].cids_gone)):
                self._forget_cid(c[].cids_gone[i].cid)
            c[].cids_gone.clear()

    def _forget_cid(mut self, cid: List[UInt8]):
        try:
            _ = self.by_cid.pop(_list_key(cid))
        except:
            pass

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
        # Long header, fixed bit, Retry (v2's type is 0); the four unused bits 0.
        out[unsafe_offset=at] = 0xC0 if h.version == QUIC_V2 else 0xF0
        for i in range(4):
            out[unsafe_offset=at + 1 + i] = UInt8((h.version >> (24 - 8 * i)) & 0xFF)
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
        if not retry_tag(Int(odcid.unsafe_ptr()), len(odcid), base, at, base + at, h.version):
            return
        _ = self.sock.send_to(base, at + TAG_LEN, peer)
        _ = odcid^
        _ = rscid^

    def _accept(mut self, data: Int, h: Header, peer: Int, now: Int, validated: Bool) -> Int:
        var scid = List[UInt8]()
        if not self._fresh_cid(scid):
            return 0
        var token = List[UInt8]()
        self._reset_token(Int(scid.unsafe_ptr()), token)
        var odcid = List[UInt8](capacity=h.dcid_len)
        for i in range(h.dcid_len):
            odcid.append(UInt8(_byte(data + h.dcid + i)))
        var client = List[UInt8](capacity=h.scid_len)
        for i in range(h.scid_len):
            client.append(UInt8(_byte(data + h.scid + i)))
        var from_ = List[UInt8](capacity=PEER_SIZE)
        for i in range(PEER_SIZE):
            from_.append(UInt8(_byte(peer + i)))
        var conn = _new_conn(self.config, scid, odcid, client, from_, now, self.token_odcid, validated, token, h.version)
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
            comptime if CompilationTarget.is_linux():
                var got = self.sock.recv_batch(
                    Int(self.rx_hdrs.unsafe_ptr()),
                    Int(self.rx_iovs.unsafe_ptr()),
                    Int(self.rx_bufs.unsafe_ptr()),
                    _SLOT,
                    Int(self.rx_peers.unsafe_ptr()),
                    _BATCH,
                    Int(self.rx_controls.unsafe_ptr()),
                )
                if got <= 0:
                    break  # NO_DATAGRAM, or an error the next wait reports
                for k in range(got):
                    self._datagram(
                        Int(self.rx_bufs.unsafe_ptr()) + k * _SLOT,
                        min(batch_length(Int(self.rx_hdrs.unsafe_ptr()), k), _SLOT),
                        Int(self.rx_peers.unsafe_ptr()) + k * PEER_SIZE,
                        now,
                        batch_ecn(Int(self.rx_hdrs.unsafe_ptr()), k),
                    )
                count += got
            else:
                var n = self.sock.recv_from(Int(self.recv_buf.unsafe_ptr()), _RECV_BUF, Int(self.peer.unsafe_ptr()))
                if n < 0:
                    break  # NO_DATAGRAM, or an error the next wait reports
                self._datagram(Int(self.recv_buf.unsafe_ptr()), n, Int(self.peer.unsafe_ptr()), now)
                count += 1
        self._input_step += 1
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
                self._sync_cids(c, self.conns[i])
                self._flush(c, now)
            if self.stopping:
                c[].state = STATE_CLOSED  # its close is sent: no drain when stopping
            self._settle(c, now)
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

    def shed(mut self, i: Int, code: Int):
        """Give connection `i` up at once, for the memory it holds: its close goes out,
        with `code` as the application's, and it is freed now, not kept to answer what
        arrives late with the close again (a late packet gets a stateless reset, or
        nothing). From the worker's own thread, between the loop's turns. Indexes after
        `i` move down by one."""
        var c = ConnPtr(unsafe_from_address=self.conns[i])
        c[].close(code, 0, True)
        self._flush(c, monotonic_ns())
        c[].state = STATE_CLOSED
        self._remove(i)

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
        # Path validation first, so the first thing a new address gets is the
        # challenge; an answer and a challenge are two datagrams.
        for _ in range(2):
            var n = c[].path_datagram(Int(self.send_buf.unsafe_ptr()), _SEND_BUF, now)
            if n <= 0:
                break
            _ = self.sock.send_to(Int(self.send_buf.unsafe_ptr()), n, Int(c[].path_to.unsafe_ptr()))
        # A path MTU probe goes alone, at its own size.
        var probe = c[].probe_datagram(Int(self.send_buf.unsafe_ptr()), _SEND_BUF, now)
        if probe > 0:
            _ = self.sock.send_to(Int(self.send_buf.unsafe_ptr()), probe, Int(c[].peer.unsafe_ptr()))
        var marked = c[].ecn_begin_send()
        comptime if CompilationTarget.is_linux():
            if self.gso:
                self._flush_gso(c, now, marked)
                return
        var out = Int(self.send_buf.unsafe_ptr())
        var sent = 0
        var first_stream = 0
        while sent < 64:
            var n = c[]._burst_datagram(out, _SEND_BUF, now, first_stream)
            if n <= 0:
                break
            self._send_one(out, n, Int(c[].peer.unsafe_ptr()), marked)
            sent += 1

    def _send_one(mut self, data: Int, n: Int, peer: Int, marked: Bool):
        if marked:
            _ = self.sock.send_marked(data, n, peer)
        else:
            _ = self.sock.send_to(data, n, peer)

    def _flush_gso(mut self, c: ConnPtr, now: Int, marked: Bool):
        """Bursts of same-size datagrams (the last may be shorter), each in
        one `sendmsg` (UDP GSO); one by one if the kernel refuses."""
        var base = Int(self.gso_buf.unsafe_ptr())
        var peer = Int(c[].peer.unsafe_ptr())
        var size = c[].datagram_size()
        var bursts = 0
        var first_stream = 0
        while bursts < 4:
            bursts += 1
            var total = 0
            var seg = 0
            self.gso_sizes.clear()
            while len(self.gso_sizes) < GSO_MAX and total + size <= _GSO_BYTES:
                var n = c[]._burst_datagram(base + total, size, now, first_stream, fill=True)
                if n <= 0:
                    break
                if seg == 0:
                    seg = n
                elif n > seg:
                    # Larger than the burst's: it starts the next one.
                    self._send_burst(base, total, seg, peer, marked)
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
            self._send_burst(base, total, seg, peer, marked)

    def _send_burst(mut self, base: Int, total: Int, seg: Int, peer: Int, marked: Bool):
        if total == 0:
            return
        if len(self.gso_sizes) > 1 and self.gso:
            var r = self.sock.send_segments(base, total, seg, peer, marked)
            if r != GSO_UNSUPPORTED:
                return
            self.gso = False  # this kernel won't: one by one from now on
        var at = 0
        for k in range(len(self.gso_sizes)):
            self._send_one(base + at, self.gso_sizes[k], peer, marked)
            at += self.gso_sizes[k]

    def _remove(mut self, i: Int):
        var conn = self.conns[i]
        var c = ConnPtr(unsafe_from_address=conn)
        self._forget_cid(c[].scid)
        self._forget_cid(c[].odcid)
        for k in range(len(c[].local_cids)):
            self._forget_cid(c[].local_cids[k].cid)
        for k in range(len(c[].cids_gone)):
            self._forget_cid(c[].cids_gone[k].cid)
        _ = self.conns.pop(i)
        self._uncount(c)  # whatever took it away before its handshake was complete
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
    reset_token: List[UInt8],
    version: Int,
) -> Int:
    """A connection on the heap: its address, or 0."""
    try:
        var c = QuicConn(config, scid, odcid, client, peer, now, retry_odcid, validated, reset_token, version)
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
