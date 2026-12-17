"""HTTP/3 (RFC 9114) on a worker's QUIC endpoint, for the same `App`s as
HTTP/1.1 and HTTP/2.

Each worker serving HTTP/3 runs a `QuicServer` (mojo_http/quic) whose
application is `h3_turn`: on each connection it opens our control stream
(SETTINGS: a QPACK table capacity of 0, the field section size the server
takes, the extended CONNECT), reads the client's control stream (SETTINGS
first, then GOAWAY and the like) and its QPACK streams (checked for
a dynamic table capacity of 0), and turns each request stream
into a request.

A request stream's HEADERS are decoded (qpack.mojo) into a request context
(`Conn`), as an HTTP/2 stream's are, and checked by the same rules
(`build_request_head`). Then, as over HTTP/2:
- a synchronous handler runs once the body is in (up to max_body), and its
  buffered response goes out as HEADERS and DATA, then FIN;
- an async handler's task starts at once; it reads the body as it arrives
  (`h3_body_step`) and sends as it goes (`h3_stream_send`, and
  `h3_file_send` and `h3_shared_send` for `Static`), each send waiting
  while more than _STREAM_HIGH bytes of the stream are unsent;
- `App.on_response` runs once the response is complete (its FIN queued) or
  abandoned.

A context's `h3` is its stream's `H3Stream`; that holds the QUIC
connection's and the HTTP/3 connection's addresses, so a handler's send
reaches its stream and wakes the endpoint (`QuicServer.wake`). A
connection that goes (closed, timed out, the server stopping) ends its
requests: their handles go stale, so a waiting handler sees ERR_CLOSED,
and its task is cancelled and collected later.

A graceful shutdown (`h3_drain`) stops new connections; each connection
sends GOAWAY with the first client stream it hasn't seen (RFC 9114 5.2),
refuses later ones (H3_REQUEST_REJECTED: never processed), finishes the
rest, and closes with H3_NO_ERROR once they're over and its GOAWAY is
acknowledged. The grace period's end stops the endpoint at once.

WebSockets (RFC 9220): SETTINGS_ENABLE_CONNECT_PROTOCOL is sent, and an
extended CONNECT with :protocol websocket reaches the application as the
GET it stands for; an accepting handler's stream then carries its frames in
DATA frames (see "WebSockets" below). Another :protocol is answered 501.

Not yet: server push (never: clients get no MAX_PUSH_ID use), CONNECT
tunnels, the QPACK dynamic table.
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.h2.server import _valid_field, build_request_head
from mojo_http.http.buffer import ByteBuf, copy_bytes
from mojo_http.http.compress import compress_buffered, compress_piece, stream_end
from mojo_http.http.parser import eq_ignore_case
from mojo_http.http.websocket import ws_end, ws_free, ws_unaccepted
from mojo_http.http.response import reason_phrase
from mojo_http.http.server import (
    app_head,
    fresh_response,
    stream_context_ready,
    stream_borrow_buffers,
    Conn,
    ConnPtr,
    CtxPtr,
    ERR_FILE,
    ERR_TOO_LARGE,
    EXT_OTHER,
    EXT_WEBSOCKET,
    Stream,
    _buf,
    _collect_begin,
    _conn,
    _count_request,
    _ctx,
    _declared_mismatch,
    _no_stream,
    start_producer,
    _req,
    _req_begin,
    _req_end,
    _res,
    _resolve_endpoint,
    _stream_result,
    conn_buffers,
)
from mojo_http.http.shared import shared_bytes
from mojo_http.platform.fs import pread
from mojo_http.platform.socket import AF_INET, Ipv6, SockAddrIn6
from mojo_http.quic.conn import STATE_CLOSING, QuicConn
from mojo_http.quic.packet import get_varint, put_varint, varint_size
from mojo_http.net.udp import UdpSocket
from mojo_http.platform.clock import deadline_after
from mojo_http.runtime.executor import current_executor
from mojo_http.quic.server import QuicServer
from mojo_http.runtime.executor import RawTask, exec_at, raw_cancel, raw_done, raw_release
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT, IO_PENDING
from mojo_http.runtime.io_wait import io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at

from .frames import (
    H3_CANCEL_PUSH,
    H3_CLOSED_CRITICAL_STREAM,
    H3_DATA,
    H3_EXCESSIVE_LOAD,
    H3_FRAME_ERROR,
    H3_FRAME_UNEXPECTED,
    H3_GOAWAY,
    H3_HEADERS,
    H3_ID_ERROR,
    H3_INTERNAL_ERROR,
    H3_MAX_PUSH_ID,
    H3_MESSAGE_ERROR,
    H3_MISSING_SETTINGS,
    H3_NO_ERROR,
    H3_PUSH_PROMISE,
    H3_REQUEST_CANCELLED,
    H3_REQUEST_INCOMPLETE,
    H3_REQUEST_REJECTED,
    H3_SETTINGS,
    H3_STREAM_CREATION_ERROR,
    STREAM_CONTROL,
    STREAM_PUSH,
    STREAM_QPACK_DECODER,
    STREAM_QPACK_ENCODER,
    H3Settings,
    frame_header,
    is_http2_frame,
    put_frame_header,
    put_goaway,
    put_settings,
    read_settings,
)
from .qpack import (
    QPACK_DECOMPRESSION_FAILED,
    QPACK_OK,
    QPACK_TOO_LARGE,
    QpackEncoder,
    QpackTables,
    qpack_begin,
    qpack_decode,
    qpack_field,
    qpack_instructions,
    qpack_static_field,
    qpack_status,
)

comptime _QPACK_CONTENT_LENGTH = 4
"""content-length's place in QPACK's static table (RFC 9204, Appendix A)."""

comptime _STREAM_HIGH = 256 * 1024
"""A handler's send waits while more of its stream than this is unsent."""
comptime _BODY_HIGH = 256 * 1024
"""An async handler's body bytes read from QUIC but not yet by it, at most:
past that the stream waits in QUIC's flow control."""
comptime _FILE_STEP = 64 * 1024
comptime _POOL_MAX = 256
comptime _RESET_BURST = 256
comptime _RESET_RATE = 128
"""A client's resets of requests we were still working on (RESET_STREAM, STOP_SENDING),
and the resets it makes us send (a malformed request): this
many at once, and this many a second, as over HTTP/2 (Rapid Reset); past that the
connection closes with H3_EXCESSIVE_LOAD."""

# What a client stream is to us.
comptime _KIND_UNKNOWN = 0
"""A unidirectional stream whose type hasn't arrived."""
comptime _KIND_CONTROL = 1
comptime _KIND_IGNORED = 2
"""Stream types we don't know: read and dropped."""
comptime _KIND_REQUEST = 3
comptime _KIND_ENCODER = 4
comptime _KIND_DECODER = 5

comptime RELEASED = -1
"""A QUIC stream's `app` once HTTP/3 is done with it: never adopted again
while QUIC finishes its side (QuicConn.retire_done_streams frees it)."""


@always_inline
def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


struct H3Stream(Movable):
    """One client stream's HTTP/3 state (a request's, or a control or
    QPACK stream's), pointed to by its QUIC stream's `app`."""

    var id: Int
    var kind: Int
    var quic: Int
    var h3: Int
    var frame_type: Int
    """The frame being read (-1: between frames)."""
    var frame_left: Int
    var block: ByteBuf
    """A field section or a known control frame's payload, collected."""
    var ctx: Int
    """The request's context, or 0 (none yet, or the request is over)."""
    var headers_done: Bool
    var trailers_done: Bool
    var fin: Bool
    """The client's side ended."""
    var task: Bool
    var producing: Bool
    var head_sent: Bool
    var finished: Bool
    """Our side ended (FIN or reset)."""
    var answered_early: Bool
    """Answered before the body was all in (413, 431): the rest is dropped."""
    var expect: Int
    var body: Int
    var qi: Int
    """Where its QUIC stream was last found in the connection's list
    (`_qstream_of`): a hint, checked before it is used, since the list
    closes up when streams retire (after a turn)."""
    var waiter: WaitToken
    var tx_waiter: WaitToken
    """A sender waiting for room: a response's `send`, or a WebSocket's.
    Whoever reads (`Request.read`, a WebSocket's receive) waits in
    `waiter`: the two may be different tasks."""

    def __init__(out self, id: Int, quic: Int, h3: Int):
        self.block = ByteBuf(0)
        self.id = 0
        self.kind = 0
        self.quic = 0
        self.h3 = 0
        self.frame_type = -1
        self.frame_left = 0
        self.ctx = 0
        self.headers_done = False
        self.trailers_done = False
        self.fin = False
        self.task = False
        self.producing = False
        self.head_sent = False
        self.finished = False
        self.answered_early = False
        self.expect = -1
        self.body = 0
        self.qi = -1
        self.waiter = WaitToken(0, 0, 0)
        self.tx_waiter = WaitToken(0, 0, 0)
        self.reuse(id, quic, h3)

    def reuse(mut self, id: Int, quic: Int, h3: Int):
        """New for stream `id` (a pooled one: H3Env's `spare`), `block`'s
        capacity kept."""
        self.id = id
        self.kind = _KIND_REQUEST if (id & 2) == 0 else _KIND_UNKNOWN
        self.quic = quic
        self.h3 = h3
        self.frame_type = -1
        self.frame_left = 0
        self.block.clear()
        self.ctx = 0
        self.headers_done = False
        self.trailers_done = False
        self.fin = False
        self.task = False
        self.producing = False
        self.head_sent = False
        self.finished = False
        self.answered_early = False
        self.expect = -1
        self.body = 0
        self.qi = -1
        self.waiter = WaitToken(0, 0, 0)
        self.tx_waiter = WaitToken(0, 0, 0)


