"""An HTTP/2 client for tasks (RFC 9113): connections to one origin, each
carrying many requests at once, on the worker that made the pool.

    var pool = h2_pool_new(H2Origin("127.0.0.1", 50051))   # on a worker
    var fields = H2Fields()
    fields.add(":method", "POST")
    fields.add(":scheme", "http")
    fields.add(":authority", "127.0.0.1:50051")
    fields.add(":path", "/echo")
    var s = h2_request(pool, fields, body_addr, body_len, True)
    var code = __await H2Wait(s, H2_HEAD, deadline)   # 0: h2_status(s), h2_head(s)
    var n = __await H2Wait(s, H2_NEXT, deadline)      # > 0: h2_piece(s), n bytes
    ...                                               # 0: the end, h2_trailers(s)
    h2_release(s)

This is the transport under the reverse proxy's HTTP/2 upstreams
(mojo_http/http/upstream.mojo, relay_h2.mojo) and the gRPC client: a
stream's two halves are used apart, one task writing the request's body
while another reads the response, and what follows a body (trailers) is
kept.

**Connections.** A pool opens one connection and puts each request on
the one with the fewest; another is opened only when every one carries
as many streams as its peer allows (SETTINGS_MAX_CONCURRENT_STREAMS),
up to `max_conns`. Cleartext is HTTP/2 from the first byte ("prior
knowledge", RFC 9113 3.3); over TLS (1.3, mojo_http/tls/client.mojo) the
protocol is `h2` by ALPN, and a server that doesn't choose it is not
spoken to. Each connection has a task of its own that reads and writes
it; a request's tasks wait on its stream.

**A request** is its fields (`H2Fields`, the pseudo-header fields first)
and a body: all of it with the call, or pieces sent after (`h2_send`,
then `H2_SENT` to wait until the piece has gone into frames, which is
how a slow peer holds a sender back). Its HEADERS go out when the
connection has room for another stream, in the order the requests were
made.

**A response**: `H2_HEAD` waits for its head (interim 1xx responses are
passed over), `H2_NEXT` for the next piece of its body: what has
arrived, whole, valid until the next `H2_NEXT`. A stream holds at most
`window` bytes (256 KiB) that haven't been taken, and the peer is told
of room again as they are, so a slow reader holds the sender back. The
connection's own window is given back as data arrives: one slow stream
doesn't stop the others. A malformed response fails its stream (`ERR_H2`,
RST_STREAM PROTOCOL_ERROR): a field HTTP/2 doesn't allow in its head or
trailers (a name that isn't a lower-case token, a value with NUL, CR, LF
or space at an end, a field of HTTP/1.1's connection), a content-length
that isn't one number, or a body that isn't that long (RFC 9113 8.1.1,
8.2.1, 8.2.2). So do fields after the response has ended. (A 2xx answer
to a CONNECT has no body, and a length it gives is ignored: RFC 9110
9.3.6.)

**Ends.** `h2_release` lets go of a stream; one that isn't finished is
reset (RST_STREAM CANCEL), which is how a client that leaves stops the
peer's work. A peer's RST_STREAM fails the stream (`ERR_H2_RESET`, its
code in `h2_reset_code`), except NO_ERROR after a whole response, which
only stops the request's body. GOAWAY: the streams past the one it names
weren't processed (`ERR_H2_REFUSED`), the rest finish, new ones go to
another connection. A connection that fails takes its streams with it
(`ERR_H2`); requests it hadn't started go to another.

Not done: server push (refused in SETTINGS), priorities (ignored), the
extended CONNECT.

The frames of the awaiting functions hold Ints only (the async envelope);
the work is in `@no_inline` helpers over heap records.
"""

from std.memory import dealloc, Layout, ThinAllocation, unsafe_memmove
from std.memory.alloc import unsafe_alloc

from mojo_http.client.client import _ip_bytes
from mojo_http.client.link import (
    LINK_CANCELLED,
    LINK_EOF,
    LINK_LATE,
    LINK_NO_NAME,
    LINK_OK,
    LINK_REFUSED,
    LINK_TLS,
    Link,
    LinkPtr,
    link_begin,
    link_close,
    link_connect,
    link_connected,
    link_has_address,
    link_looked,
    link_lookup_notice,
    link_readable,
    link_records_pending,
    link_recv,
    link_room,
    link_seal,
    link_send,
    link_send_records,
    link_wait,
    link_writable,
)
from mojo_http.client.protocol import host_is_an_address_or_a_name
from mojo_http.client.dns import lookup_count, lookup_failed, lookup_ip, lookup_notice, lookup_v6, release_lookup, start_lookup
from mojo_http.h2.frame import (
    CANCEL,
    CONTINUATION,
    DATA,
    DEFAULT_MAX_FRAME,
    DEFAULT_WINDOW,
    ENHANCE_YOUR_CALM,
    FLAG_ACK,
    FLAG_END_HEADERS,
    FLAG_END_STREAM,
    FLAG_PADDED,
    FLAG_PRIORITY,
    FLOW_CONTROL_ERROR,
    FRAME_HEADER,
    FRAME_SIZE_ERROR,
    GOAWAY,
    HEADERS,
    MAX_WINDOW,
    NO_ERROR,
    PING,
    PREFACE,
    PRIORITY,
    PROTOCOL_ERROR,
    PUSH_PROMISE,
    REFUSED_STREAM,
    RST_STREAM,
    SETTINGS,
    SETTINGS_ENABLE_PUSH,
    SETTINGS_HEADER_TABLE_SIZE,
    SETTINGS_INITIAL_WINDOW_SIZE,
    SETTINGS_MAX_CONCURRENT_STREAMS,
    SETTINGS_MAX_FRAME_SIZE,
    SETTINGS_MAX_HEADER_LIST_SIZE,
    STREAM_CLOSED,
    WINDOW_UPDATE,
    append_frame_header,
    append_setting,
    append_u32,
    frame_flags,
    frame_length,
    frame_stream,
    frame_type,
    u32,
)
from mojo_http.h2.hpack import COMPRESSION_ERROR as HPACK_COMPRESSION_ERROR, HPACK_OK, LIST_ABUSIVE, LIST_TOO_LARGE, HpackDecoder, HpackEncoder, HpackTables
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.parser import eq_ignore_case, is_token, sendable_value
from mojo_http.net.tcp import ConnectResult, Connect, IPV6, TcpStream, connect_address
from mojo_http.platform.socket import EAGAIN, EINTR, Ipv6, errno, parse_ipv4, parse_ipv6, sys_recv, sys_send
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import RawTask, current_executor, exec_at, spawn
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.notice import wait_notice_until
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at
from mojo_http.platform.clock import deadline_after, ms_to_ns
from mojo_http.tls.client import (
    VERIFY_FULL,
    tls_alpn_chosen,
    tls_client_free,
    tls_client_new,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_sent_part,
    tls_why,
)

comptime ERR_H2 = 7700
"""The connection failed with the stream on it, or the peer broke HTTP/2."""
comptime ERR_H2_CONNECT = 7701
"""The origin couldn't be reached, or didn't answer as HTTP/2: nothing of
the request was sent."""
comptime ERR_H2_RESET = 7702
"""The peer reset the stream (`h2_reset_code`)."""
comptime ERR_H2_REFUSED = 7703
"""The peer didn't process the stream (GOAWAY past it, REFUSED_STREAM):
the request can be made again."""

comptime H2_HEAD = 0
"""`H2Wait`: the response's head. 0 once it is in."""
comptime H2_NEXT = 1
"""`H2Wait`: the next piece of the response's body. Its length, or 0 at
the end."""
comptime H2_SENT = 2
"""`H2Wait`: the piece given to `h2_send` has gone into frames. 0, or
`H2_STOPPED`."""
comptime H2_FAILED = -100
"""`H2Wait`: the stream failed (`h2_code`, `h2_message`)."""
comptime H2_OWN = -2
"""`H2Wait`'s deadline: the stream's own (`h2_set_due`), which may be
set, or moved, while the wait is under way."""
comptime H2_STOPPED = 1
"""`H2Wait` for `H2_SENT`: the peer has answered in full and wants no more
of the request's body."""

comptime _CONN_WINDOW = 16 * 1024 * 1024
"""What a connection's peer may have in flight, over all its streams."""
comptime _OUT_HIGH = 256 * 1024
"""Bytes waiting for the socket past which no more DATA is framed."""
comptime _MAX_BLOCK = 256 * 1024
"""A header block arriving in pieces, at most."""
comptime _MAX_REPLIES = 1024
"""Answers owed to the peer's control frames (PING, SETTINGS) at once."""
comptime _ROOM = 65536