comptime H3StreamPtr = Pointer[H3Stream, MutUntrackedOrigin]
comptime QuicPtr = Pointer[QuicConn, MutUntrackedOrigin]


struct H3Conn(Movable):
    var quic: Int
    var env: Int
    var control: Int
    """Our control stream's ID (-1 until opened)."""
    var peer_control: Bool
    var peer_encoder: Bool
    var peer_decoder: Bool
    var peer_settings: H3Settings
    var have_settings: Bool
    var max_push_id: Int
    var peer_goaway: Int
    """Push IDs from the client's MAX_PUSH_ID and GOAWAY, -1 until received."""
    var streams: List[Int]
    """Each client stream's H3Stream."""
    var fields: List[Int]
    var hbuf: ByteBuf
    var num: ByteBuf
    var goaway_id: Int
    """The GOAWAY sent (the first client stream refused), or -1."""
    var reset_tokens: Int
    var reset_at: Int
    """The reset rate limit's bucket (in thousandths), and when it was last filled."""
    var qpe: QpackEncoder
    """Our side of the client's QPACK dynamic table (Date's entries)."""
    var encoder: Int
    """Our QPACK encoder stream's ID, -1 until a Date entry needs it."""

    def __init__(out self, quic: Int, env: Int):
        self.quic = quic
        self.qpe = QpackEncoder()
        self.encoder = -1
        self.env = env
        self.goaway_id = -1
        self.reset_tokens = _RESET_BURST * 1000
        self.reset_at = 0
        self.control = -1
        self.peer_control = False
        self.peer_encoder = False
        self.peer_decoder = False
        self.peer_settings = H3Settings()
        self.have_settings = False
        self.max_push_id = -1
        self.peer_goaway = -1
        self.streams = List[Int]()
        self.fields = List[Int]()
        self.hbuf = ByteBuf(512)
        self.num = ByteBuf(32)


comptime H3Ptr = Pointer[H3Conn, MutUntrackedOrigin]


struct H3Env(Movable):
    """A worker's HTTP/3 endpoint: its server context and QUIC server,
    a pool of request contexts, and tasks of connections already gone."""

    var cx: Int
    var server: Int
    var pool: List[Int]
    var spare: List[Int]
    """H3Streams of streams that are over, for new ones (each request is a
    new stream): at most _SPARE_STREAMS."""
    var orphans: List[RawTask]
    var orphan_ctx: List[Int]
    """Each orphan's request context (same index): kept as it was until the task has
    returned, since the handler may still hold views into its buffers."""
    var date_second: Int
    var date_coded: ByteBuf
    """The date field as it goes into a field section, for the second
    `date_second` (the server context's `DateCache.second`; -1: none yet):
    coded once a second, not once a response."""
    var fields_plain: ByteBuf
    var fields_coded: ByteBuf
    """The handler's fields last coded, as `Response.header` wrote them, and
    their coding: a response whose fields are those bytes again (most are: one
    route's answers differ in their body) takes the coding as it is."""

    def __init__(out self, cx: Int):
        self.cx = cx
        self.server = 0
        self.pool = List[Int]()
        self.spare = List[Int]()
        self.orphans = List[RawTask]()
        self.orphan_ctx = List[Int]()
        self.date_second = -1
        self.date_coded = ByteBuf(64)
        self.fields_plain = ByteBuf(0)
        self.fields_coded = ByteBuf(0)

    def __deinit__(deinit self):
        for i in range(len(self.pool)):
            _ctx_free(self.pool[i])
        for i in range(len(self.spare)):
            _dealloc_stream(self.spare[i])


comptime EnvPtr = Pointer[H3Env, MutUntrackedOrigin]


# --------------------------------------------------------------------------
# Tables, contexts
# --------------------------------------------------------------------------


def h3_tables_free(addr: Int):
    if addr == 0:
        return
    var p = Pointer[QpackTables, MutUntrackedOrigin](unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[QpackTables].single()))


def _tables(cx: CtxPtr) -> Pointer[QpackTables, MutUntrackedOrigin]:
    if cx[].h3_tables == 0:
        var mem = alloc(Layout[QpackTables].single())
        mem.unsafe_ptr().unsafe_write(QpackTables())
        cx[].h3_tables = Int(mem^.unsafe_leak())
    return Pointer[QpackTables, MutUntrackedOrigin](unsafe_from_address=cx[].h3_tables)


def _ctx_get(env: EnvPtr, hs: Int, peer: List[UInt8]) -> Int:
    var addr: Int
    if len(env[].pool) > 0:
        addr = env[].pool.pop()
    else:
        var mem = alloc(Layout[Conn].single())
        mem.unsafe_ptr().unsafe_write(Conn(0, 0, env[].cx, 0))
        addr = Int(mem^.unsafe_leak())
        stream_borrow_buffers(_conn(addr))
    var sc = _conn(addr)
    sc[].h3 = hs
    sc[].tls = QuicPtr(unsafe_from_address=H3StreamPtr(unsafe_from_address=hs)[].quic)[].tls  # its TLS session
    stream_context_ready(sc)
    # The client's address, as accept gives a TCP peer's.
    var a = Pointer[SockAddrIn6, ImmUntrackedOrigin](unsafe_from_address=Int(peer.unsafe_ptr()))[]
    if a.family() == Int(AF_INET):
        sc[].peer = (Int(a.ipv4_host_order()) << 16) | a.port()
        sc[].peer6 = Ipv6(0, 0)
    else:
        sc[].peer = a.port()
        sc[].peer6 = a.address()
    return addr


def _ctx_free(addr: Int):
    _req_end(addr)
    var sc = _conn(addr)
    sc.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=sc).unsafe_with_layout(Layout[Conn].single()))


def _ctx_put(env: EnvPtr, addr: Int):
    """The request is over: it ends (`App.on_response`), the context goes
    back to the pool."""
    _req_end(addr)
    _ctx_recycle(env, addr)


def _ctx_recycle(env: EnvPtr, addr: Int):
    """A context whose request has ended, and that no task can still be looking at,
    goes back to the pool (or is freed)."""
    var sc = _conn(addr)
    sc[].h3 = 0
    ws_free(sc)  # kept by `_ctx_give_up` for a task that was still alive
    if len(env[].pool) < _POOL_MAX and sc[].inbuf.cap <= 64 * 1024 and sc[].resp_body.cap <= 64 * 1024:
        env[].pool.append(addr)
    else:
        _ctx_free(addr)


def _ctx_give_up(h: H3Ptr, env: EnvPtr, hs: H3StreamPtr):
    """The stream's request is given up (a reset either way, or its connection going).
    Its handles go stale now. If its handler's (or streamer's) task is still alive, the
    context itself stays untouched until that task has returned (`_collect_orphans`):
    the handler may hold views of the head or of a body chunk, which the contract keeps
    valid until it returns, and a context pooled or freed here was the next request's
    buffer (or nobody's) under those views."""
    var held = _orphan(h, env, hs)
    var sc = _conn(hs[].ctx)
    # A WebSocket's state (its last message's bytes) stays with the context too:
    # `_req_end` would free it under a view the handler took.
    var ws = sc[].ws
    sc[].ws = 0
    _req_end(hs[].ctx)
    sc[].ws = ws
    sc[].h3 = 0
    if not held:
        _ctx_recycle(env, hs[].ctx)
    hs[].ctx = 0


# --------------------------------------------------------------------------
# Writing to a stream
# --------------------------------------------------------------------------


def _qstream(q: QuicPtr, id: Int) -> Int:
    return q[].find_stream(id)


@always_inline
def _qstream_of(q: QuicPtr, hs: H3StreamPtr) -> Int:
    """The place of `hs`'s QUIC stream in the connection's list (-1 if it
    has none any more): where it was last found, if it is still there (an
    ID is never used twice), else found again."""
    var i = hs[].qi
    if i >= 0 and i < len(q[].streams) and q[].streams[i].id == hs[].id:
        return i
    i = q[].find_stream(hs[].id)
    hs[].qi = i
    return i


def _write(q: QuicPtr, i: Int, b: ByteBuf):
    q[].stream_write(i, b.read_ptr(), b.readable())


def _frame(h: H3Ptr, q: QuicPtr, i: Int, frame_type: Int, data: Int, n: Int, header_only: Bool = False):
    """A frame onto stream `i`: its header, then its `n` bytes from `data`
    (unless `header_only`: the caller puts them)."""
    h[].num.clear()
    put_frame_header(h[].num, frame_type, n)
    _write(q, i, h[].num)
    if n > 0 and not header_only:
        q[].stream_write(i, data, n)


def _connection_specific(p: Int, n: Int) -> Bool:
    return (
        eq_ignore_case(p, n, "connection")
        or eq_ignore_case(p, n, "keep-alive")
        or eq_ignore_case(p, n, "proxy-connection")
        or eq_ignore_case(p, n, "transfer-encoding")
        or eq_ignore_case(p, n, "upgrade")
    )


def _insert_date(h: H3Ptr, q: QuicPtr, value: Int, value_len: Int, second: Int):
    """This second's Date into the client's dynamic table, on our encoder
    stream (opened the first time). Without a unidirectional stream to
    open, the table is given up: Date goes as a literal."""
    var b = ByteBuf(64)
    if h[].encoder < 0:
        var i = q[].open_uni_stream()
        if i < 0:
            h[].qpe.max_entries = 0
            return
        h[].encoder = q[].streams[i].id
        b.append_byte(UInt8(STREAM_QPACK_ENCODER))
    if h[].qpe.date_insert(b, value, value_len, second, h[].peer_settings.qpack_max_table_capacity) or b.readable() > 0:
        var i = _qstream(q, h[].encoder)
        if i >= 0:
            q[].stream_write(i, b.read_ptr(), b.readable())
    _ = b^


def _send_head(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr, sc: ConnPtr, code: Int, length: Int, with_body: Bool = False):
    """The response's HEADERS frame: :status, date, content-length (if
    known) and the handler's fields; `with_body`: then the buffered body,
    as it is after the application's head hook, as its DATA frame."""
    if sc[].head_hook:
        app_head(sc)
    sc[].head_made = True
    var cx = _ctx(sc[].ctx)
    var t = _tables(cx)
    var hb = Pointer(to=h[].hbuf).unsafe_origin_cast[MutUntrackedOrigin]()
    hb[].clear()
    cx[].date.update(exec_at(cx[].executor)[].now())
    var env = EnvPtr(unsafe_from_address=h[].env)
    # Date from the client's dynamic table when it has this second's (one
    # byte), else as a literal.
    var dynamic = False
    if cx[].date.enabled and h[].qpe.max_entries > 0:
        if h[].qpe.date_second != cx[].date.second and h[].qpe.tried != cx[].date.second:
            _insert_date(h, q, cx[].date.line.read_ptr() + 6, cx[].date.line.readable() - 8, cx[].date.second)
        dynamic = h[].qpe.date_ready(cx[].date.second)
    if dynamic:
        h[].qpe.begin_with_date(hb[], hs[].id)
    else:
        qpack_begin(hb[])
    qpack_status(hb[], t[], code)
    if dynamic:
        QpackEncoder.date_line(hb[])
    elif cx[].date.enabled:
        if env[].date_second != cx[].date.second:
            # The cached line is "Date: <29 characters>\r\n". Its value goes as it
            # is, not Huffman-coded: the code would save seven bytes of it, and
            # the client would undo it for every response it reads (h2load spent
            # 3% of its time there, more than in any other one function).
            env[].date_coded.clear()
            qpack_field(
                env[].date_coded, t[], Int("date".ptr()), 4, cx[].date.line.read_ptr() + 6, cx[].date.line.readable() - 8, plain=True
            )
            env[].date_second = cx[].date.second
        hb[].append(env[].date_coded.read_ptr(), env[].date_coded.readable())
    if length >= 0:
        h[].num.clear()
        h[].num.append_int(length)
        qpack_static_field(hb[], t[], _QPACK_CONTENT_LENGTH, h[].num.read_ptr(), h[].num.readable())
    var fields = sc[].resp_headers.read_ptr()
    var fields_len = sc[].resp_headers.readable()
    if fields_len > 0 and fields_len <= _FIELDS_MEMO:
        if not _same_bytes(fields, fields_len, env[].fields_plain.read_ptr(), env[].fields_plain.readable()):
            env[].fields_plain.clear()
            env[].fields_plain.append(fields, fields_len)
            env[].fields_coded.clear()
            var coded = Pointer(to=env[].fields_coded).unsafe_origin_cast[MutUntrackedOrigin]()
            _encode_fields(coded, t, fields, fields_len)
        hb[].append(env[].fields_coded.read_ptr(), env[].fields_coded.readable())
    else:
        _encode_fields(hb, t, fields, fields_len)
    var i = _qstream_of(q, hs)
    if i >= 0:
        var body_len = sc[].resp_body.readable() if with_body else 0
        _head_frames(q, i, hb[].read_ptr(), hb[].readable(), sc[].resp_body.read_ptr(), body_len)
    hs[].head_sent = True
    sc[].head_out = True


def _head_frames(q: QuicPtr, i: Int, block: Int, block_len: Int, body: Int, body_len: Int):
    """A HEADERS frame holding the field section `block`, and a DATA frame
    holding `body` if it has bytes, put into stream `i`'s send buffer
    together: one copy of each, one piece of the buffer."""
    var room = q[].stream_room(i, 18 + block_len + body_len)  # two types and two lengths: 9 bytes each at most
    var at = room
    at += put_varint(at, H3_HEADERS)
    at += put_varint(at, block_len)
    copy_bytes(at, block, block_len)
    at += block_len
    if body_len > 0:
        at += put_varint(at, H3_DATA)
        at += put_varint(at, body_len)
        copy_bytes(at, body, body_len)
        at += body_len
    q[].stream_wrote(i, at - room)


comptime _FIELDS_MEMO = 512
"""The handler's fields are remembered with their coding up to this many bytes
(`H3Env.fields_plain`)."""


def _same_bytes(a: Int, a_len: Int, b: Int, b_len: Int) -> Bool:
    if a_len != b_len:
        return False
    for i in range(a_len):
        if _b(a + i) != _b(b + i):
            return False
    return True


def _encode_fields(hb: Pointer[ByteBuf, MutUntrackedOrigin], t: Pointer[QpackTables, MutUntrackedOrigin], start: Int, n: Int):
    """Fields as Response.header (or `trailer`) wrote them, "name: value\r\n",
    into the field section being built."""
    var p = start
    var e = p + n
    while p < e:
        var colon = p
        while colon < e and _b(colon) != 0x3A:
            colon += 1
        var v = colon + 1
        while v < e and (_b(v) == 32 or _b(v) == 9):
            v += 1
        var cr = v
        while cr < e and _b(cr) != 13:
            cr += 1
        var ve = cr
        while ve > v and (_b(ve - 1) == 32 or _b(ve - 1) == 9):
            ve -= 1
        if colon > p and colon < e and not _connection_specific(p, colon - p):
            qpack_field(hb[], t[], p, colon - p, v, ve - v)
        p = cr + 2


def _send_trailers(h: H3Ptr, q: QuicPtr, i: Int, sc: ConnPtr):
    """The response's trailers (`Response.trailer`): a HEADERS frame after
    the body."""
    var t = _tables(_ctx(sc[].ctx))
    var hb = Pointer(to=h[].hbuf).unsafe_origin_cast[MutUntrackedOrigin]()
    hb[].clear()
    qpack_begin(hb[])
    _encode_fields(hb, t, sc[].resp_trailers.read_ptr(), sc[].resp_trailers.readable())
    _frame(h, q, i, H3_HEADERS, hb[].read_ptr(), hb[].readable())


def _finish(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr):
    """Our side of the stream ends: FIN after what's queued. The request
    ends now (its bytes are with QUIC, which sends them reliably)."""
    if hs[].finished:
        return
    var i = _qstream_of(q, hs)
    if i >= 0:
        if hs[].ctx != 0:
            var sc = _conn(hs[].ctx)
            if sc[].resp_trailers.readable() > 0 and not sc[].is_head and hs[].head_sent:
                _send_trailers(h, q, i, sc)
        q[].stream_finish(i)
    hs[].finished = True
    if hs[].ctx != 0:
        _conn(hs[].ctx)[].resp_done = True
        _ctx_put(EnvPtr(unsafe_from_address=h[].env), hs[].ctx)
        hs[].ctx = 0


def _abandon(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr, code: Int):
    """Reset our side of the stream: the response is abandoned, and a
    handler still running is cancelled (and collected later)."""
    if hs[].finished:
        return
    var i = _qstream_of(q, hs)
    if i >= 0:
        q[].stream_reset(i, code)
    hs[].finished = True
    if hs[].ctx != 0:
        _ctx_give_up(h, EnvPtr(unsafe_from_address=h[].env), hs)


def _orphan(h: H3Ptr, env: EnvPtr, hs: H3StreamPtr) -> Bool:
    """Cancel the stream's task, if one is alive, and keep it (with its context) to be
    collected once it has returned: True if there was one."""
    if not hs[].producing:
        return False
    var sc = _conn(hs[].ctx)
    raw_cancel(sc[].stream_task)
    _unjoin(h, sc[].stream_task)
    env[].orphans.append(sc[].stream_task)
    env[].orphan_ctx.append(hs[].ctx)
    sc[].stream_task = RawTask(0, 0)
    hs[].producing = False
    return True


def _respond(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr):
    """A buffered response: HEADERS, the body in one DATA frame, FIN; or,
    for a streamed one, HEADERS, then its streamer's task sends."""
    var sc = _conn(hs[].ctx)
    ws_unaccepted(sc)
    compress_buffered(sc)
    var code = sc[].status
    var bodyless = code == 204 or code == 304
    var streaming = sc[].streaming and not bodyless and not sc[].is_head
    # With trailers, no content-length: the stream's end is the body's (as HTTP/2's).
    var trailing = sc[].resp_trailers.readable() > 0
    var length = -1 if sc[].streaming or bodyless or trailing else sc[].resp_body.readable()
    if sc[].is_head and not bodyless and not trailing and sc[].declared_len >= 0:
        length = sc[].declared_len
    if not bodyless and not sc[].is_head:
        sc[].resp_bytes = sc[].resp_body.readable()
    if streaming:
        _send_head(h, q, hs, sc, code, length)
        if not hs[].task:
            sc[].stream_task = start_producer(sc)
            hs[].producing = True
            _join(h, sc[].stream_task)
        return
    _send_head(h, q, hs, sc, code, length, with_body=not bodyless and not sc[].is_head)
    sc[].resp_body.clear()
    _finish(h, q, hs)