@always_inline
def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _span(addr: Int, n: Int) -> Span[UInt8, ImmUntrackedOrigin]:
    return Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr), length=n)


# ------------------------------------------------------------------- fields


struct H2Fields(Copyable, Movable):
    """A header block's fields, in order (a request's pseudo-header fields
    first). Names are kept in lower case, as HTTP/2 sends them."""

    var data: List[UInt8]
    var spans: List[Int]
    """4 per field: where its name is in `data`, its length, and the
    value's."""

    def __init__(out self):
        self.data = List[UInt8]()
        self.spans = List[Int]()

    def add_raw(mut self, name: Int, name_len: Int, value: Int, value_len: Int):
        self.spans.append(len(self.data))
        self.spans.append(name_len)
        for i in range(name_len):
            var b = _b(name + i)
            self.data.append(UInt8(b + 32 if b >= 0x41 and b <= 0x5A else b))
        self.spans.append(len(self.data))
        self.spans.append(value_len)
        self.data.extend(_span(value, value_len))

    def add(mut self, name: StringSpan, value: StringSpan):
        self.add_raw(Int(name.unsafe_ptr()), name.byte_length(), Int(value.unsafe_ptr()), value.byte_length())

    def add_bytes(mut self, name: StringSpan, value: Span[UInt8, _]):
        self.add_raw(Int(name.unsafe_ptr()), name.byte_length(), Int(value.unsafe_ptr()), len(value))

    def count(self) -> Int:
        return len(self.spans) // 4

    def name(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        return StringSlice(unsafe_from_utf8=_span(Int(self.data.unsafe_ptr()) + self.spans[4 * i], self.spans[4 * i + 1]))

    def value_bytes(self, i: Int) -> Span[UInt8, ImmUntrackedOrigin]:
        return _span(Int(self.data.unsafe_ptr()) + self.spans[4 * i + 2], self.spans[4 * i + 3])

    def value(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        return StringSlice(unsafe_from_utf8=self.value_bytes(i))

    def find(self, name: StringSpan) -> Int:
        """The first field of that name (lower case), or -1."""
        for i in range(self.count()):
            if self.name(i) == name:
                return i
        return -1

    def get(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """The first field of that name's value, or ""."""
        var i = self.find(name)
        if i < 0:
            return StringSlice(unsafe_from_utf8=_span(Int(self.data.unsafe_ptr()), 0))
        return self.value(i)

    def clear(mut self):
        self.data.clear()
        self.spans.clear()


# ------------------------------------------------------------------ the pool


struct H2Origin(Copyable, Movable):
    """Where a pool's connections go, and how. `host` is a name, an IPv4
    address as `a.b.c.d` or an IPv6 address without brackets, as a URL's
    host is: any other host that ends in a number (`127.1`, `2130706433`,
    `0x7f.1`) is connected nowhere, and its requests fail with
    ERR_H2_CONNECT."""

    var host: String
    var port: Int
    var tls: Bool
    var verify: Int
    """VERIFY_FULL (the default), VERIFY_CA or VERIFY_NONE."""
    var trust: Int
    """A `TrustStore`'s `store` (the roots), which outlives the pool."""
    var identity: Int
    """A `TlsIdentity`'s `addr` (a client certificate), or 0."""
    var connect_timeout_ms: Int
    var max_conns: Int
    var window: Int
    """Bytes of a response a stream holds untaken, at most."""
    var max_header_list: Int
    """A response's head, or its trailers, at most (as RFC 9113 6.5.2
    measures)."""

    def __init__(out self, host: StringSpan, port: Int, tls: Bool = False, trust: Int = 0, identity: Int = 0):
        self.host = String(host)
        self.port = port
        self.tls = tls
        self.verify = VERIFY_FULL
        self.trust = trust
        self.identity = identity
        self.connect_timeout_ms = 5000
        self.max_conns = 8
        self.window = 256 * 1024
        self.max_header_list = 64 * 1024


struct _Pool(Movable):
    var executor: Int
    var origin: H2Origin
    var tables: Int
    var conns: List[Int]
    var closed: Bool
    var draining: Bool
    var holders: Int

    def __init__(out self, executor: Int, var origin: H2Origin, tables: Int):
        self.executor = executor
        self.origin = origin^
        self.tables = tables
        self.conns = List[Int]()
        self.closed = False
        self.draining = False
        self.holders = 1


comptime _PoolPtr = Pointer[_Pool, MutUntrackedOrigin]
comptime _TablesPtr = Pointer[HpackTables, MutUntrackedOrigin]


def _pool(addr: Int) -> _PoolPtr:
    return _PoolPtr(unsafe_from_address=addr)


@no_inline
def h2_pool_new(origin: H2Origin) -> Int:
    """A pool for the calling worker (0 outside one)."""
    var ex = current_executor()
    if Int(ex) == 0:
        return 0
    var t = unsafe_alloc[HpackTables](1)
    t.unsafe_write(HpackTables())
    var p = unsafe_alloc[_Pool](1)
    p.unsafe_write(_Pool(Int(ex), origin.copy(), Int(t)))
    return Int(p)


def _pool_unhold(addr: Int):
    var p = _pool(addr)
    p[].holders -= 1
    if p[].holders > 0:
        return
    var t = _TablesPtr(unsafe_from_address=p[].tables)
    t.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=t).unsafe_with_layout(Layout[HpackTables].single()))
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Pool].single()))


@no_inline
def h2_pool_drain(addr: Int):
    """A graceful stop: the streams under way finish, and each connection
    closes once it has none."""
    if addr == 0:
        return
    var p = _pool(addr)
    p[].draining = True
    for i in range(len(p[].conns)):
        _wake_driver(p[].conns[i])


@no_inline
def h2_pool_release(addr: Int):
    """Let go of the pool: its address isn't to be used again. One that
    wasn't closed stops gracefully: the streams under way finish, each
    connection closes once it carries none, and the pool goes with the
    last. Once for each `h2_pool_new`."""
    if addr == 0:
        return
    var p = _pool(addr)
    if not p[].closed:
        p[].draining = True
        for i in range(len(p[].conns)):
            _wake_driver(p[].conns[i])
    _pool_unhold(addr)


@no_inline
def h2_pool_close(addr: Int):
    """Close the pool: its connections go now, with the streams on them
    (ERR_CLOSED), and requests made later fail the same way, for as long
    as the pool is held: `h2_pool_release` is still owed, when no task can
    ask it for anything more."""
    if addr == 0:
        return
    var p = _pool(addr)
    if p[].closed:
        return
    p[].closed = True
    for i in range(len(p[].conns)):
        _wake_driver(p[].conns[i])


@no_inline
def h2_pool_conns(addr: Int) -> Int:
    return len(_pool(addr)[].conns) if addr != 0 else 0


@no_inline
def h2_pool_streams(addr: Int) -> Int:
    """Streams under way or waiting to start, over the pool's connections."""
    if addr == 0:
        return 0
    var p = _pool(addr)
    var n = 0
    for i in range(len(p[].conns)):
        n += len(_conn(p[].conns[i])[].streams) + len(_conn(p[].conns[i])[].pending)
    return n


# ------------------------------------------------------------------ a stream


struct _Stream(Movable):
    var executor: Int
    var conn: Int
    """Its connection while it is on one (waiting to start, or open); 0
    once it is finished, reset or lost."""
    var id: Int
    """0 until its HEADERS are written."""
    var holders: Int
    var request: H2Fields
    var to_head: Bool
    """The request is a HEAD: its response has no body, whatever length
    it gives."""
    var to_connect: Bool
    """The request is a CONNECT: what follows a 2xx answer is the tunnel,
    not a body, and a length the answer gives is ignored (RFC 9110
    9.3.6)."""
    # The request's body.
    var up: List[UInt8]
    """The piece in hand."""
    var up_sent: Int
    var up_end: Bool
    """The request ends with the piece in hand."""
    var up_ended: Bool
    """END_STREAM has been written."""
    var up_closed: Bool
    """The peer wants no more of it (NO_ERROR after its whole response)."""
    var send_window: Int
    var up_waiter: WaitToken
    var up_at: Int
    """When some of the request's body last went into frames (the
    executor's clock), or 0."""
    # The response.
    var status: Int
    var length: Int
    """Its content-length, or -1."""
    var expect: Int
    """How long its body must be: `length`, or -1 where that says nothing
    of it (a response to HEAD, a 204, a 304)."""
    var received: Int
    """Bytes of its body that have arrived."""
    var head: H2Fields
    var trailers: H2Fields
    var data: List[UInt8]
    """What has arrived and not been taken."""
    var piece: List[UInt8]
    """The piece last taken."""
    var ended: Bool
    """END_STREAM has arrived."""
    var recv_window: Int
    var unacked: Int
    """Bytes taken that the peer hasn't been given room for again."""
    var down_waiter: WaitToken
    var due: Int
    """The deadline of a wait that asks for the stream's own (`H2_OWN`):
    -1 for none."""
    var code: Int
    var message: String
    var reset_code: Int
    """The peer's RST_STREAM code, or -1."""

    def __init__(out self, executor: Int):
        self.executor = executor
        self.conn = 0
        self.id = 0
        self.holders = 1
        self.request = H2Fields()
        self.to_head = False
        self.to_connect = False
        self.up = List[UInt8]()
        self.up_sent = 0
        self.up_end = False
        self.up_ended = False
        self.up_closed = False
        self.send_window = 0
        self.up_waiter = WaitToken(0, 0, 0)
        self.up_at = 0
        self.status = 0
        self.length = -1
        self.expect = -1
        self.received = 0
        self.head = H2Fields()
        self.trailers = H2Fields()
        self.data = List[UInt8]()
        self.piece = List[UInt8]()
        self.ended = False
        self.recv_window = 0
        self.unacked = 0
        self.down_waiter = WaitToken(0, 0, 0)
        self.due = -1
        self.code = 0
        self.message = String()
        self.reset_code = -1


comptime _StreamPtr = Pointer[_Stream, MutUntrackedOrigin]


def _stream(addr: Int) -> _StreamPtr:
    return _StreamPtr(unsafe_from_address=addr)


def _wake_down(s: _StreamPtr):
    if s[].down_waiter.rec != 0:
        _ = exec_at(s[].executor)[].wake(s[].down_waiter, WAKE_NOTIFY)
        s[].down_waiter = WaitToken(0, 0, 0)


def _wake_up(s: _StreamPtr):
    if s[].up_waiter.rec != 0:
        _ = exec_at(s[].executor)[].wake(s[].up_waiter, WAKE_NOTIFY)
        s[].up_waiter = WaitToken(0, 0, 0)


def _stream_fail(s: _StreamPtr, code: Int, message: StringSpan):
    if s[].code == 0:
        s[].code = code
        s[].message = String(message)
    _wake_down(s)
    _wake_up(s)


# -------------------------------------------------------------- a connection

comptime _C_LOOKUP = 0
comptime _C_CONNECT = 1
comptime _C_READY = 3
comptime _C_DEAD = 4


struct _Conn(Movable):
    var pool: Int
    var executor: Int
    var state: Int
    var link: Link
    """The connection below the protocol: lookup, stream, TLS, bytes in
    (`mojo_http/client/link.mojo`)."""
    var deadline: Int
    var out: ByteBuf
    """Frames for the socket (sealed first, over TLS)."""
    var notify: WaitToken
    var task: RawTask
    var up: Bool
    """The peer's SETTINGS came: it speaks HTTP/2."""
    var enc: HpackEncoder
    var dec: HpackDecoder
    var hb: ByteBuf
    """A header block being written."""
    var scratch: ByteBuf
    var fields: List[Int]
    """A header block read: its bytes, and 4 ints a field."""
    var block: List[UInt8]
    """A header block arriving over several frames."""
    var cont_stream: Int
    """The stream whose CONTINUATION frames must come next, or 0."""
    var cont_end: Bool
    var streams: List[Int]
    """Open streams."""
    var pending: List[Int]
    """Requests not started, in order."""
    var next_id: Int
    var peer_max_streams: Int
    var peer_window: Int
    """The peer's SETTINGS_INITIAL_WINDOW_SIZE: a new stream's send window."""
    var peer_max_frame: Int
    var send_window: Int
    var recv_window: Int
    var recv_unacked: Int
    var goaway: Bool
    var replies: Int
    var stalled: Bool
    """DATA is waiting only for the socket to take what is queued."""
    var again: Bool
    """Something changed that the next turn should act on (a window
    opened, a stream's place came free)."""

    def __init__(out self, pool: Int, executor: Int, deadline: Int):
        self.pool = pool
        self.executor = executor
        self.state = _C_CONNECT
        self.link = Link()
        self.deadline = deadline
        self.out = ByteBuf(4096)
        self.notify = WaitToken(0, 0, 0)
        self.task = RawTask(0, 0)
        self.up = False
        self.enc = HpackEncoder()
        self.dec = HpackDecoder()
        self.hb = ByteBuf(1024)
        self.scratch = ByteBuf(1024)
        self.fields = List[Int]()
        self.block = List[UInt8]()
        self.cont_stream = 0
        self.cont_end = False
        self.streams = List[Int]()
        self.pending = List[Int]()
        self.next_id = 1
        self.peer_max_streams = 100
        self.peer_window = DEFAULT_WINDOW
        self.peer_max_frame = DEFAULT_MAX_FRAME
        self.send_window = DEFAULT_WINDOW
        self.recv_window = _CONN_WINDOW
        self.recv_unacked = 0
        self.goaway = False
        self.replies = 0
        self.stalled = False
        self.again = False


comptime _ConnPtr = Pointer[_Conn, MutUntrackedOrigin]


def _conn(addr: Int) -> _ConnPtr:
    return _ConnPtr(unsafe_from_address=addr)


@always_inline
def _link(c: _ConnPtr) -> LinkPtr:
    return LinkPtr(to=c[].link)


def _tables(c: _ConnPtr) -> _TablesPtr:
    return _TablesPtr(unsafe_from_address=_pool(c[].pool)[].tables)


def _wake_driver(addr: Int):
    var c = _conn(addr)
    if c[].notify.rec != 0:
        _ = exec_at(c[].executor)[].wake(c[].notify, WAKE_NOTIFY)
        c[].notify = WaitToken(0, 0, 0)


def _conn_new(pool: Int) -> Int:
    var p = _pool(pool)
    var ex = exec_at(p[].executor)
    var mem = unsafe_alloc[_Conn](1)
    mem.unsafe_write(_Conn(pool, p[].executor, deadline_after(ex[].now(), ms_to_ns(p[].origin.connect_timeout_ms))))
    var addr = Int(mem)
    var c = _conn(addr)
    # (A host that ends in a number and isn't `a.b.c.d` gets no address,
    # and no lookup: the connection fails as it starts.)
    if host_is_an_address_or_a_name(p[].origin.host) and link_begin(_link(c), p[].origin.host):
        c[].state = _C_LOOKUP
    p[].conns.append(addr)
    p[].holders += 1
    spawn(_driver(addr)).detach()
    return addr


def _route(pool: Int, sa: Int, avoid: Int):
    """Put a request on the connection with the fewest streams; a new one
    when there is none, or every one is as full as its peer allows."""
    var p = _pool(pool)
    var best = 0
    var best_load = 0
    for i in range(len(p[].conns)):
        var a = p[].conns[i]
        var c = _conn(a)
        if a == avoid or c[].state == _C_DEAD or c[].goaway or c[].next_id < 0:
            continue
        var load = len(c[].streams) + len(c[].pending)
        if best == 0 or load < best_load:
            best = a
            best_load = load
    if best == 0 or (best_load >= _conn(best)[].peer_max_streams and len(p[].conns) < p[].origin.max_conns):
        best = _conn_new(pool)
    _stream(sa)[].conn = best
    _conn(best)[].pending.append(sa)
    _wake_driver(best)


def _detach(c: _ConnPtr, sa: Int):
    """The stream is closed, as the connection sees it."""
    for i in range(len(c[].streams)):
        if c[].streams[i] == sa:
            c[].streams[i] = c[].streams[len(c[].streams) - 1]
            _ = c[].streams.pop()
            break
    _stream(sa)[].conn = 0
    if len(c[].pending) > 0:
        c[].again = True


def _find(c: _ConnPtr, id: Int) -> Int:
    for i in range(len(c[].streams)):
        if _stream(c[].streams[i])[].id == id:
            return c[].streams[i]
    return 0