def _simple(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr, code: Int):
    """An error response from the server itself (413, 431, 500, 501)."""
    var sc = _conn(hs[].ctx)
    sc[].status = code
    sc[].streaming = False
    sc[].resp_headers.clear()
    sc[].resp_trailers.clear()
    sc[].resp_headers.append_str("Content-Type: text/plain\r\n")
    sc[].resp_body.clear()
    sc[].resp_body.append_int(code)
    sc[].resp_body.append_byte(32)
    sc[].resp_body.append_str(reason_phrase(code))
    sc[].resp_body.append_str("\n")
    _respond(h, q, hs)


def _spend_reset(h: H3Ptr) -> Bool:
    """The client gave up a request we were working on, or made us give it up
    (`_broken`): False once it has done so more often than the limit allows."""
    var now = exec_at(_ctx(EnvPtr(unsafe_from_address=h[].env)[].cx)[].executor)[].now()
    if h[].reset_at != 0:
        h[].reset_tokens = min(_RESET_BURST * 1000, h[].reset_tokens + (now - h[].reset_at) * _RESET_RATE // 1_000_000)
    h[].reset_at = now
    if h[].reset_tokens < 1000:
        return False
    h[].reset_tokens -= 1000
    return True


def _join(h: H3Ptr, task: RawTask):
    """The endpoint wakes when `task` returns."""
    var env = EnvPtr(unsafe_from_address=h[].env)
    if env[].server != 0:
        Pointer[QuicServer, MutUntrackedOrigin](unsafe_from_address=env[].server)[].joining.append(task)


def _unjoin(h: H3Ptr, task: RawTask):
    var env = EnvPtr(unsafe_from_address=h[].env)
    if env[].server == 0:
        return
    var j = Pointer(to=Pointer[QuicServer, MutUntrackedOrigin](unsafe_from_address=env[].server)[].joining)
    for k in range(len(j[])):
        if j[][k].rec == task.rec and j[][k].gen == task.gen:
            j[][k] = j[][len(j[]) - 1]
            _ = j[].pop()
            return


def _wake_endpoint(h: H3Ptr):
    var env = EnvPtr(unsafe_from_address=h[].env)
    if env[].server != 0:
        Pointer[QuicServer, MutUntrackedOrigin](unsafe_from_address=env[].server)[].wake()


def _wake_waiter(hs: H3StreamPtr, executor: Int):
    if hs[].waiter.rec != 0:
        _ = exec_at(executor)[].wake(hs[].waiter, WAKE_NOTIFY)
        hs[].waiter = WaitToken(0, 0, 0)


# --------------------------------------------------------------------------
# Requests
# --------------------------------------------------------------------------


def _dispatch(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr):
    """Run a synchronous handler (its body is in) and answer."""
    if hs[].ctx == 0 or _conn(hs[].ctx)[].ctl == 0:
        return  # no request to run (never begun, or over)
    var sc = _conn(hs[].ctx)
    var cx = _ctx(sc[].ctx)
    fresh_response(sc)
    sc[].streaming = False
    sc[].streamer = _no_stream
    sc[].keep_alive = True
    sc[].body_len = hs[].body
    sc[].endpoint._call(_req(hs[].ctx), _res(hs[].ctx))
    cx[].requests += 1
    if sc[].resp_overflow or (not sc[].streaming and _declared_mismatch(sc)):
        _simple(h, q, hs, 500)
        return
    _respond(h, q, hs)


def _start_task(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr):
    if hs[].ctx == 0 or _conn(hs[].ctx)[].ctl == 0:
        return
    var sc = _conn(hs[].ctx)
    sc[].body_streamed = True
    sc[].body_done = hs[].fin
    sc[].body_len = 0
    sc[].chunk_len = 0
    fresh_response(sc)
    sc[].keep_alive = True
    # The body is appended behind the head while the handler may hold
    # views of it: room enough keeps the buffer from moving. Not when the
    # stream has ended with its HEADERS (a GET; `fin` is set after the
    # read loop that calls this): the room (512 KiB once doubled) kept the
    # context out of the pool (`_ctx_put`), so every such request built a
    # new one (bench/alloc_census.py).
    var i = _qstream_of(q, hs)
    if not (hs[].fin or (i >= 0 and q[].stream_finished(i))):
        sc[].inbuf.reserve(_BODY_HIGH + 1024)
    hs[].task = True
    hs[].producing = True
    sc[].wait_since = -1
    sc[].body_start = exec_at(_ctx(sc[].ctx)[].executor)[].now()
    sc[].stream_task = sc[].endpoint._spawn(_req(hs[].ctx), _res(hs[].ctx))
    _join(h, sc[].stream_task)


def _on_headers(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr) -> Int:
    """The request's HEADERS are in: 0, or a connection error."""
    var env = EnvPtr(unsafe_from_address=h[].env)
    var cx = _ctx(env[].cx)
    hs[].ctx = _ctx_get(env, Int(hs), q[].peer)
    var sc = _conn(hs[].ctx)
    h[].fields.clear()
    var code = qpack_decode(_tables(cx)[], hs[].block.read_ptr(), hs[].block.readable(), sc[].inbuf, h[].fields, cx[].config.max_head)
    hs[].block.clear()
    hs[].headers_done = True
    if code == QPACK_DECOMPRESSION_FAILED:
        # A connection error; the request never starts, so its context
        # goes back now (it has no handle to run a handler with).
        _resolve_none(hs)
        _ctx_put(env, hs[].ctx)
        hs[].ctx = 0
        hs[].finished = True
        return QPACK_DECOMPRESSION_FAILED
    if code == QPACK_TOO_LARGE:
        _resolve_none(hs)
        hs[].answered_early = not hs[].fin
        _simple(h, q, hs, 431)
        return 0
    var expect = -1
    if not build_request_head(sc, h[].fields, expect, True):
        _resolve_none(hs)
        return _broken(h, q, hs)
    if sc[].ext_connect == EXT_OTHER:
        _resolve_none(hs)
        hs[].answered_early = not hs[].fin
        _simple(h, q, hs, 501)  # an extended CONNECT for a protocol we don't speak (RFC 9220 3)
        return 0
    hs[].expect = expect
    if hs[].fin and expect > 0:
        _resolve_none(hs)
        return _broken(h, q, hs)
    _resolve_endpoint(hs[].ctx)
    if sc[].endpoint.is_task():
        _start_task(h, q, hs)
    elif hs[].fin:
        _dispatch(h, q, hs)
    elif sc[].ext_connect == EXT_WEBSOCKET:
        # A WebSocket's request has no body before its answer: a
        # synchronous handler, which can't accept, answers at once.
        hs[].answered_early = True
        _dispatch(h, q, hs)
    elif expect > cx[].config.max_body:
        hs[].answered_early = True
        _simple(h, q, hs, 413)
    return 0


def _resolve_none(hs: H3StreamPtr):
    """A request answered by the server itself still gets its handle (so it
    ends, and is counted, as any other)."""
    _req_begin(hs[].ctx)


def _broken(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr) -> Int:
    """Malformed fields or a body that disagrees with content-length
    (RFC 9114 4.1.2). Reset the response and charge the same allowance
    as a client reset. Return a connection error only past that limit."""
    _abandon(h, q, hs, H3_MESSAGE_ERROR)
    if not _spend_reset(h):
        return H3_EXCESSIVE_LOAD
    return 0


@no_inline
def _on_trailers(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr) -> Int:
    """Check the final field section without changing any request or
    body bytes a handler might still be reading (RFC 9114 4.1 and 4.2)."""
    var cx = _ctx(EnvPtr(unsafe_from_address=h[].env)[].cx)
    var decoded = ByteBuf(0)
    h[].fields.clear()
    var code = qpack_decode(_tables(cx)[], hs[].block.read_ptr(), hs[].block.readable(), decoded, h[].fields, cx[].config.max_head)
    hs[].block.clear()
    hs[].trailers_done = True
    if code == QPACK_DECOMPRESSION_FAILED:
        return code
    if code == QPACK_TOO_LARGE:
        return _broken(h, q, hs)  # the request's loss, as a head that large is (a 431 there)
    var base = decoded.ptr()
    for k in range(0, len(h[].fields), 4):
        var no = h[].fields[k]
        var nl = h[].fields[k + 1]
        var vo = h[].fields[k + 2]
        var vl = h[].fields[k + 3]
        # A regular field name cannot contain a colon, so this also
        # rejects pseudo-headers in trailers.
        if (
            not _valid_field(base, no, nl, vo, vl)
            or _connection_specific(base + no, nl)
            or (eq_ignore_case(base + no, nl, "te") and not eq_ignore_case(base + vo, vl, "trailers"))
        ):
            return _broken(h, q, hs)
    _ = decoded^
    return 0


def _on_body(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr, data: Int, n: Int) -> Int:
    """DATA bytes for the request: 0, or a connection error."""
    if hs[].answered_early or hs[].finished or hs[].ctx == 0:
        return 0  # dropped
    var sc = _conn(hs[].ctx)
    var total = hs[].body + n
    if hs[].expect >= 0 and total > hs[].expect:
        return _broken(h, q, hs)
    var cx = _ctx(sc[].ctx)
    if not hs[].task and total > cx[].config.max_body:
        hs[].answered_early = True
        _simple(h, q, hs, 413)
        return 0
    sc[].inbuf.append(data, n)
    hs[].body = total
    if hs[].task:
        _wake_waiter(hs, cx[].executor)
    return 0


def _on_fin(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr) -> Int:
    """The client's side ended: 0, or a connection error."""
    if hs[].ctx == 0 or hs[].finished:
        return 0
    var sc = _conn(hs[].ctx)
    if hs[].expect >= 0 and hs[].body != hs[].expect and not hs[].answered_early:
        return _broken(h, q, hs)
    if hs[].task:
        sc[].body_done = True
        _wake_waiter(hs, _ctx(sc[].ctx)[].executor)
        return 0
    if not hs[].head_sent and not hs[].answered_early:
        _dispatch(h, q, hs)
    return 0


def _read_request(h: H3Ptr, q: QuicPtr, i: Int, hs: H3StreamPtr) -> Int:
    """Read a request stream's frames as far as they go: 0, or a connection
    error."""
    while True:
        var avail = q[].stream_readable(i)
        if hs[].finished and q[].streams[i].reset_code >= 0:
            # No more frames or handlers for a reset response. Return
            # credit even when the request ends in a partial frame.
            if avail > 0:
                q[].stream_consume(i, avail)
            hs[].fin = q[].stream_finished(i)
            return 0
        if avail == 0:
            break
        var p = q[].stream_read_ptr(i)
        if hs[].frame_type < 0:
            var t = 0
            var n = 0
            var k = frame_header(p, avail, t, n)
            if k == 0:
                ref s = q[].streams[i]
                if not s.reset and s.recv.read_offset + avail == s.recv.final_size:
                    return H3_FRAME_ERROR  # FIN partway through the frame header
                break  # the header isn't all here yet
            q[].stream_consume(i, k)
            if is_http2_frame(t) or t == H3_SETTINGS or t == H3_GOAWAY or t == H3_PUSH_PROMISE or t == H3_CANCEL_PUSH or t == H3_MAX_PUSH_ID:
                return H3_FRAME_UNEXPECTED
            if t == H3_DATA and (not hs[].headers_done or hs[].trailers_done):
                return H3_FRAME_UNEXPECTED
            if t == H3_HEADERS:
                if hs[].trailers_done or (hs[].headers_done and hs[].ctx != 0 and _conn(hs[].ctx)[].ws != 0):
                    return H3_FRAME_UNEXPECTED  # (an accepted CONNECT's stream carries DATA alone: RFC 9114 4.4)
                var cx = _ctx(EnvPtr(unsafe_from_address=h[].env)[].cx)
                if n > cx[].config.max_head:
                    return H3_EXCESSIVE_LOAD  # too large to read and answer 431
                hs[].block.clear()
                hs[].block.reserve(n)
            hs[].frame_type = t
            hs[].frame_left = n
            if n > 0:
                continue
        var take = min(avail, hs[].frame_left)
        if take > 0 and hs[].frame_type == H3_DATA and hs[].task and hs[].ctx != 0:
            # (A DATA frame of no bytes needs no room: left waiting for
            # some, it read as a frame the stream's end cut off.)
            var sc = _conn(hs[].ctx)
            var room = _BODY_HIGH - (sc[].inbuf.end - sc[].head.head_len)
            if room <= 0:
                break  # the handler reads first
            if sc[].ws != 0 and q[].stream_unsent(i) >= _STREAM_HIGH:
                break  # a WebSocket's output waits: its pongs can't pile up
            take = min(take, room)  # within the room reserved: the head's views stay put
        if hs[].frame_type == H3_HEADERS:
            hs[].block.append(p, take)
        elif hs[].frame_type == H3_DATA:
            var code = _on_body(h, q, hs, p, take)
            if code != 0:
                return code
        q[].stream_consume(i, take)
        hs[].frame_left -= take
        if hs[].frame_left == 0:
            var t = hs[].frame_type
            hs[].frame_type = -1
            if t == H3_HEADERS:
                var code = _on_trailers(h, q, hs) if hs[].headers_done else _on_headers(h, q, hs)
                if code != 0:
                    return code
    if q[].streams[i].reset and not hs[].fin:
        hs[].fin = True  # the client gave up on it (RESET_STREAM)
        var working = hs[].headers_done and not hs[].finished
        _abandon(h, q, hs, H3_REQUEST_CANCELLED)
        if working and not _spend_reset(h):
            return H3_EXCESSIVE_LOAD
        return 0
    if q[].stream_finished(i) and not hs[].fin:
        hs[].fin = True
        if hs[].frame_type >= 0:
            return H3_FRAME_ERROR  # a frame cut off by the stream's end (7.1)
        if not hs[].headers_done:
            _abandon(h, q, hs, H3_REQUEST_INCOMPLETE)
            return 0
        return _on_fin(h, q, hs)
    return 0


def _has_push_id(t: Int) -> Bool:
    return t == H3_CANCEL_PUSH or t == H3_MAX_PUSH_ID or t == H3_GOAWAY


def _push_id(h: H3Ptr, t: Int, block: ByteBuf) -> Int:
    """The client sends a single push ID in each of these frames (RFC
    9114 7.2.3, 7.2.6 and 7.2.7). This server never promises a push."""
    var id = 0
    var n = block.readable()
    if n == 0 or get_varint(block.read_ptr(), n, id) != n:
        return H3_FRAME_ERROR
    if t == H3_CANCEL_PUSH:
        return H3_ID_ERROR  # no promised push to cancel
    if t == H3_MAX_PUSH_ID:
        if id < h[].max_push_id:
            return H3_ID_ERROR
        h[].max_push_id = id
    else:
        if h[].peer_goaway >= 0 and id > h[].peer_goaway:
            return H3_ID_ERROR
        h[].peer_goaway = id
    return 0


def _read_control(h: H3Ptr, q: QuicPtr, i: Int, hs: H3StreamPtr) -> Int:
    while True:
        var avail = q[].stream_readable(i)
        if avail == 0:
            break
        var p = q[].stream_read_ptr(i)
        if hs[].frame_type < 0:
            var t = 0
            var n = 0
            var k = frame_header(p, avail, t, n)
            if k == 0:
                break
            q[].stream_consume(i, k)
            if not h[].have_settings and t != H3_SETTINGS:
                return H3_MISSING_SETTINGS
            if h[].have_settings and t == H3_SETTINGS:
                return H3_FRAME_UNEXPECTED
            if t == H3_DATA or t == H3_HEADERS or t == H3_PUSH_PROMISE or is_http2_frame(t):
                return H3_FRAME_UNEXPECTED
            if (t == H3_SETTINGS or _has_push_id(t)) and n > 16384:
                # A frame this server would hold, declared longer than it
                # will: refused before a byte of it is kept (a GOAWAY of a
                # gigabyte is no frame with a wrong length, it is a load).
                return H3_EXCESSIVE_LOAD
            if _has_push_id(t) and n != 1 and n != 2 and n != 4 and n != 8:
                return H3_FRAME_ERROR
            hs[].frame_type = t
            hs[].frame_left = n
            hs[].block.clear()
            if n > 0:
                continue
        var take = min(avail, hs[].frame_left)
        # Unknown frames can declare any length. Skip the bytes in
        # place as they arrive, returning flow control credit (9).
        var kind = hs[].frame_type
        var has_id = _has_push_id(kind)
        if kind == H3_SETTINGS or has_id:
            hs[].block.append(p, take)
        q[].stream_consume(i, take)
        hs[].frame_left -= take
        if hs[].frame_left == 0:
            if kind == H3_SETTINGS:
                var code = read_settings(hs[].block.read_ptr(), hs[].block.readable(), h[].peer_settings)
                if code != 0:
                    return code
                h[].have_settings = True
                h[].qpe.start(h[].peer_settings.qpack_max_table_capacity)
            elif has_id:
                var code = _push_id(h, kind, hs[].block)
                if code != 0:
                    return code
            hs[].frame_type = -1
            hs[].block.clear()
    if q[].streams[i].recv.final_size >= 0:
        return H3_CLOSED_CRITICAL_STREAM
    return 0


def _read_uni(h: H3Ptr, q: QuicPtr, i: Int, hs: H3StreamPtr) -> Int:
    if hs[].kind == _KIND_UNKNOWN:
        var avail = q[].stream_readable(i)
        var t = 0
        var k = get_varint(q[].stream_read_ptr(i), avail, t)
        if k == 0:
            # A stream can end before its type arrives (RFC 9114 6.2).
            # With a gap in the data the type might still arrive later.
            ref s = q[].streams[i]
            if not s.reset and s.recv.read_offset + avail != s.recv.final_size:
                return 0
            hs[].kind = _KIND_IGNORED
        elif t == STREAM_CONTROL:
            if h[].peer_control:
                return H3_STREAM_CREATION_ERROR  # a second one
            h[].peer_control = True
            hs[].kind = _KIND_CONTROL
        elif t == STREAM_QPACK_ENCODER:
            if h[].peer_encoder:
                return H3_STREAM_CREATION_ERROR
            h[].peer_encoder = True
            hs[].kind = _KIND_ENCODER
        elif t == STREAM_QPACK_DECODER:
            if h[].peer_decoder:
                return H3_STREAM_CREATION_ERROR
            h[].peer_decoder = True
            hs[].kind = _KIND_DECODER
        elif t == STREAM_PUSH:
            return H3_STREAM_CREATION_ERROR  # only servers push
        else:
            hs[].kind = _KIND_IGNORED
        if k > 0:
            q[].stream_consume(i, k)
    if hs[].kind == _KIND_CONTROL:
        return _read_control(h, q, i, hs)
    var n = q[].stream_readable(i)
    if hs[].kind == _KIND_ENCODER or hs[].kind == _KIND_DECODER:
        if q[].streams[i].recv.final_size >= 0:
            return H3_CLOSED_CRITICAL_STREAM
        if hs[].kind == _KIND_ENCODER:
            n = qpack_instructions(q[].stream_read_ptr(i), n, True)
        else:
            n = h[].qpe.on_decoder(q[].stream_read_ptr(i), n)
        if n < 0:
            return -n
    if n > 0:
        q[].stream_consume(i, n)
    if q[].stream_finished(i):
        # An ignored stream can be retired as soon as its last byte
        # is discarded. Return its HTTP/3 state to the worker below.
        hs[].fin = True
        hs[].finished = True
    return 0


# --------------------------------------------------------------------------
# A connection's turn
# --------------------------------------------------------------------------


def _open(env: EnvPtr, q: QuicPtr) -> Bool:
    """The connection's HTTP/3 state, and our control stream with its
    SETTINGS. False if the client allows us no unidirectional stream."""
    var mem = alloc(Layout[H3Conn].single())
    mem.unsafe_ptr().unsafe_write(H3Conn(Int(q), Int(env)))
    var addr = Int(mem^.unsafe_leak())
    q[].app_state = addr
    var h = H3Ptr(unsafe_from_address=addr)
    var i = q[].open_uni_stream()
    if i < 0:
        return False
    h[].control = q[].streams[i].id
    var cx = _ctx(env[].cx)
    var b = ByteBuf(32)
    b.append_byte(UInt8(STREAM_CONTROL))
    put_settings(b, cx[].config.max_head)
    q[].stream_write(i, b.read_ptr(), b.readable())
    _ = b^
    return True


def _reap(h: H3Ptr, q: QuicPtr, hs: H3StreamPtr):
    """A handler's (or streamer's) task returned: finish its response."""
    var sc = _conn(hs[].ctx)
    var ok = _stream_result(sc[].stream_task) or sc[].settled
    _unjoin(h, sc[].stream_task)
    raw_release[Int](sc[].stream_task)
    sc[].stream_task = RawTask(0, 0)
    hs[].producing = False
    if hs[].task:
        _count_request(sc)
    if hs[].task and not hs[].head_sent:
        if sc[].aborted:
            _abandon(h, q, hs, H3_INTERNAL_ERROR)
        elif not ok or sc[].resp_overflow or _declared_mismatch(sc):
            _simple(h, q, hs, 500)
        else:
            sc[].streaming = sc[].stream_quiet
            _respond(h, q, hs)
        return
    if sc[].ws != 0:
        # A WebSocket's handler returned: our close (if none went out),
        # then FIN. The client's close and FIN are read and dropped as they
        # come (the stream is over once its side ends).
        ws_end(hs[].ctx, ok)
        _finish(h, q, hs)
        return
    if not ok or sc[].aborted or (hs[].task and sc[].declared_len >= 0 and sc[].resp_bytes != sc[].declared_len):
        _abandon(h, q, hs, H3_INTERNAL_ERROR)
        return
    if sc[].zstream:
        var size = 0
        var end = stream_end(sc, size)
        var i = _qstream_of(q, hs)
        if i >= 0:
            _frame(h, q, i, H3_DATA, end, size)
        sc[].resp_bytes += size
        sc[].zstream = False
    _finish(h, q, hs)


comptime _SPARE_STREAMS = 1024
"""H3Streams a worker keeps for reuse, across its connections."""


def _new_stream(env: EnvPtr, id: Int, quic: Int, h3: Int) -> Int:
    """Stream `id`'s H3Stream: a spare one if there is."""
    if len(env[].spare) > 0:
        var addr = env[].spare.pop()
        H3StreamPtr(unsafe_from_address=addr)[].reuse(id, quic, h3)
        return addr
    var mem = alloc(Layout[H3Stream].single())
    mem.unsafe_ptr().unsafe_write(H3Stream(id, quic, h3))
    return Int(mem^.unsafe_leak())


def _free_stream(env: EnvPtr, addr: Int):
    """A stream that's over: kept for the next (`_new_stream`) unless there
    are enough, or its HEADERS buffer grew large."""
    if len(env[].spare) < _SPARE_STREAMS and H3StreamPtr(unsafe_from_address=addr)[].block.cap <= 16 * 1024:
        env[].spare.append(addr)
        return
    _dealloc_stream(addr)


def _dealloc_stream(addr: Int):
    var p = H3StreamPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[H3Stream].single()))