def _die(addr: Int, code: Int, message: StringSpan):
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        return
    c[].state = _C_DEAD
    link_close(_link(c))
    var p = _pool(c[].pool)
    var others = False
    for i in range(len(p[].conns)):
        if p[].conns[i] == addr:
            p[].conns[i] = p[].conns[len(p[].conns) - 1]
            _ = p[].conns.pop()
            break
    for i in range(len(p[].conns)):
        if _conn(p[].conns[i])[].state != _C_DEAD and not _conn(p[].conns[i])[].goaway:
            others = True
    var open = List[Int]()
    swap(open, c[].streams)
    for i in range(len(open)):
        var s = _stream(open[i])
        s[].conn = 0
        _stream_fail(s, code, message)
    var waiting = List[Int]()
    swap(waiting, c[].pending)
    for i in range(len(waiting)):
        var s = _stream(waiting[i])
        s[].conn = 0
        # Not started: another connection will do, if this one had been up
        # (it isn't the origin that is unreachable) or another is.
        if (c[].up or others) and not p[].closed and code != ERR_CANCELLED:
            _route(c[].pool, waiting[i], addr)
        else:
            _stream_fail(s, code, message)


def _conn_error(addr: Int, h2_code: Int, message: StringSpan):
    """The peer broke the protocol: GOAWAY, as far as it will go, and the
    connection ends."""
    var c = _conn(addr)
    if c[].state != _C_READY:
        return
    if c[].up:
        append_frame_header(c[].out, 8, GOAWAY, 0, 0)
        append_u32(c[].out, 0)
        append_u32(c[].out, h2_code)
        _ = _flush(addr)
    _die(addr, ERR_H2 if c[].up else ERR_H2_CONNECT, message)


def _reset(addr: Int, sa: Int, h2_code: Int, code: Int, message: StringSpan):
    """A stream's own error: RST_STREAM, and it fails."""
    var c = _conn(addr)
    var s = _stream(sa)
    append_frame_header(c[].out, 4, RST_STREAM, 0, s[].id)
    append_u32(c[].out, h2_code)
    _detach(c, sa)
    _stream_fail(s, code, message)


# ---------------------------------------------------------------- the driver

comptime _STEP_DONE = 0
comptime _STEP_LOOKUP = 1
comptime _STEP_CONNECT = 2
comptime _STEP_WAIT = 3


@no_inline
def _driver_begin(addr: Int):
    var c = _conn(addr)
    var ex = exec_at(c[].executor)
    c[].task = RawTask(ex[].current, rec_at(ex[].current)[].gen)


@no_inline
def _conn_lookup(addr: Int) -> Int:
    return link_lookup_notice(_link(_conn(addr)))


@no_inline
def _conn_deadline(addr: Int) -> Int:
    return _conn(addr)[].deadline


@no_inline
def _conn_looked(addr: Int, status: Int):
    var c = _conn(addr)
    var r = link_looked(_link(c), status)
    ref host = _pool(c[].pool)[].origin.host
    if r == LINK_OK:
        c[].state = _C_CONNECT
    elif r == LINK_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    elif r == LINK_NO_NAME:
        _die(addr, ERR_H2_CONNECT, String("can't resolve ", host))
    else:
        _die(addr, ERR_TIMED_OUT, String("looking up ", host, " took too long"))


@no_inline
def _conn_connect(addr: Int) -> Connect:
    var c = _conn(addr)
    return link_connect(_link(c), _pool(c[].pool)[].origin.port, c[].deadline)


def _preface(c: _ConnPtr):
    """What a client says first (RFC 9113 3.4): the preface, its SETTINGS,
    and room for the connection."""
    ref o = _pool(c[].pool)[].origin
    c[].out.append_str(PREFACE)
    append_frame_header(c[].out, 18, SETTINGS, 0, 0)
    append_setting(c[].out, SETTINGS_ENABLE_PUSH, 0)
    append_setting(c[].out, SETTINGS_INITIAL_WINDOW_SIZE, o.window)
    append_setting(c[].out, SETTINGS_MAX_HEADER_LIST_SIZE, o.max_header_list)
    append_frame_header(c[].out, 4, WINDOW_UPDATE, 0, 0)
    append_u32(c[].out, _CONN_WINDOW - DEFAULT_WINDOW)


@no_inline
def _conn_connected(addr: Int, result: ConnectResult):
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        if result.ok():
            result.stream.close()
        return
    ref o = _pool(c[].pool)[].origin
    var r = link_connected(_link(c), result)
    if r == LINK_OK:
        c[].state = _C_READY
        c[].deadline = -1
        if o.tls:
            c[].link.tls = tls_client_new(o.trust, o.host, _ip_bytes(o.host), alpn="h2", verify=o.verify, identity=o.identity)
            if tls_code(c[].link.tls) != 0:
                _die(addr, ERR_H2_CONNECT, String("TLS to the origin failed: ", tls_why(c[].link.tls)))
                return
        _preface(c)
    elif r == LINK_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    elif r == LINK_LATE:
        _die(addr, ERR_TIMED_OUT, "connecting took too long")
    elif r == LINK_REFUSED:
        _die(addr, ERR_H2_CONNECT, String("can't connect to ", o.host, ":", o.port, " (", c[].link.errno, ")"))


def _backlog(c: _ConnPtr) -> Bool:
    """Whether there are bytes the socket could be given now."""
    if c[].link.tls != 0:
        return tls_out_len(c[].link.tls) > 0 or (c[].out.readable() > 0 and tls_open(c[].link.tls))
    return c[].out.readable() > 0


def _queued(c: _ConnPtr) -> Int:
    """Bytes waiting for the socket."""
    return c[].out.readable() + (tls_out_len(c[].link.tls) if c[].link.tls != 0 else 0)


def _lost(c: _ConnPtr) -> Int:
    """What a connection's failure is to its streams: lost with them on
    it, or never reached."""
    return ERR_H2 if c[].up else ERR_H2_CONNECT


def _flush(addr: Int) -> Bool:
    """Write what can be written now (over TLS: sealed, once the handshake
    is done, then the records); False if the connection died."""
    var c = _conn(addr)
    var l = _link(c)
    if c[].link.tls != 0:
        var took = link_seal(l, c[].out.read_ptr(), c[].out.readable())
        if took == LINK_TLS:
            _die(addr, _lost(c), String("TLS to the origin failed: ", tls_why(c[].link.tls)))
            return False
        if took > 0:
            c[].out.clear()
        if link_send_records(l) != LINK_OK:
            _die(addr, _lost(c), String("writing to the origin failed (errno ", c[].link.errno, ")"))
            return False
        if not link_records_pending(l):
            c[].replies = 0
        return True
    var n = link_send(l, c[].out.read_ptr(), c[].out.readable())
    if n < 0:
        _die(addr, _lost(c), String("writing to the origin failed (errno ", c[].link.errno, ")"))
        return False
    c[].out.consume(n)
    if c[].out.readable() == 0:
        c[].out.clear()
        c[].replies = 0
    return True


def _fill(addr: Int) -> Int:
    """Read what's there: bytes read, 0 for nothing now, -1 if the
    connection died."""
    var c = _conn(addr)
    var l = _link(c)
    _ = link_room(l)
    var n = link_recv(l)
    if c[].link.opened:
        c[].link.opened = False
        if not tls_alpn_chosen(c[].link.tls):
            _die(addr, ERR_H2_CONNECT, "the origin didn't agree to HTTP/2 (no ALPN h2)")
            return -1
    if n >= 0:
        return n
    if n == LINK_TLS:
        _die(addr, _lost(c), String("TLS to the origin failed: ", tls_why(c[].link.tls)))
    elif n == LINK_EOF:
        _die(addr, _lost(c), "the origin closed the connection")
    else:
        _die(addr, _lost(c), String("reading from the origin failed (errno ", c[].link.errno, ")"))
    return -1


def _begin_streams(addr: Int):
    """Start the requests waiting, while the peer allows more streams: each
    its HEADERS (and CONTINUATIONs, past a frame's size), in order."""
    var c = _conn(addr)
    var t = _tables(c)
    while len(c[].pending) > 0 and len(c[].streams) < c[].peer_max_streams and not c[].goaway and c[].next_id > 0:
        var sa = c[].pending.pop(0)
        var s = _stream(sa)
        s[].id = c[].next_id
        c[].next_id += 2
        if c[].next_id > MAX_WINDOW:
            c[].next_id = -1  # the connection's stream identifiers are used up
        s[].send_window = c[].peer_window
        s[].recv_window = _pool(c[].pool)[].origin.window
        c[].streams.append(sa)
        c[].hb.clear()
        c[].enc.begin_block(c[].hb)
        var base = Int(s[].request.data.unsafe_ptr())
        for i in range(s[].request.count()):
            c[].enc.field(
                c[].hb,
                t[],
                base + s[].request.spans[4 * i],
                s[].request.spans[4 * i + 1],
                base + s[].request.spans[4 * i + 2],
                s[].request.spans[4 * i + 3],
            )
        var total = c[].hb.readable()
        var first = min(total, c[].peer_max_frame)
        var end_stream = s[].up_end and len(s[].up) == 0
        var flags = (FLAG_END_HEADERS if first == total else 0) | (FLAG_END_STREAM if end_stream else 0)
        append_frame_header(c[].out, first, HEADERS, flags, s[].id)
        c[].out.append(c[].hb.read_ptr(), first)
        var at = first
        while at < total:
            var n = min(total - at, c[].peer_max_frame)
            append_frame_header(c[].out, n, CONTINUATION, FLAG_END_HEADERS if at + n == total else 0, s[].id)
            c[].out.append(c[].hb.read_ptr() + at, n)
            at += n
        if end_stream:
            s[].up_ended = True
            _wake_up(s)  # (a wait for the request's end is over)
        s[].request.clear()
    if c[].next_id < 0 and len(c[].pending) > 0:
        # No identifiers left here: what waits goes to another connection.
        var waiting = List[Int]()
        swap(waiting, c[].pending)
        for i in range(len(waiting)):
            _route(c[].pool, waiting[i], addr)


def _send_data(addr: Int):
    """Frame the request bodies in hand, a frame a stream in turn, within
    each stream's window and the connection's, until the socket has enough
    waiting."""
    var c = _conn(addr)
    c[].stalled = False
    var progressed = True
    while progressed:
        progressed = False
        var i = 0
        while i < len(c[].streams):
            var sa = c[].streams[i]
            var s = _stream(sa)
            i += 1
            if s[].up_ended or s[].up_closed:
                continue
            var left = len(s[].up) - s[].up_sent
            if left == 0 and not s[].up_end:
                continue
            if _queued(c) >= _OUT_HIGH:
                c[].stalled = True
                return
            var n = 0
            if left > 0:
                n = min(min(left, c[].peer_max_frame), min(s[].send_window, c[].send_window))
                if n <= 0:
                    continue
            var end = s[].up_end and n == left
            append_frame_header(c[].out, n, DATA, FLAG_END_STREAM if end else 0, s[].id)
            if n > 0:
                c[].out.append(Int(s[].up.unsafe_ptr()) + s[].up_sent, n)
                s[].up_sent += n
                s[].send_window -= n
                c[].send_window -= n
                s[].up_at = exec_at(c[].executor)[].now()
            progressed = True
            if s[].up_sent == len(s[].up):
                s[].up.clear()
                s[].up_sent = 0
                _wake_up(s)
            if end:
                s[].up_ended = True
                if s[].ended:
                    _detach(c, sa)
                    i -= 1  # another stream took its place in the list


def _is_status(p: Int, n: Int) -> Bool:
    """Whether the field's name is `:status`."""
    var want = ":status".as_bytes()
    if n != len(want):
        return False
    for i in range(n):
        if _b(p + i) != Int(want[i]):
            return False
    return True


def _status_of(p: Int, n: Int) -> Int:
    if n != 3:
        return -1
    var v = 0
    for i in range(3):
        var d = _b(p + i) - 48
        if d < 0 or d > 9:
            return -1
        v = v * 10 + d
    return v


def _number(p: Int, n: Int) -> Int:
    """A decimal, or -1."""
    if n == 0 or n > 18:
        return -1
    var v = 0
    for i in range(n):
        var d = _b(p + i) - 48
        if d < 0 or d > 9:
            return -1
        v = v * 10 + d
    return v


def _field_ok(np: Int, nl: Int, vp: Int, vl: Int) -> Bool:
    """Whether a response may have the field (RFC 9113 8.2.1, 8.2.2), as
    the server asks of a request's: its name a token with no upper case,
    its value without NUL, CR, LF or any other control byte and without
    space at either end, and not one of HTTP/1.1's connection's own."""
    if not is_token(np, nl) or not sendable_value(vp, vl):
        return False
    for i in range(nl):
        if _b(np + i) >= 0x41 and _b(np + i) <= 0x5A:
            return False
    return not (
        eq_ignore_case(np, nl, "connection")
        or eq_ignore_case(np, nl, "keep-alive")
        or eq_ignore_case(np, nl, "proxy-connection")
        or eq_ignore_case(np, nl, "transfer-encoding")
        or eq_ignore_case(np, nl, "upgrade")
    )


def _short(s: _StreamPtr) -> Bool:
    """Whether the response, ending now, is short of the length it gave
    (RFC 9113 8.1.1)."""
    return s[].expect >= 0 and s[].received != s[].expect


def _block_done(addr: Int, sid: Int, end_stream: Bool, blk: Int, n: Int) -> Bool:
    """A whole header block: decoded whatever becomes of it (the decoder's
    table is the connection's), then the stream's head, an interim
    response, or its trailers. False if the connection ended."""
    var c = _conn(addr)
    var o_max = _pool(c[].pool)[].origin.max_header_list
    c[].scratch.clear()
    c[].fields.clear()
    var code = c[].dec.decode(_tables(c)[], blk, n, c[].scratch, c[].fields, o_max)
    if code == HPACK_COMPRESSION_ERROR:
        _conn_error(addr, 9, "the origin's header compression is broken")
        return False
    if code == LIST_ABUSIVE:
        _conn_error(addr, ENHANCE_YOUR_CALM, "the origin sent far too many header fields")
        return False
    var sa = _find(c, sid)
    if sa == 0:
        return True  # a stream given up meanwhile
    var s = _stream(sa)
    if code == LIST_TOO_LARGE:
        _reset(addr, sa, CANCEL, ERR_H2, "the response's fields are larger than the client takes")
        return True
    var base = c[].scratch.ptr()
    var count = len(c[].fields) // 4
    if s[].status == 0:
        var status = -1
        if count > 0 and _is_status(base + c[].fields[0], c[].fields[1]):
            status = _status_of(base + c[].fields[2], c[].fields[3])
        if status < 100:
            _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "a response with no status")
            return True
        if status < 200:
            if end_stream:
                _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "an interim response ended the stream")
            return True
        for k in range(1, count):
            var np = base + c[].fields[4 * k]
            var nl = c[].fields[4 * k + 1]
            if nl > 0 and _b(np) == 0x3A:
                _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "a response with pseudo-header fields it mustn't have")
                return True
            var vp = base + c[].fields[4 * k + 2]
            var vl = c[].fields[4 * k + 3]
            if not _field_ok(np, nl, vp, vl):
                _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "a response with a field HTTP/2 doesn't allow")
                return True
            s[].head.add_raw(np, nl, vp, vl)
            if nl == 14 and s[].head.name(s[].head.count() - 1) == "content-length":
                # One length, however often it is said.
                var v = _number(vp, vl)
                if v < 0 or (s[].length >= 0 and v != s[].length):
                    _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "a response with a content-length that isn't one length")
                    return True
                s[].length = v
        if status != 204 and status != 304 and not s[].to_head and not (s[].to_connect and status < 300):
            s[].expect = s[].length
        if end_stream and _short(s):
            _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "the response's body isn't the length it gave")
            return True
        s[].status = status
    else:
        if s[].ended:
            # The response has ended (the stream stays open only for the
            # request's body): nothing more may come on it (RFC 9113 5.1,
            # half-closed (remote)). Without this a peer could add trailers
            # for as long as the request went on.
            _reset(addr, sa, STREAM_CLOSED, ERR_H2, "fields after the response ended")
            return True
        if not end_stream:
            _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "fields after the response's head that don't end it")
            return True
        for k in range(count):
            var np = base + c[].fields[4 * k]
            var nl = c[].fields[4 * k + 1]
            if nl > 0 and _b(np) == 0x3A:
                _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "pseudo-header fields in the response's trailers")
                return True
            if not _field_ok(np, nl, base + c[].fields[4 * k + 2], c[].fields[4 * k + 3]):
                _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "trailers with a field HTTP/2 doesn't allow")
                return True
            s[].trailers.add_raw(np, nl, base + c[].fields[4 * k + 2], c[].fields[4 * k + 3])
        if _short(s):
            _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "the response's body isn't the length it gave")
            return True
    if end_stream:
        s[].ended = True
        if s[].up_ended:
            _detach(c, sa)
    _wake_down(s)
    return True