def h3_turn(env_addr: Int, conn: Int):
    """`QuicServer`'s application: one connection's turn (module docs)."""
    var env = EnvPtr(unsafe_from_address=env_addr)
    var q = QuicPtr(unsafe_from_address=conn)
    _collect_orphans(env)
    if not q[].handshake_done or q[].state >= STATE_CLOSING:
        # Not yet, or no more: once closing (an error of ours, or of the
        # peer's), nothing of what's left on its streams is read or run;
        # the connection's end lets go of it (`h3_free`).
        return
    if q[].app_state == 0 and not _open(env, q):
        q[].close(H3_STREAM_CREATION_ERROR, 0, True)
        return
    var h = H3Ptr(unsafe_from_address=q[].app_state)
    var executor = _ctx(env[].cx)[].executor
    var draining = Pointer[QuicServer, MutUntrackedOrigin](unsafe_from_address=env[].server)[].draining
    if draining and h[].goaway_id < 0:
        _goaway(h, q)
    # The client's streams, as far as they go.
    for i in range(len(q[].streams)):
        var id = q[].streams[i].id
        if id == h[].control and q[].streams[i].stopped:
            q[].close(H3_CLOSED_CRITICAL_STREAM, 0, True)
            return
        if (id & 1) != 0 or q[].streams[i].app == RELEASED:
            continue  # ours, or done with
        if q[].streams[i].app == 0 and (id & 2) == 0 and h[].goaway_id >= 0 and id >= h[].goaway_id:
            # After our GOAWAY: refused (H3_REQUEST_REJECTED says it was
            # never processed, so the client may retry it elsewhere); what
            # it sends is read and dropped, so the stream ends.
            q[].stream_reset(i, H3_REQUEST_REJECTED)
            var n = q[].stream_readable(i)
            if n > 0:
                q[].stream_consume(i, n)
            continue
        if q[].streams[i].app == 0:
            if q[].stream_readable(i) == 0 and not q[].stream_finished(i):
                continue
            q[].streams[i].app = _new_stream(env, id, conn, Int(h))
            h[].streams.append(q[].streams[i].app)
        var hs = H3StreamPtr(unsafe_from_address=q[].streams[i].app)
        hs[].qi = i
        var code: Int
        if hs[].kind == _KIND_REQUEST:
            code = _read_request(h, q, i, hs)
        else:
            code = _read_uni(h, q, i, hs)
        if code != 0:
            q[].close(code, 0, True)
            return
    # Tasks that returned; senders waiting for room; streams that are over.
    var k = 0
    while k < len(h[].streams):
        var hs = H3StreamPtr(unsafe_from_address=h[].streams[k])
        if hs[].producing and hs[].ctx != 0 and raw_done(_conn(hs[].ctx)[].stream_task):
            _reap(h, q, hs)
        # The stream's place among QUIC's, found once: nothing below retires
        # a stream (that is after the turn, `retire_done_streams`).
        var qi = _qstream_of(q, hs) if hs[].ctx != 0 or (hs[].fin and hs[].finished and not hs[].producing) else -1
        if hs[].kind == _KIND_REQUEST and hs[].producing and hs[].ctx != 0 and not hs[].finished:
            var si = qi
            if si >= 0 and q[].streams[si].stopped:
                # The client wants none of the response (STOP_SENDING: how a
                # request already sent whole is cancelled, RFC 9114 4.1.1).
                # Given up as one whose own side was reset is: the handler
                # is stopped, not left to find out at its next send.
                _abandon(h, q, hs, H3_REQUEST_CANCELLED)
                if not _spend_reset(h):
                    q[].close(H3_EXCESSIVE_LOAD, 0, True)
                    return
        if hs[].ctx != 0:
            var i = qi
            # A sender waiting for room: a response's, or a WebSocket's.
            if hs[].tx_waiter.rec != 0 and (i < 0 or q[].stream_unsent(i) < _STREAM_HIGH // 2):
                _ = exec_at(executor)[].wake(hs[].tx_waiter, WAKE_NOTIFY)
                hs[].tx_waiter = WaitToken(0, 0, 0)
            if hs[].waiter.rec != 0:
                if _conn(hs[].ctx)[].ws != 0:
                    # A WebSocket's reader is woken as DATA comes; here, when
                    # the stream has gone or the server drains (to close
                    # with 1001).
                    if i < 0 or draining:
                        _wake_waiter(hs, executor)
                elif i < 0 or _conn(hs[].ctx)[].inbuf.end > _conn(hs[].ctx)[].head.head_len:
                    _wake_waiter(hs, executor)  # a handler waiting in Request.read
        if hs[].fin and hs[].finished and hs[].ctx == 0 and not hs[].producing:
            var i = qi if qi >= 0 else _qstream_of(q, hs)
            if i >= 0:
                q[].streams[i].app = RELEASED
            _free_stream(env, h[].streams[k])
            h[].streams[k] = h[].streams[len(h[].streams) - 1]
            _ = h[].streams.pop()
            continue
        k += 1
    if h[].goaway_id >= 0 and not _has_requests(h) and not q[].has_client_requests():
        var c = _qstream(q, h[].control)
        if c < 0 or q[].stream_unacked(c) == 0:
            q[].close(H3_NO_ERROR, 0, True)  # drained: every request over, GOAWAY seen


def _has_requests(h: H3Ptr) -> Bool:
    for k in range(len(h[].streams)):
        if H3StreamPtr(unsafe_from_address=h[].streams[k])[].kind == _KIND_REQUEST:
            return True
    return False


def _goaway(h: H3Ptr, q: QuicPtr):
    """GOAWAY on our control stream: client streams from the first not yet
    opened on are refused (those opened go on)."""
    h[].goaway_id = q[].opened_bidi << 2
    var c = _qstream(q, h[].control)
    if c < 0:
        return
    var b = ByteBuf(16)
    put_goaway(b, h[].goaway_id)
    q[].stream_write(c, b.read_ptr(), b.readable())
    _ = b^


def h3_active(env_addr: Int) -> Bool:
    """Whether this worker has an HTTP/3 connection: they are QUIC's, and not among the
    connections the worker itself counts."""
    var env = EnvPtr(unsafe_from_address=env_addr)
    if env[].server == 0:
        return False
    return len(Pointer[QuicServer, MutUntrackedOrigin](unsafe_from_address=env[].server)[].conns) > 0


def h3_shed(env_addr: Int, need: Int, floor: Int, mut worth: Int, mut left: Int) -> Int:
    """Close this worker's HTTP/3 connections that hold the most, heaviest first,
    until those closed held `need` bytes between them or none is left at `floor` or
    above: the memory budget's shed (`_memory_watch` in http/lifecycle.mojo), for the
    connections that are QUIC's and not in the worker's list. A connection's weight is
    what its streams hold in QUIC (responses not yet acknowledged, input not yet read)
    and what its requests hold here (a field block being collected, a body being
    received, a response not yet handed over). Each is closed with H3_EXCESSIVE_LOAD
    and freed at once. How many went; `worth` gains the number at or above the floor,
    and `left` what those not closed hold between them (with a `need` of 0, what all
    of them hold, and no list is made: the watcher's own sum)."""
    var env = EnvPtr(unsafe_from_address=env_addr)
    if env[].server == 0:
        return 0
    # What requests of connections already gone still hold is let go of once their
    # handlers have returned: here too, since after a shed there may be no HTTP/3
    # connection left to take a turn and do it.
    _collect_orphans(env)
    var server = Pointer[QuicServer, MutUntrackedOrigin](unsafe_from_address=env[].server)
    var heavy = List[Int]()
    var total = 0
    for i in range(len(server[].conns)):
        var q = QuicPtr(unsafe_from_address=server[].conns[i])
        var held = q[].held()
        if q[].app_state != 0:
            var h = H3Ptr(unsafe_from_address=q[].app_state)
            for k in range(len(h[].streams)):
                var hs = H3StreamPtr(unsafe_from_address=h[].streams[k])
                held += hs[].block.readable()
                if hs[].ctx != 0:
                    held += conn_buffers(_conn(hs[].ctx))
        if held >= floor:
            worth += 1
            total += held
            if need > 0:
                heavy.append((held << 24) | i)
    var going = List[Int]()
    var freed = 0
    if need > 0:
        sort(heavy)
        var k = len(heavy) - 1
        while k >= 0 and freed < need:
            going.append(heavy[k] & 0xFFFFFF)
            freed += heavy[k] >> 24
            k -= 1
    left += total - freed
    # From the highest index down: closing one moves those after it.
    sort(going)
    var j = len(going) - 1
    while j >= 0:
        server[].shed(going[j], H3_EXCESSIVE_LOAD)
        j -= 1
    return len(going)


def h3_drain(env: Int):
    """A graceful shutdown of this worker's HTTP/3 (see the module docs);
    the endpoint's loop returns once every connection has closed."""
    Pointer[QuicServer, MutUntrackedOrigin](unsafe_from_address=EnvPtr(unsafe_from_address=env)[].server)[].drain()


def _collect_orphans(env: EnvPtr):
    var k = 0
    while k < len(env[].orphans):
        if raw_done(env[].orphans[k]):
            raw_release[Int](env[].orphans[k])
            _ctx_recycle(env, env[].orphan_ctx[k])  # nobody looks at it any more
            env[].orphans[k] = env[].orphans[len(env[].orphans) - 1]
            _ = env[].orphans.pop()
            env[].orphan_ctx[k] = env[].orphan_ctx[len(env[].orphan_ctx) - 1]
            _ = env[].orphan_ctx.pop()
            continue
        k += 1


def h3_free(env_addr: Int, conn: Int):
    """`QuicServer`'s `app_free`: the connection is going. Its requests
    end; a handler still running is cancelled and collected later."""
    var env = EnvPtr(unsafe_from_address=env_addr)
    var q = QuicPtr(unsafe_from_address=conn)
    var h = H3Ptr(unsafe_from_address=q[].app_state)
    for k in range(len(h[].streams)):
        var hs = H3StreamPtr(unsafe_from_address=h[].streams[k])
        if hs[].ctx != 0:
            _ctx_give_up(h, env, hs)
        var i = _qstream_of(q, hs)
        if i >= 0:
            q[].streams[i].app = RELEASED
        _free_stream(env, h[].streams[k])
    h[].streams.clear()
    h.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=h).unsafe_with_layout(Layout[H3Conn].single()))
    q[].app_state = 0


# --------------------------------------------------------------------------
# A handler's sends and reads (through `Response.send*`, `Request.read*`)
# --------------------------------------------------------------------------


def _live_stream(sc: ConnPtr, mut q: Int, mut i: Int) -> Bool:
    """The context's stream, if it still takes our bytes."""
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    if hs[].finished:
        return False
    var qp = QuicPtr(unsafe_from_address=hs[].quic)
    if qp[].state >= STATE_CLOSING:
        return False
    i = qp[].find_stream(hs[].id)
    q = hs[].quic
    return i >= 0


def _send_prelude(ca: Int, n: Int, resumed: Bool, compress: Bool, mut q: Int, mut i: Int) -> Int:
    """What every send does first: the wake check, the stream still there,
    the head out (with a declared length checked), room to send. 0 to go
    on, 1 for a quiet response (HEAD, 204, 304: the bytes are dropped),
    IO_PENDING, or an error."""
    var sc = _conn(ca)
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    var cx = _ctx(sc[].ctx)
    var ex = exec_at(cx[].executor)
    if resumed:
        hs[].waiter = WaitToken(0, 0, 0)
        var w = io_wake_check(cx[].executor)
        if w != 0:
            return w
    if not _live_stream(sc, q, i):
        return ERR_CLOSED
    var qp = QuicPtr(unsafe_from_address=q)
    var h = H3Ptr(unsafe_from_address=hs[].h3)
    if not hs[].head_sent:
        ws_unaccepted(sc)
        var code = sc[].status
        var quiet = sc[].is_head or code == 204 or code == 304
        if not quiet and sc[].declared_len >= 0 and sc[].resp_body.readable() + max(n, 0) > sc[].declared_len:
            return ERR_TOO_LARGE
        if quiet:
            sc[].stream_quiet = True
        sc[].streaming = True
        # A first send of bytes may start gzip coding (`Compress`); a file's
        # doesn't (compress.mojo).
        if compress:
            compress_buffered(sc)
        else:
            sc[].compress_level = 0
        _send_head(h, qp, hs, sc, code, sc[].declared_len)
        if sc[].resp_body.readable() > 0 and not quiet:
            _frame(h, qp, i, H3_DATA, sc[].resp_body.read_ptr(), sc[].resp_body.readable())
            sc[].resp_bytes = sc[].resp_body.readable()
            sc[].resp_body.clear()
        _wake_endpoint(h)
    if sc[].stream_quiet:
        return 1
    if sc[].declared_len >= 0 and sc[].resp_bytes + n > sc[].declared_len:
        return ERR_TOO_LARGE
    if qp[].stream_unsent(i) >= _STREAM_HIGH:
        if rec_at(ex[].current)[].cancel_requested:
            return ERR_CANCELLED
        # (The sender's own waiter: another task may be waiting in
        # `Request.read` on this stream meanwhile, as the reverse proxy's is.)
        hs[].tx_waiter = ex[].begin_wait()
        return IO_PENDING
    return 0