def _on_headers(addr: Int, sid: Int, flags: Int, payload: Int, length: Int) -> Bool:
    var c = _conn(addr)
    if sid == 0 or sid % 2 == 0:
        _conn_error(addr, PROTOCOL_ERROR, "HEADERS on a stream that isn't this client's")
        return False
    var off = 0
    var pad = 0
    if flags & FLAG_PADDED != 0:
        if length < 1:
            _conn_error(addr, FRAME_SIZE_ERROR, "a HEADERS frame too short")
            return False
        pad = _b(payload)
        off = 1
    if flags & FLAG_PRIORITY != 0:
        off += 5
    if off + pad > length:
        _conn_error(addr, PROTOCOL_ERROR, "a HEADERS frame's padding is longer than the frame")
        return False
    var blk = payload + off
    var n = length - off - pad
    var end_stream = flags & FLAG_END_STREAM != 0
    if flags & FLAG_END_HEADERS != 0:
        return _block_done(addr, sid, end_stream, blk, n)
    c[].cont_stream = sid
    c[].cont_end = end_stream
    c[].block.clear()
    c[].block.extend(_span(blk, n))
    return True


def _on_continuation(addr: Int, sid: Int, flags: Int, payload: Int, length: Int) -> Bool:
    var c = _conn(addr)
    if c[].cont_stream == 0 or sid != c[].cont_stream:
        _conn_error(addr, PROTOCOL_ERROR, "a CONTINUATION frame out of place")
        return False
    if len(c[].block) + length > _MAX_BLOCK:
        _conn_error(addr, ENHANCE_YOUR_CALM, "a header block far too large")
        return False
    c[].block.extend(_span(payload, length))
    if flags & FLAG_END_HEADERS == 0:
        return True
    c[].cont_stream = 0
    var block = List[UInt8]()
    swap(block, c[].block)
    var ok = _block_done(addr, sid, c[].cont_end, Int(block.unsafe_ptr()), len(block))
    _ = block^
    return ok


def _conn_credit(c: _ConnPtr, n: Int):
    """`n` bytes of DATA came: the connection's room for them is given
    back as they arrive (a stream's is, as its bytes are taken)."""
    c[].recv_unacked += n
    if c[].recv_unacked >= _CONN_WINDOW // 2:
        append_frame_header(c[].out, 4, WINDOW_UPDATE, 0, 0)
        append_u32(c[].out, c[].recv_unacked)
        c[].recv_window += c[].recv_unacked
        c[].recv_unacked = 0


def _stream_credit(c: _ConnPtr, s: _StreamPtr, n: Int):
    """`n` bytes of the stream's are done with: room for them again, once
    it is worth a frame."""
    s[].unacked += n
    if s[].ended or s[].unacked < _pool(c[].pool)[].origin.window // 2:
        return
    append_frame_header(c[].out, 4, WINDOW_UPDATE, 0, s[].id)
    append_u32(c[].out, s[].unacked)
    s[].recv_window += s[].unacked
    s[].unacked = 0


def _on_data(addr: Int, sid: Int, flags: Int, payload: Int, length: Int) -> Bool:
    var c = _conn(addr)
    if sid == 0:
        _conn_error(addr, PROTOCOL_ERROR, "DATA on stream 0")
        return False
    var data = payload
    var n = length
    if flags & FLAG_PADDED != 0:
        if length < 1 or _b(payload) >= length:
            _conn_error(addr, PROTOCOL_ERROR, "a DATA frame's padding is longer than the frame")
            return False
        data = payload + 1
        n = length - 1 - _b(payload)
    c[].recv_window -= length
    if c[].recv_window < 0:
        _conn_error(addr, FLOW_CONTROL_ERROR, "the origin sent more than the connection's window")
        return False
    _conn_credit(c, length)
    var sa = _find(c, sid)
    if sa == 0:
        if sid % 2 == 0 or (c[].next_id > 0 and sid >= c[].next_id):
            _conn_error(addr, PROTOCOL_ERROR, "DATA on a stream that was never opened")
            return False
        return True  # a stream given up meanwhile
    var s = _stream(sa)
    if s[].status == 0 or s[].ended:
        _reset(addr, sa, STREAM_CLOSED if s[].ended else PROTOCOL_ERROR, ERR_H2, "DATA where the response has none")
        return True
    s[].recv_window -= length
    if s[].recv_window < 0:
        _reset(addr, sa, FLOW_CONTROL_ERROR, ERR_H2, "the origin sent more than the stream's window")
        return True
    s[].received += n
    if s[].expect >= 0 and (s[].received > s[].expect or (flags & FLAG_END_STREAM != 0 and _short(s))):
        _reset(addr, sa, PROTOCOL_ERROR, ERR_H2, "the response's body isn't the length it gave")
        return True
    if n > 0:
        s[].data.extend(_span(data, n))
    if flags & FLAG_END_STREAM != 0:
        s[].ended = True
        if s[].up_ended:
            _detach(c, sa)
    elif length > n:
        _stream_credit(c, s, length - n)  # padding is taken as it comes
    _wake_down(s)
    return True


def _on_rst(addr: Int, sid: Int, payload: Int, length: Int) -> Bool:
    var c = _conn(addr)
    if length != 4:
        _conn_error(addr, FRAME_SIZE_ERROR, "an RST_STREAM frame of the wrong size")
        return False
    if sid == 0:
        _conn_error(addr, PROTOCOL_ERROR, "RST_STREAM on stream 0")
        return False
    var sa = _find(c, sid)
    if sa == 0:
        return True
    var s = _stream(sa)
    var code = u32(payload)
    _detach(c, sa)
    if code == NO_ERROR and s[].ended:
        # A whole response, and no wish for the rest of the request.
        s[].up_closed = True
        s[].up.clear()
        _wake_up(s)
        return True
    s[].reset_code = code
    if code == REFUSED_STREAM:
        _stream_fail(s, ERR_H2_REFUSED, "the origin refused the stream")
    else:
        _stream_fail(s, ERR_H2_RESET, String("the origin reset the stream (code ", code, ")"))
    return True