def h3_stream_send(ca: Int, data: Int, n: Int, resumed: Bool) -> Int:
    """`Response.send` (and `Stream.send`) on an HTTP/3 stream: 0 when the
    bytes are queued, IO_PENDING, or an error."""
    var q = 0
    var i = 0
    var r = _send_prelude(ca, n, resumed, True, q, i)
    if r == 1:
        return 0
    if r != 0:
        return r
    if n <= 0:
        return 0
    var sc = _conn(ca)
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    var h = H3Ptr(unsafe_from_address=hs[].h3)
    var qp = QuicPtr(unsafe_from_address=q)
    if sc[].zstream:
        var size = 0
        var coded = compress_piece(sc, data, n, size)
        _frame(h, qp, i, H3_DATA, coded, size)
        sc[].resp_bytes += size
    else:
        _frame(h, qp, i, H3_DATA, data, n)
        sc[].resp_bytes += n
    _wake_endpoint(h)
    return 0


def h3_shared_send(ca: Int, block: Int, offset: Int, n: Int, resumed: Bool) -> Int:
    """`Response.send_shared`: up to _FILE_STEP bytes of the block onto the
    stream, by reference (a DATA frame's header, then the block's bytes:
    the QUIC stream keeps the block until they're acknowledged, rather than
    a copy); their count, IO_PENDING, or an error."""
    var m = min(n, _FILE_STEP)
    var q = 0
    var i = 0
    var r = _send_prelude(ca, m, resumed, False, q, i)
    if r == 1:
        return m
    if r != 0:
        return r
    if m <= 0:
        return 0
    var sc = _conn(ca)
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    var h = H3Ptr(unsafe_from_address=hs[].h3)
    var qp = QuicPtr(unsafe_from_address=q)
    _frame(h, qp, i, H3_DATA, 0, m, header_only=True)
    qp[].stream_write_shared(i, block, offset, m)
    sc[].resp_bytes += m
    _wake_endpoint(h)
    return m