def _on_settings(addr: Int, sid: Int, flags: Int, payload: Int, length: Int) -> Bool:
    var c = _conn(addr)
    if sid != 0:
        _conn_error(addr, PROTOCOL_ERROR, "SETTINGS on a stream")
        return False
    if flags & FLAG_ACK != 0:
        if length != 0:
            _conn_error(addr, FRAME_SIZE_ERROR, "a SETTINGS acknowledgement with a payload")
            return False
        return True
    if length % 6 != 0:
        _conn_error(addr, FRAME_SIZE_ERROR, "a SETTINGS frame of the wrong size")
        return False
    for i in range(length // 6):
        var id = _b(payload + 6 * i) << 8 | _b(payload + 6 * i + 1)
        var value = u32(payload + 6 * i + 2)
        if id == SETTINGS_HEADER_TABLE_SIZE:
            c[].enc.set_peer_limit(value)
        elif id == SETTINGS_MAX_CONCURRENT_STREAMS:
            c[].peer_max_streams = value
        elif id == SETTINGS_INITIAL_WINDOW_SIZE:
            if value > MAX_WINDOW:
                _conn_error(addr, FLOW_CONTROL_ERROR, "an initial window larger than HTTP/2 allows")
                return False
            var delta = value - c[].peer_window
            c[].peer_window = value
            for k in range(len(c[].streams)):
                var s = _stream(c[].streams[k])
                s[].send_window += delta
                if s[].send_window > MAX_WINDOW:
                    _conn_error(addr, FLOW_CONTROL_ERROR, "a stream's window larger than HTTP/2 allows")
                    return False
        elif id == SETTINGS_MAX_FRAME_SIZE:
            if value < DEFAULT_MAX_FRAME or value > 16777215:
                _conn_error(addr, PROTOCOL_ERROR, "a frame size HTTP/2 doesn't allow")
                return False
            c[].peer_max_frame = value
    c[].up = True
    c[].again = True
    append_frame_header(c[].out, 0, SETTINGS, FLAG_ACK, 0)
    c[].replies += 1
    return True


def _on_goaway(addr: Int, sid: Int, payload: Int, length: Int) -> Bool:
    var c = _conn(addr)
    if sid != 0:
        _conn_error(addr, PROTOCOL_ERROR, "GOAWAY on a stream")
        return False
    if length < 8:
        _conn_error(addr, FRAME_SIZE_ERROR, "a GOAWAY frame too short")
        return False
    var last = u32(payload) & 0x7FFFFFFF
    c[].goaway = True
    # What it didn't take can be asked again, elsewhere.
    var i = 0
    while i < len(c[].streams):
        var sa = c[].streams[i]
        var s = _stream(sa)
        if s[].id > last:
            _detach(c, sa)
            _stream_fail(s, ERR_H2_REFUSED, "the origin is closing the connection and didn't take the request")
        else:
            i += 1
    var waiting = List[Int]()
    swap(waiting, c[].pending)
    for k in range(len(waiting)):
        if _pool(c[].pool)[].closed:
            _stream(waiting[k])[].conn = 0
            _stream_fail(_stream(waiting[k]), ERR_CLOSED, "the client is closed")
        else:
            _route(c[].pool, waiting[k], addr)
    return True


def _on_window(addr: Int, sid: Int, payload: Int, length: Int) -> Bool:
    var c = _conn(addr)
    if length != 4:
        _conn_error(addr, FRAME_SIZE_ERROR, "a WINDOW_UPDATE frame of the wrong size")
        return False
    var inc = u32(payload) & 0x7FFFFFFF
    if sid == 0:
        if inc == 0 or c[].send_window + inc > MAX_WINDOW:
            _conn_error(addr, PROTOCOL_ERROR if inc == 0 else FLOW_CONTROL_ERROR, "a window update HTTP/2 doesn't allow")
            return False
        c[].send_window += inc
        c[].again = True
        return True
    var sa = _find(c, sid)
    if sa == 0:
        return True
    var s = _stream(sa)
    if inc == 0 or s[].send_window + inc > MAX_WINDOW:
        _reset(addr, sa, PROTOCOL_ERROR if inc == 0 else FLOW_CONTROL_ERROR, ERR_H2, "a window update HTTP/2 doesn't allow")
        return True
    s[].send_window += inc
    c[].again = True
    return True


def _process(addr: Int) -> Bool:
    """Each whole frame that has arrived. False if the connection ended."""
    var c = _conn(addr)
    while c[].link.in_end - c[].link.in_start >= FRAME_HEADER:
        var p = Int(c[].link.inbuf.unsafe_ptr()) + c[].link.in_start
        var length = frame_length(p)
        var kind = frame_type(p)
        var flags = frame_flags(p)
        var sid = frame_stream(p)
        if length > DEFAULT_MAX_FRAME:
            if c[].up:
                _conn_error(addr, FRAME_SIZE_ERROR, "a frame larger than this client takes")
            else:
                _die(addr, ERR_H2_CONNECT, "the origin didn't answer as HTTP/2")
            return False
        if not c[].up and (kind != SETTINGS or flags & FLAG_ACK != 0):
            _die(addr, ERR_H2_CONNECT, "the origin didn't answer as HTTP/2")
            return False
        if c[].link.in_end - c[].link.in_start < FRAME_HEADER + length:
            return True
        var payload = p + FRAME_HEADER
        c[].link.in_start += FRAME_HEADER + length
        if c[].cont_stream != 0 and kind != CONTINUATION:
            _conn_error(addr, PROTOCOL_ERROR, "a header block interrupted")
            return False
        var ok = True
        if kind == DATA:
            ok = _on_data(addr, sid, flags, payload, length)
        elif kind == HEADERS:
            ok = _on_headers(addr, sid, flags, payload, length)
        elif kind == CONTINUATION:
            ok = _on_continuation(addr, sid, flags, payload, length)
        elif kind == RST_STREAM:
            ok = _on_rst(addr, sid, payload, length)
        elif kind == SETTINGS:
            ok = _on_settings(addr, sid, flags, payload, length)
        elif kind == PING:
            if length != 8 or sid != 0:
                _conn_error(addr, FRAME_SIZE_ERROR if length != 8 else PROTOCOL_ERROR, "a malformed PING")
                return False
            if flags & FLAG_ACK == 0:
                append_frame_header(c[].out, 8, PING, FLAG_ACK, 0)
                c[].out.append(payload, 8)
                c[].replies += 1
        elif kind == GOAWAY:
            ok = _on_goaway(addr, sid, payload, length)
        elif kind == WINDOW_UPDATE:
            ok = _on_window(addr, sid, payload, length)
        elif kind == PUSH_PROMISE:
            _conn_error(addr, PROTOCOL_ERROR, "a push, which this client refused")
            return False
        elif kind == PRIORITY:
            if length != 5:
                _conn_error(addr, FRAME_SIZE_ERROR, "a PRIORITY frame of the wrong size")
                return False
        if not ok or c[].state == _C_DEAD:
            return False
        if c[].replies > _MAX_REPLIES:
            _conn_error(addr, ENHANCE_YOUR_CALM, "the origin asks for answers faster than it reads them")
            return False
    return True


def _idle_end(c: _ConnPtr) -> Bool:
    """Nothing on it, and no reason to keep it."""
    if len(c[].streams) > 0 or len(c[].pending) > 0:
        return False
    return c[].goaway or c[].next_id < 0 or _pool(c[].pool)[].draining


@no_inline
def _drive(addr: Int) -> Int:
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        return _STEP_DONE
    if _pool(c[].pool)[].closed:
        _die(addr, ERR_CLOSED, "the client is closed")
        return _STEP_DONE
    if c[].state == _C_LOOKUP:
        return _STEP_LOOKUP
    if c[].state == _C_CONNECT:
        if link_has_address(_link(c)):
            return _STEP_CONNECT
        ref o = _pool(c[].pool)[].origin
        if not host_is_an_address_or_a_name(o.host):
            _die(addr, ERR_H2_CONNECT, String("can't connect to ", o.host, ": an IPv4 address is four decimal numbers, a.b.c.d"))
            return _STEP_DONE
        _die(addr, ERR_H2_CONNECT, String("can't connect to ", o.host, ":", o.port))
        return _STEP_DONE
    if not c[].link.stream.is_valid():
        _die(addr, _lost(c), "the connection closed")
        return _STEP_DONE
    for _ in range(4):
        if _idle_end(c):
            _die(addr, ERR_CLOSED, "the connection is done with")
            return _STEP_DONE
        c[].again = False
        _begin_streams(addr)
        _send_data(addr)
        if not _flush(addr):
            return _STEP_DONE
        var got = _fill(addr)
        if got < 0:
            return _STEP_DONE
        if not _process(addr):
            return _STEP_DONE
        if got == 0 and not c[].again:
            break
    return _STEP_WAIT


@no_inline
def _wait_step(addr: Int, resumed: Bool) -> Int:
    var c = _conn(addr)
    var ex = exec_at(c[].executor)
    if resumed:
        c[].notify = WaitToken(0, 0, 0)
        return io_wake_check(Int(ex))
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if c[].state == _C_DEAD or not c[].link.stream.is_valid():
        return 0
    var l = _link(c)
    var backlog = _backlog(c)
    var more = (
        link_readable(l)
        or (backlog and link_writable(l))
        or c[].again
        or (c[].stalled and _queued(c) < _OUT_HIGH)
        or _idle_end(c)
        or _pool(c[].pool)[].closed
    )
    if more:
        if io_budget_yield(Int(ex)):
            return IO_PENDING
        return 0
    var tok = ex[].begin_wait()
    link_wait(l, tok, backlog)
    c[].notify = tok
    return IO_PENDING


struct _Wait:
    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _wait_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_conn(self.addr)[].executor))
            code = _wait_step(self.addr, True)
        return code


@no_inline
def _conn_woke(addr: Int, code: Int):
    if code == ERR_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")


@no_inline
def _conn_end(addr: Int):
    var c = _conn(addr)
    _die(addr, ERR_CLOSED, "the connection closed")
    var pool = c[].pool
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Conn].single()))
    _pool_unhold(pool)


__async def _driver(addr: Int) -> Int:
    _driver_begin(addr)
    while True:
        var step = _drive(addr)
        if step == _STEP_DONE:
            break
        if step == _STEP_LOOKUP:
            var st = __await wait_notice_until(_conn_lookup(addr), _conn_deadline(addr))
            _conn_looked(addr, st.code)
        elif step == _STEP_CONNECT:
            var op = _conn_connect(addr)
            var r = __await op
            _conn_connected(addr, r)
        else:
            var code = __await _Wait(addr)
            _conn_woke(addr, code)
    _conn_end(addr)
    return 0


# ------------------------------------------------------- a request's handle


def _request_new(pool: Int, fields: H2Fields) -> Int:
    """A request's stream, with its fields and not yet on a connection
    (`_route`); failed already if the pool is closed or this isn't its
    worker."""
    var ex = current_executor()
    var mem = unsafe_alloc[_Stream](1)
    mem.unsafe_write(_Stream(Int(ex)))
    var addr = Int(mem)
    var s = _stream(addr)
    if pool == 0 or Int(ex) == 0 or _pool(pool)[].closed or _pool(pool)[].executor != Int(ex):
        s[].code = ERR_CLOSED
        s[].message = String("the HTTP/2 client is closed, or this isn't its worker")
        return addr
    s[].request = fields.copy()
    s[].to_head = fields.get(":method") == "HEAD"
    s[].to_connect = fields.get(":method") == "CONNECT"
    return addr