def h3_file_send(ca: Int, fd: Int, offset: Int, n: Int, resumed: Bool) -> Int:
    """`Response.send_file`: up to _FILE_STEP bytes read from the file into
    the stream; their count, IO_PENDING, or an error."""
    var m = min(n, _FILE_STEP)
    var q = 0
    var i = 0
    var r = _send_prelude(ca, m, resumed, False, q, i)
    if r == 1:
        return m
    if r != 0:
        return r
    if m <= 0:
        return 0
    var sc = _conn(ca)
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    var h = H3Ptr(unsafe_from_address=hs[].h3)
    # Read straight into the stream's buffer, after room for the DATA
    # frame's header; the header goes in after, its length in the width
    # `m` takes (QUIC's varints needn't be minimal), so a short read
    # still fits it.
    var qp = QuicPtr(unsafe_from_address=q)
    var width = varint_size(m)
    var p = qp[].stream_room(i, 1 + width + m)
    var got = pread(fd, p + 1 + width, m, offset)
    if got <= 0:
        return ERR_FILE
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)[] = UInt8(H3_DATA)
    _ = put_varint(p + 1, got, width)
    qp[].stream_wrote(i, 1 + width + got)
    sc[].resp_bytes += got
    _wake_endpoint(h)
    return got


def h3_body_step(ca: Int, all: Bool, resumed: Bool) -> Int:
    """`Request.read` (`all`: `read_body`) on an HTTP/3 stream an async
    handler owns: as over HTTP/2, or IO_PENDING while waiting for DATA."""
    var sc = _conn(ca)
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    var cx = _ctx(sc[].ctx)
    var ex = exec_at(cx[].executor)
    if resumed:
        hs[].waiter = WaitToken(0, 0, 0)
        var w = io_wake_check(cx[].executor)
        if w != 0:
            return w
    var qp = QuicPtr(unsafe_from_address=hs[].quic)
    if qp[].is_closed():
        return ERR_CLOSED
    var hl = sc[].head.head_len
    if not resumed:
        var n = sc[].chunk_len
        if n > 0:
            var base = sc[].inbuf.ptr()
            var rest = sc[].inbuf.end - hl - n
            for k in range(rest):
                Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base + hl + k)[] = UInt8(_b(base + hl + n + k))
            sc[].inbuf.end -= n
            sc[].chunk_len = 0
            _wake_endpoint(H3Ptr(unsafe_from_address=hs[].h3))  # room to read more
        if all:
            _collect_begin(sc)
    var avail = sc[].inbuf.end - hl
    if avail > 0:
        sc[].wait_since = -1
        if not all:
            sc[].chunk_len = avail
            return avail
        if sc[].body_len + avail > cx[].config.max_body:
            return ERR_TOO_LARGE
        _buf(sc[].body_buf)[].append(sc[].inbuf.ptr() + hl, avail)
        sc[].body_len += avail
        sc[].inbuf.end = hl
        _wake_endpoint(H3Ptr(unsafe_from_address=hs[].h3))
    if sc[].body_done:
        return 0
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    var now = ex[].now()
    if sc[].wait_since < 0:
        sc[].wait_since = now
    var deadline = deadline_after(sc[].wait_since, cx[].body_idle_ns)
    if cx[].config.body_deadline_ms > 0:
        deadline = min(deadline, deadline_after(sc[].body_start, cx[].body_deadline_ns))
    if deadline <= now:
        return ERR_TIMED_OUT
    hs[].waiter = ex[].begin_wait()
    ex[].arm_timer(deadline, hs[].waiter)
    return IO_PENDING


# --------------------------------------------------------------------------
# WebSockets (RFC 9220): an extended CONNECT's stream once accepted
# --------------------------------------------------------------------------
#
# As over HTTP/2 (mojo_http/h2/server.mojo): the handler accepts with a
# HEADERS frame (:status 200, no content-length); its frames go out in DATA
# frames as it sends (`h3_ws_out`, waiting while _STREAM_HIGH bytes are
# unsent), the client's are read behind the head like a body (within
# _BODY_HIGH, and not while our output waits), and `h3_ws_input` waits for
# more. When the handler returns, our close and FIN go (`_reap`); the
# client's side then ends with its own (FIN: RFC 9220 3).


def h3_ws_accept(ca: Int) -> Int:
    """`WebSocket.accept` on an extended CONNECT: HEADERS with :status 200
    (`status`) and the response's fields, no content-length. 0, or
    ERR_CLOSED if the stream is gone."""
    var sc = _conn(ca)
    var q = 0
    var i = 0
    if not _live_stream(sc, q, i):
        return ERR_CLOSED
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    if hs[].head_sent:
        return ERR_CLOSED
    var h = H3Ptr(unsafe_from_address=hs[].h3)
    sc[].compress_level = 0
    sc[].streaming = True
    sc[].head_hook = False  # (a handshake is not a response for `on_head`)
    _send_head(h, QuicPtr(unsafe_from_address=q), hs, sc, sc[].status, -1)
    _wake_endpoint(h)
    return 0


def h3_ws_out(ca: Int, wait: Bool) -> Int:
    """The WebSocket's frames queued in `stream_out` go on the stream as a
    DATA frame. 1; with `wait`, IO_PENDING while _STREAM_HIGH bytes are
    unsent (`h3_turn` wakes it as they go); ERR_CLOSED once the stream is
    gone, ERR_CANCELLED."""
    var sc = _conn(ca)
    var q = 0
    var i = 0
    if not _live_stream(sc, q, i):
        sc[].stream_out.clear()
        return ERR_CLOSED
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    var h = H3Ptr(unsafe_from_address=hs[].h3)
    var qp = QuicPtr(unsafe_from_address=q)
    if sc[].stream_out.readable() > 0:
        _frame(h, qp, i, H3_DATA, sc[].stream_out.read_ptr(), sc[].stream_out.readable())
        sc[].stream_out.clear()
        _wake_endpoint(h)
    if not wait or qp[].stream_unsent(i) < _STREAM_HIGH:
        return 1
    var ex = exec_at(_ctx(sc[].ctx)[].executor)
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    hs[].tx_waiter = ex[].begin_wait()
    return IO_PENDING


def h3_ws_input(ca: Int, deadline: Int) -> Int:
    """The WebSocket's reader decoded what had come and wants more: 0 once
    the client ended its side (FIN), ERR_CLOSED once the stream is gone,
    ERR_TIMED_OUT past `deadline` (if > 0), ERR_CANCELLED, or IO_PENDING
    until DATA comes (or the deadline). If QUIC holds more of the stream
    than was read (no room before), the endpoint is woken to read it."""
    var sc = _conn(ca)
    var q = 0
    var i = 0
    if not _live_stream(sc, q, i):
        return ERR_CLOSED
    var hs = H3StreamPtr(unsafe_from_address=sc[].h3)
    var qp = QuicPtr(unsafe_from_address=q)
    if qp[].stream_readable(i) > 0:
        _wake_endpoint(H3Ptr(unsafe_from_address=hs[].h3))
    if sc[].body_done:
        return 0
    var ex = exec_at(_ctx(sc[].ctx)[].executor)
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if deadline > 0 and deadline <= ex[].now():
        return ERR_TIMED_OUT
    hs[].waiter = ex[].begin_wait()
    if deadline > 0:
        ex[].arm_timer(deadline, hs[].waiter)
    return IO_PENDING


# --------------------------------------------------------------------------
# A worker's endpoint
# --------------------------------------------------------------------------


def h3_endpoint(
    ctx: Int, tls: Int, fd: Int, retry: Bool, token_key: Int, worker: Int, routed: Bool, token_log: Int = 0
) -> Int:
    """A worker's HTTP/3 endpoint on its own bound UDP socket `fd`: its
    H3Env's address (with the QuicServer), or 0 if it can't be registered. The rest
    are the QuicServer's."""
    try:
        var sock = UdpSocket.adopt(current_executor(), fd)
        var em = alloc(Layout[H3Env].single())
        em.unsafe_ptr().unsafe_write(H3Env(ctx))
        var env = Int(em^.unsafe_leak())
        var sm = alloc(Layout[QuicServer].single())
        sm.unsafe_ptr().unsafe_write(QuicServer(sock, tls, h3_turn, env, h3_free, retry, token_key, worker, routed, token_log))
        EnvPtr(unsafe_from_address=env)[].server = Int(sm^.unsafe_leak())
        return env
    except:
        return 0


def h3_server_of(env: Int) -> Int:
    return EnvPtr(unsafe_from_address=env)[].server


def h3_endpoint_free(env: Int):
    """After its loop has stopped: the QuicServer (its connections end), the
    socket, the endpoint."""
    var e = EnvPtr(unsafe_from_address=env)
    var srv = Pointer[QuicServer, MutUntrackedOrigin](unsafe_from_address=e[].server)
    var sock = srv[].sock
    srv.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=srv).unsafe_with_layout(Layout[QuicServer].single()))
    sock.close()
    e[].server = 0
    e.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=e).unsafe_with_layout(Layout[H3Env].single()))