@no_inline
def h2_request(pool: Int, fields: H2Fields, body: Int = 0, body_len: Int = 0, end: Bool = True) -> Int:
    """Begin a request: its stream (never 0; failed already if the pool is
    closed or this isn't its worker). `fields` are the pseudo-header fields
    and the rest, in order; `body` is the body's first piece (copied), and
    `end` says that is all of it."""
    var addr = _request_new(pool, fields)
    var s = _stream(addr)
    if s[].code != 0:
        return addr
    if body_len > 0:
        s[].up.extend(_span(body, body_len))
    s[].up_end = end
    _route(pool, addr, 0)
    return addr


@no_inline
def h2_request_take(pool: Int, fields: H2Fields, mut body: List[UInt8]) -> Int:
    """`h2_request` with the whole body, taken rather than copied (`body`
    is left empty)."""
    var addr = _request_new(pool, fields)
    var s = _stream(addr)
    if s[].code != 0:
        return addr
    swap(s[].up, body)
    s[].up_end = True
    _route(pool, addr, 0)
    return addr


@no_inline
def h2_set_due(addr: Int, due: Int):
    """Set the stream's own deadline (`H2_OWN`: absolute, -1 for none). A
    wait under way on the response takes it up at once."""
    var s = _stream(addr)
    s[].due = due
    _wake_down(s)


@no_inline
def h2_sent_at(addr: Int) -> Int:
    """When some of the request's body last went into frames (the
    executor's clock), or 0 if none has."""
    return _stream(addr)[].up_at


@no_inline
def h2_hold(addr: Int):
    """Another task takes a share of the stream (and `h2_release`s it)."""
    _stream(addr)[].holders += 1


@no_inline
def h2_cancel(addr: Int):
    """Give the request up now: the peer is told (RST_STREAM CANCEL), and
    whoever waits on the stream finds it failed (ERR_CLOSED)."""
    var s = _stream(addr)
    if s[].conn != 0:
        var c = _conn(s[].conn)
        var conn = s[].conn
        if s[].id == 0:
            for i in range(len(c[].pending)):
                if c[].pending[i] == addr:
                    _ = c[].pending.pop(i)
                    break
            s[].conn = 0
        else:
            append_frame_header(c[].out, 4, RST_STREAM, 0, s[].id)
            append_u32(c[].out, CANCEL)
            _detach(c, addr)
        _wake_driver(conn)
    if not s[].ended:
        _stream_fail(s, ERR_CLOSED, "the request was given up")
    else:
        _wake_up(s)


@no_inline
def h2_release(addr: Int):
    """Let go of the stream. The last to: an unfinished request is reset,
    and the record goes."""
    if addr == 0:
        return
    var s = _stream(addr)
    s[].holders -= 1
    if s[].holders > 0:
        return
    if s[].conn != 0:
        h2_cancel(addr)
    s.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[_Stream].single()))


@no_inline
def h2_send(addr: Int, data: Int, n: Int, end: Bool = False):
    """The next piece of the request's body (copied), `end` if it is the
    last; `H2_SENT` then waits for it to go. One piece at a time."""
    var s = _stream(addr)
    if s[].code != 0 or s[].up_end or s[].up_closed:
        return
    if n > 0:
        s[].up.extend(_span(data, n))
    s[].up_end = end
    if s[].conn != 0:
        _wake_driver(s[].conn)


def _take(s: _StreamPtr) -> Int:
    """The next piece, if there is one: its length, 0 at the end,
    H2_FAILED, or IO_PENDING for nothing yet."""
    s[].piece.clear()
    if len(s[].data) > 0:
        swap(s[].piece, s[].data)
        var n = len(s[].piece)
        if s[].conn != 0:
            var c = _conn(s[].conn)
            var before = c[].out.readable()
            _stream_credit(c, s, n)
            if c[].out.readable() != before:
                _wake_driver(s[].conn)
        return n
    if s[].ended:
        return 0
    if s[].code != 0:
        return H2_FAILED
    return IO_PENDING


@no_inline
def _stream_step(addr: Int, what: Int, deadline: Int, resumed: Bool) -> Int:
    if addr == 0:
        return H2_FAILED  # no stream: nothing to wait on
    var s = _stream(addr)
    var ex = current_executor()
    var why = 0
    var due = deadline if deadline != H2_OWN else s[].due
    if resumed:
        if what == H2_SENT:
            s[].up_waiter = WaitToken(0, 0, 0)
        else:
            s[].down_waiter = WaitToken(0, 0, 0)
        why = io_wake_check(Int(ex))
    if what == H2_HEAD:
        if s[].status != 0:
            return 0
        if s[].code != 0:
            return H2_FAILED
    elif what == H2_NEXT:
        var r = _take(s)
        if r != IO_PENDING:
            return r
    else:
        if s[].up_closed:
            return H2_STOPPED
        if s[].code != 0:
            return H2_FAILED
        if len(s[].up) == 0 and (s[].up_ended or not s[].up_end):
            return 0
    if why == 0 and rec_at(ex[].current)[].cancel_requested:
        why = ERR_CANCELLED
    if why == 0 and due >= 0 and due <= ex[].now():
        why = ERR_TIMED_OUT
    if why != 0:
        return why
    var tok = ex[].begin_wait()
    if due >= 0:
        ex[].arm_timer(due, tok)
    if what == H2_SENT:
        s[].up_waiter = tok
    else:
        s[].down_waiter = tok
    return IO_PENDING


struct H2Wait:
    """Awaitable: wait on a stream for `what` (H2_HEAD, H2_NEXT, H2_SENT),
    until `deadline` (absolute, the executor's clock; -1 for none; H2_OWN
    for the stream's own, which `h2_set_due` sets and moves). What
    it gives is `what`'s; or H2_FAILED, ERR_TIMED_OUT, ERR_CANCELLED. One
    task waits for the response, and one for the request's body."""

    var addr: Int
    var what: Int
    var deadline: Int

    def __init__(out self, addr: Int, what: Int, deadline: Int = -1):
        self.addr = addr
        self.what = what
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Int:
        var code = _stream_step(self.addr, self.what, self.deadline, False)
        while code == IO_PENDING:
            suspend_into(io_slot(Int(current_executor())))
            code = _stream_step(self.addr, self.what, self.deadline, True)
        return code


@no_inline
def h2_status(addr: Int) -> Int:
    """The response's status, or 0 before its head."""
    return _stream(addr)[].status


@no_inline
def h2_length(addr: Int) -> Int:
    """The response's content-length, or -1."""
    return _stream(addr)[].length


def h2_head(addr: Int) -> Pointer[H2Fields, MutUntrackedOrigin]:
    """The response's fields (valid while the stream is held)."""
    return Pointer[H2Fields, MutUntrackedOrigin](to=_stream(addr)[].head)


def h2_trailers(addr: Int) -> Pointer[H2Fields, MutUntrackedOrigin]:
    """The fields after the body: there once `H2_NEXT` has given 0."""
    return Pointer[H2Fields, MutUntrackedOrigin](to=_stream(addr)[].trailers)


@no_inline
def h2_piece(addr: Int) -> Int:
    """Where the piece `H2_NEXT` gave is: valid until the next `H2_NEXT`."""
    return Int(_stream(addr)[].piece.unsafe_ptr())


@no_inline
def h2_piece_len(addr: Int) -> Int:
    return len(_stream(addr)[].piece)


@no_inline
def h2_buffered(addr: Int) -> Int:
    """Bytes of the response that have arrived and not been taken."""
    return len(_stream(addr)[].data)


@no_inline
def h2_ended(addr: Int) -> Bool:
    """The response has ended (what arrived may still wait to be taken)."""
    return _stream(addr)[].ended


@no_inline
def h2_request_ended(addr: Int) -> Bool:
    """The request's body was all given (`end`), with the call or since."""
    return _stream(addr)[].up_end


@no_inline
def h2_code(addr: Int) -> Int:
    """Why the stream failed (ERR_H2, ERR_H2_CONNECT, ERR_H2_RESET,
    ERR_H2_REFUSED, ERR_CLOSED, ERR_TIMED_OUT, ERR_CANCELLED), or 0."""
    return _stream(addr)[].code


@no_inline
def h2_message(addr: Int) -> String:
    return _stream(addr)[].message.copy()


@no_inline
def h2_reset_code(addr: Int) -> Int:
    """The peer's RST_STREAM code, or -1."""
    return _stream(addr)[].reset_code
