"""HTTP/2 connections (RFC 9113) for the HTTP server.

A connection that negotiates `h2` through ALPN, or that starts with the
HTTP/2 preface on cleartext (prior knowledge), leaves the HTTP/1.1 state
machine for `h2_step`. It stays one task. Each step reads and handles
frames, runs handlers for complete requests, schedules DATA, writes, and
then waits once for everything that can move it on: the socket (in
whichever direction the transport needs), the nearest deadline, a
streaming producer adding data, or a producer returning. That wait's token
is registered with each of them, so whichever comes first wakes it.

Streams. Each request gets a pooled context: the same `Conn` struct
HTTP/1.1 uses, so `Request`, `Response` and `Stream` work unchanged. HPACK
writes the fields into the context's input buffer with `RequestHead`'s
layout (pseudo-header fields become the method and target; `:authority`
becomes `host` when there's none), and the body follows. A handler runs,
synchronously, once its request is complete. The response is
HPACK-encoded (`:status`, `date`, `content-length`, then the handler's
fields, lowercased, without connection-specific ones) and its body goes
out as DATA within the flow-control windows, round robin between streams
a frame at a time, batched in the connection's output buffer.

A streaming producer (`Response.stream`) appends to its stream's pending
body and wakes the connection; it waits while `_STREAM_BUF` bytes are
unsent and the connection wakes it as they drain. When it returns, the
stream ends (or is reset if it returned nonzero).

A file body (`Response.send_file`, which `Static` uses) isn't queued at
all: the stream takes its own descriptor for the file, and each DATA frame
is read from it straight into the connection's output when its turn comes,
so a stream sending a file holds no buffer and its handler isn't woken
for each piece. The descriptor closes when the file has gone, or with the
stream.

An async handler (`mojo_http/http/app.mojo`) starts as soon as its
request's HEADERS are in. DATA is appended to its context and wakes it
when it waits in `Request.read`; the stream's window reopens only as the
handler takes the bytes, so a slow reader slows the client down instead
of filling memory. Its first `Response.send` sends HEADERS (no
content-length), later ones queue DATA as a producer's do; when it
returns, the stream ends.

WebSockets (RFC 8441): our SETTINGS offer the extended CONNECT, and one
with `:protocol websocket` becomes a request shown as the GET it stands
for; an accepting handler's stream then carries the WebSocket's frames in
DATA (see "WebSockets" below). Another `:protocol` gets a 501.

Limits, per connection. At most MAX_STREAMS concurrent streams (more are
refused), header lists up to `max_head` (431 beyond; a hard cap fails the
connection), bodies up to `max_body` (413). Request bodies get stream
windows only while the connection buffers less than `_body_budget`.
Frames stop being read while `_OUT_HIGH` bytes of output wait, so a peer
that doesn't read can't make us queue more. Peer resets of unfinished
streams (Rapid Reset, CVE-2023-44487) and frames that cost work without
progress (PING, SETTINGS, empty DATA, PRIORITY) are rate limited with
token buckets; header blocks split into many CONTINUATION frames are
bounded in size and count. Deadlines: `request_timeout_ms` for a request
to arrive (408), `write_timeout_ms` for a stalled stream (reset) or
socket (close), `idle_timeout_ms` with no streams (GOAWAY).
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy, unsafe_memmove
from std.sys import size_of

from mojo_http.http.ascii import ascii_prefix
from mojo_http.http.buffer import ByteBuf, bytes_equal, copy_bytes
from mojo_http.http.parser import eq_ignore_case, host_valid, is_head_method, is_token, sendable_value, target_valid, utf8_valid
from mojo_http.http.response import ResponseFields, reason_phrase
from mojo_http.http.server import (
    app_head,
    fresh_response,
    stream_context_ready,
    Conn,
    ConnPtr,
    conn_tx,
    conn_send,
    stream_borrow_buffers,
    Request,
    Response,
    Stream,
    ERR_FILE,
    ERR_TOO_LARGE,
    EXT_OTHER,
    EXT_WEBSOCKET,
    _declared_mismatch,
    _buf,
    _collect_begin,
    _conn,
    _count_request,
    _ctx,
    _no_stream,
    start_producer,
    _req,
    _req_end,
    _res,
    _resolve_endpoint,
    _stream_result,
    alt_svc_due,
    conn_buffers,
)
from mojo_http.http.compress import compress_buffered, compress_file_piece, compress_piece, stream_end
from mojo_http.http.websocket import ws_closing_input, ws_end, ws_open_input, ws_unaccepted
from mojo_http.net.transport import LINGER_BYTES, LINGER_NS, WANT_READ, WANT_WRITE, TcpTransport
from mojo_http.http.shared import shared_bytes, shared_release, shared_retain
from mojo_http.platform.fs import close_file, dup_fd, pread
from mojo_http.platform.clock import deadline_after, ms_to_ns
from mojo_http.runtime.executor import RawTask, exec_at, raw_cancel, raw_done, raw_release, raw_set_joiner
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_budget_yield, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at

from .frame import (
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
    INTERNAL_ERROR,
    MAX_WINDOW,
    NO_ERROR,
    PING,
    PREFACE,
    PREFACE_LEN,
    PRIORITY,
    PROTOCOL_ERROR,
    PUSH_PROMISE,
    REFUSED_STREAM,
    RST_STREAM,
    SETTINGS,
    SETTINGS_ENABLE_CONNECT_PROTOCOL,
    SETTINGS_ENABLE_PUSH,
    SETTINGS_HEADER_TABLE_SIZE,
    SETTINGS_INITIAL_WINDOW_SIZE,
    SETTINGS_MAX_CONCURRENT_STREAMS,
    SETTINGS_MAX_FRAME_SIZE,
    SETTINGS_MAX_HEADER_LIST_SIZE,
    STREAM_CLOSED,
    WINDOW_UPDATE,
    _put_header,
    _put_length,
    append_frame_header,
    append_setting,
    append_u32,
    frame_flags,
    frame_length,
    frame_stream,
    frame_type,
    u32,
)
from .frame import COMPRESSION_ERROR as H2_COMPRESSION_ERROR
from .hpack import (
    PSEUDO_METHOD,
    PSEUDO_PATH,
    PSEUDO_SCHEME,
    PSEUDO_AUTHORITY,
    INDEXED_METHOD,
    INDEXED_SCHEME,
    INDEXED_PATH,
    PSEUDO_PROTOCOL,
    COMPRESSION_ERROR,
    HPACK_OK,
    LIST_ABUSIVE,
    LIST_TOO_LARGE,
    HpackDecoder,
    HpackTables,
    HpackEncoder,
    encode_status,
)
from .stall import ConnStall, StreamStall

comptime MAX_STREAMS = 100
"""SETTINGS_MAX_CONCURRENT_STREAMS."""
comptime _SLOTS = 128
"""Stream slots: a reset stream keeps its slot until its producer returns."""
comptime _SLOTS_START = 16
"""Slots a connection has room for at first, doubled as it opens more streams at once:
all _SLOTS were 20 KiB a connection."""
comptime _CONN_WINDOW = 1 << 24
"""Connection receive window; replenished as DATA arrives (memory is bounded
per stream and by the body budget instead)."""
comptime _OUT_HIGH = 256 * 1024
comptime _COALESCE = 128 * 1024
"""Output gathered before it's sent: room for a batch of 32 streams' answers of a few KiB
each in one send, which 64 KiB split in two (json-h2c +5 to +10%, and less memory)."""
comptime _OUT_RESERVE_MIN = 8 * 1024
"""A batch of output at least this large has its successor's room reserved up
front (`out_batch`). Smaller ones fit what the buffer pool hands out."""
comptime _EXT_MIN = 1024
"""A cached file's DATA payload of at least this much goes out from the
file over TLS (`ext`); a smaller one is copied (fewer pieces a record)."""
comptime _STREAM_BUF = 64 * 1024
comptime _RESET_RING = 128
"""Streams we reset recently: frames still in flight for them are ignored.
At least MAX_STREAMS, so a burst that resets every open stream is
remembered whole (else the peer's trailers on the oldest were a connection
error). Allocated at a connection's first reset."""
comptime _POOL_MAX = 256
"""Stream contexts a worker keeps for reuse, across its connections: a
connection with 100 streams in flight takes that many at once."""
comptime _POOL_BUF_MAX = 64 * 1024
"""A stream context whose input buffer grew past this isn't pooled."""
comptime _MAX_CONTINUATIONS = 64
comptime _WS_CLOSE_NS = 2_000_000_000
"""How long a WebSocket's stream waits for the client's close after ours
(as over HTTP/1.1)."""

# Token buckets (milli-tokens, refilled per second).
comptime _RESET_BURST = 256
comptime _RESET_RATE = 128
comptime _FLOOD_BURST = 1000
comptime _FLOOD_RATE = 1000

# Stream slot states.
comptime _FREE = 0
comptime _OPEN = 1
"""Receiving the request (open)."""
comptime _RESPONDING = 2
"""The request is complete (half-closed, remote); answering it."""
comptime _ZOMBIE = 3
"""Closed, but its producer task hasn't returned yet."""

# Connection close states.
comptime _RUNNING = 0
comptime _DRAINING = 1
"""Finishing the streams we have, then closing (GOAWAY sent, peer EOF or
peer GOAWAY)."""
comptime _ABORTING = 2
"""A connection error, a transport failure or shutdown: streams are
aborted; close once the producers have returned."""



@fieldwise_init
struct _Slot(ImplicitlyCopyable, Movable):
    var id: Int
    var state: Int
    var ctx: Int
    var recv_window: Int
    var send_window: Int
    var body: Int
    """Request body bytes received."""
    var expect: Int
    """The request's content-length, or -1."""
    var deadline: Int
    """The request's deadline while it arrives, or a closing WebSocket's
    (`ws_closing`). -1 if none."""
    var stall: StreamStall
    """What the response owes while flow control stops it (h2/stall.mojo)."""
    var head_sent: Bool
    var end_pending: Bool
    """No more body is coming: END_STREAM goes with the last DATA."""
    var producing: Bool
    """A task (producer or handler) works on this stream."""
    var task: Bool
    """That task is an async handler (it reads the body itself)."""
    var is_head: Bool
    var waiter_rec: Int
    var waiter_gen: Int
    var waiter_seq: Int
    var file_fd: Int
    """A file the body continues from (`Response.send_file`): the stream's
    own descriptor, read by `_schedule` straight into the output; -1 if
    none."""
    var file_off: Int
    var file_left: Int
    """The file's bytes still to send; the response's queued bytes
    (`resp_body`) go after them."""
    var mem_block: Int
    """Or a shared block the body continues from (`Response.send_shared`):
    the stream holds a reference, and DATA comes from it, from `file_off`
    (copied into `out`, or over TLS sealed where it is: `ext`); 0 if none."""
    var tx_rec: Int
    """A sender waiting for room: a response's `send`, or a WebSocket's.
    Whoever reads (`Request.read`, a WebSocket's receive) waits in
    `waiter_*`: the two may be different tasks."""
    var tx_gen: Int
    var tx_seq: Int
    var ws_closing: Bool
    """A WebSocket's handler returned and our close and END_STREAM went;
    the client's close (or END_STREAM) is awaited until `deadline`."""

    @staticmethod
    def empty() -> Self:
        return Self(0, _FREE, 0, 0, 0, 0, -1, -1, StreamStall.none(), False, False, False, False, False, 0, 0, 0, -1, 0, 0, 0, 0, 0, 0, False)


comptime SlotPtr = Pointer[_Slot, MutUntrackedOrigin]


@fieldwise_init
struct _Payload(ImplicitlyCopyable, TrivialRegisterPassable):
    """A DATA payload that stays in its cached file (`H2.ext`)."""

    var at: Int
    """Its position in `out`'s byte stream (`out_gone` counts)."""
    var addr: Int
    var n: Int
    var block: Int
    """The block it holds a reference to."""


struct H2(Movable):
    var conn: Int
    var ex: Int
    var tables: Int
    var dec: HpackDecoder
    var slots: List[_Slot]
    """The slots used so far and room for more, reached by address (`_slot`): `fresh`
    counts how far that has got. Room for _SLOTS_START at first, doubled by
    `_open_slot` up to _SLOTS (memory the allocator reuses is resident however little
    of it a connection touches)."""
    var fresh: Int
    var active: List[Int]
    """Slot indices in use, in arrival order; freed slots are swept out."""
    var dirty: Bool
    var free_slots: List[Int]
    """Slots freed (slots from `fresh` on are free too)."""
    var fields: List[Int]
    var scratch: ByteBuf
    """Decoded fields that are discarded (trailers, refused streams)."""
    var hblock: ByteBuf
    """A header block arriving in CONTINUATION frames."""
    var hb_stream: Int
    var hb_flags: Int
    var hb_frames: Int
    var hb_bad_dep: Bool
    var enc: HpackEncoder
    """Response fields already sent on this connection (RFC 7541 2.3.2)."""
    var alt_svc_sent: Bool
    """The connection's first response went out (with Alt-Svc while the
    worker serves HTTP/3: `alt_svc_due`)."""
    var num: ByteBuf
    var resets: List[Int]
    var reset_pos: Int
    var prepared: Int
    """Complete requests at the end of active, decoded in wire order and
    awaiting dispatch. No further frames are handled until they run."""
    var last_code: Int
    """The first header error stops the batch, so only its last can fail."""
    var last_id: Int
    var open_count: Int
    var started: Int
    var peer_max_frame: Int
    var peer_window: Int
    var peer_table: Int
    var send_window: Int
    var recv_window: Int
    var recv_used: Int
    var body_bytes: Int
    var budget: Int
    var preface_done: Bool
    var settings_seen: Bool
    var goaway_sent: Bool
    var goaway_id: Int
    var closing: Int
    var peer_eof: Bool
    var lost: Bool
    var lingering: Bool
    """After a GOAWAY: a lingering close (LINGER_NS, LINGER_BYTES)."""
    var linger_until: Int
    var linger_left: Int
    var shut: Bool
    """Our sending side is ended (Transport.shutdown)."""
    var starved: Bool
    """A stream window wasn't reopened because of the body budget."""
    var read_want: Int
    var write_want: Int
    var write_since: Int
    var stall: ConnStall
    """What the connection owes for the responses that wait for its window
    (h2/stall.mojo)."""
    var idle_since: Int
    var rr: Int
    var notify_rec: Int
    var notify_gen: Int
    var notify_seq: Int
    var reset_tokens: Int
    var reset_at: Int
    var flood_tokens: Int
    var flood_at: Int
    var max_head: Int
    var max_body: Int
    var max_requests: Int
    var request_ns: Int
    var idle_ns: Int
    var write_ns: Int
    var out_batch: Int
    """The size of the output buffer's last batch when it was sent."""
    var sent: Int
    """Bytes of output written to the transport so far."""
    var ext: List[_Payload]
    """Over TLS: DATA payloads that stay in their cached file rather than
    being copied into `out` (`_schedule`), in output order. `_flush` seals
    records from `out` and these together (`send_pieces`)."""
    var ext_head: Int
    """The first of `ext` still to go, and how much of it has."""
    var ext_off: Int
    var ext_bytes: Int
    """Bytes in `ext` still to go."""
    var out_gone: Int
    """Bytes taken out of `out` so far (the stream `ext`'s positions count)."""
    var pieces: List[Int]
    """A record's pieces, (address, length) pairs (`_flush_pieces`)."""
    var flushing: List[Int]
    """Contexts of streams whose response is complete but not yet written
    (END_STREAM is in the output buffer), and, after each, the `sent`
    total that writes it: the request ends (`App.on_response`) once it
    has gone out, as a written HTTP/1.1 response's does."""

    def __init__(out self, conn: Int, ex: Int, tables: Int, now: Int):
        var c = _conn(conn)
        var cfg = _ctx(c[].ctx)[].config
        self.conn = conn
        self.ex = ex
        self.tables = tables
        self.dec = HpackDecoder()
        self.slots = List[_Slot](unsafe_uninit_length=_SLOTS_START)
        self.fresh = 0
        self.active = List[Int]()
        self.dirty = False
        self.free_slots = List[Int]()
        self.out_batch = 0
        self.sent = 0
        self.ext = List[_Payload]()
        self.ext_head = 0
        self.ext_off = 0
        self.ext_bytes = 0
        self.out_gone = 0
        self.pieces = List[Int]()
        self.flushing = List[Int]()
        self.fields = List[Int]()
        self.scratch = ByteBuf(0)
        self.hblock = ByteBuf(0)
        self.hb_stream = 0
        self.hb_flags = 0
        self.hb_frames = 0
        self.hb_bad_dep = False
        self.enc = HpackEncoder()
        self.alt_svc_sent = False
        self.num = ByteBuf(0)
        self.resets = List[Int]()
        self.reset_pos = 0
        self.prepared = 0
        self.last_code = HPACK_OK
        self.last_id = 0
        self.open_count = 0
        self.started = 0
        self.peer_max_frame = DEFAULT_MAX_FRAME
        self.peer_window = DEFAULT_WINDOW
        self.peer_table = 4096
        self.send_window = DEFAULT_WINDOW
        self.recv_window = _CONN_WINDOW
        self.recv_used = 0
        self.body_bytes = 0
        self.budget = max(2 * cfg.max_body, 1 << 20)
        self.preface_done = False
        self.settings_seen = False
        self.goaway_sent = False
        self.goaway_id = 0
        self.closing = _RUNNING
        self.peer_eof = False
        self.lost = False
        self.lingering = False
        self.linger_until = 0
        self.linger_left = 0
        self.shut = False
        self.starved = False
        self.read_want = 0
        self.write_want = 0
        self.write_since = -1
        self.stall = ConnStall.none()
        self.idle_since = now
        self.rr = 0
        self.notify_rec = 0
        self.notify_gen = 0
        self.notify_seq = 0
        self.reset_tokens = _RESET_BURST * 1000
        self.reset_at = now
        self.flood_tokens = _FLOOD_BURST * 1000
        self.flood_at = now
        self.max_head = cfg.max_head
        self.max_body = cfg.max_body
        self.max_requests = cfg.max_requests_per_conn
        self.request_ns = ms_to_ns(cfg.request_timeout_ms)
        self.idle_ns = ms_to_ns(cfg.idle_timeout_ms)
        self.write_ns = ms_to_ns(cfg.write_timeout_ms)


comptime H2Ptr = Pointer[H2, MutUntrackedOrigin]


def h2_held(addr: Int) -> Int:
    """The bytes an HTTP/2 connection's streams hold (their requests, and responses not
    yet sent: waiting for the client's window, mostly), with a kilobyte a stream for
    its records. For choosing which connections to shed when memory runs short."""
    var h = H2Ptr(unsafe_from_address=addr)
    var n = 0
    for i in range(h[].fresh):
        if h[].slots[i].state != _FREE and h[].slots[i].ctx != 0:
            n += conn_buffers(_conn(h[].slots[i].ctx)) + 1024
    for k in range(0, len(h[].flushing), 2):
        n += conn_buffers(_conn(h[].flushing[k])) + 1024
    return n
comptime TablesPtr = Pointer[HpackTables, MutUntrackedOrigin]


@always_inline
def _h2(addr: Int) -> H2Ptr:
    return H2Ptr(unsafe_from_address=addr)


@always_inline
def _slot(h: H2Ptr, i: Int) -> SlotPtr:
    return SlotPtr(unsafe_from_address=Int(h[].slots.unsafe_ptr()) + i * size_of[_Slot]())


@always_inline
def _c(h: H2Ptr) -> ConnPtr:
    return _conn(h[].conn)


@always_inline
def _t(h: H2Ptr) -> TablesPtr:
    return TablesPtr(unsafe_from_address=h[].tables)


@always_inline
def _now(h: H2Ptr) -> Int:
    return exec_at(h[].ex)[].now()


@always_inline
def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _is_scheme(p: Int, n: Int) -> Bool:
    """A URI scheme (RFC 3986 3.1): a letter, then letters, digits, "+",
    "-" and ".". One that isn't http's may have no authority."""
    for j in range(n):
        var c = _b(p + j)
        if 65 <= c <= 90 or 97 <= c <= 122:
            continue
        if j == 0 or not (48 <= c <= 57 or c == 43 or c == 45 or c == 46):
            return False
    return n > 0


@always_inline
def _eq(addr: Int, n: Int, lit: StringSpan) -> Bool:
    return n == lit.byte_length() and bytes_equal(addr, Int(lit.unsafe_ptr()), n)


# --------------------------------------------------------------------------
# Tables (one per worker) and the connection's lifetime
# --------------------------------------------------------------------------


@no_inline
def h2_tables_new() -> Int:
    var mem = alloc(Layout[HpackTables].single())
    mem.unsafe_ptr().unsafe_write(HpackTables())
    return Int(mem^.unsafe_leak())


@no_inline
def h2_tables_free(addr: Int):
    var p = TablesPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[HpackTables].single()))


@no_inline
def _h2_new(ca: Int) -> Int:
    var c = _conn(ca)
    var cx = _ctx(c[].ctx)
    if cx[].h2_tables == 0:
        cx[].h2_tables = h2_tables_new()
    var mem = alloc(Layout[H2].single())
    mem.unsafe_ptr().unsafe_write(H2(ca, cx[].executor, cx[].h2_tables, exec_at(cx[].executor)[].now()))
    var addr = Int(mem^.unsafe_leak())
    var h = _h2(addr)
    # Our preface: SETTINGS, then the connection window opened up. The
    # extended CONNECT is always offered: any async handler may accept a
    # WebSocket, as over HTTP/1.1, and a route that doesn't answers as it
    # would anything else (a 2xx becoming a 501: `ws_unaccepted`).
    var out = Pointer(to=c[].out).unsafe_origin_cast[MutUntrackedOrigin]()
    append_frame_header(out[], 18, SETTINGS, 0, 0)
    append_setting(out[], SETTINGS_MAX_CONCURRENT_STREAMS, MAX_STREAMS)
    append_setting(out[], SETTINGS_MAX_HEADER_LIST_SIZE, h[].max_head)
    append_setting(out[], SETTINGS_ENABLE_CONNECT_PROTOCOL, 1)
    append_frame_header(out[], 4, WINDOW_UPDATE, 0, 0)
    append_u32(out[], _CONN_WINDOW - DEFAULT_WINDOW)
    return addr


@no_inline
def _h2_free(h: H2Ptr):
    _unflushed(h)
    _ext_clear(h)
    for i in range(h[].fresh):
        var s = _slot(h, i)
        if s[].state != _FREE:
            _drop_file(s)
            _ctx_free(s[].ctx)
            s[].state = _FREE
    h.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=h).unsafe_with_layout(Layout[H2].single()))


# --------------------------------------------------------------------------
# Stream contexts and slots
# --------------------------------------------------------------------------


@no_inline
def _ctx_get(h: H2Ptr, slot: Int) -> Int:
    var c = _c(h)
    var pool = Pointer(to=_ctx(c[].ctx)[].h2_pool)
    var addr: Int
    if len(pool[]) > 0:
        addr = pool[].pop()
        # Maybe another connection's: this one's identity.
        var r = _conn(addr)
        r[].src = c[].src
        r[].gen = c[].gen
        r[].tx_state = c[].tx_state
        r[].tls = c[].tls
        r[].peer = c[].peer
        r[].peer6 = c[].peer6
    else:
        var mem = alloc(Layout[Conn].single())
        mem.unsafe_ptr().unsafe_write(Conn(c[].src, c[].gen, c[].ctx, c[].tx_state))
        addr = Int(mem^.unsafe_leak())
        _conn(addr)[].peer = c[].peer
        _conn(addr)[].peer6 = c[].peer6
        stream_borrow_buffers(_conn(addr))
    var sc = _conn(addr)
    sc[].h2 = Int(h)
    sc[].h2_slot = slot
    stream_context_ready(sc)
    return addr


@no_inline
def _ctx_put(h: H2Ptr, addr: Int):
    var sc = _conn(addr)
    _req_end(addr)
    var collected = _buf(sc[].body_buf)[].cap if sc[].body_buf != 0 else 0
    var pool = Pointer(to=_ctx(sc[].ctx)[].h2_pool)
    if (
        len(pool[]) < _POOL_MAX
        and sc[].inbuf.cap <= _POOL_BUF_MAX
        and sc[].resp_body.cap <= _POOL_BUF_MAX
        and collected <= _POOL_BUF_MAX
    ):
        pool[].append(addr)
    else:
        _ctx_free(addr)


def h2_pool_free(pool: List[Int]):
    """A stopping worker's pooled stream contexts (their requests ended)."""
    for k in range(len(pool)):
        var sc = _conn(pool[k])
        sc.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=sc).unsafe_with_layout(Layout[Conn].single()))


@no_inline
def _ctx_free(addr: Int):
    _req_end(addr)
    var sc = _conn(addr)
    sc.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=sc).unsafe_with_layout(Layout[Conn].single()))


def _find(h: H2Ptr, sid: Int) -> Int:
    # A client's stream IDs only go up, so one past the last opened is new:
    # no scan (the common case, every request's HEADERS).
    if sid > h[].last_id:
        return -1
    # With consecutive stream IDs the offset from the newest one
    # gives the position. Otherwise fall back to the ordered search.
    var guess = len(h[].active) - 1 - ((h[].last_id - sid) >> 1)
    if guess >= 0:
        var index = h[].active[guess]
        var slot = _slot(h, index)
        if slot[].id == sid:
            return index if slot[].state != _FREE else -1
    # Active streams are appended in increasing ID order. A release
    # leaves its ID intact until the next sweep, which is stable and
    # precedes any reuse of the slot.
    var lo = 0
    var hi = len(h[].active)
    while lo < hi:
        var mid = (lo + hi) >> 1
        var pos = h[].active[mid]
        var entry = _slot(h, pos)
        var number = entry[].id
        if number == sid:
            return pos if entry[].state != _FREE else -1
        if number < sid:
            lo = mid + 1
        else:
            hi = mid
    return -1


def _sweep(h: H2Ptr):
    if not h[].dirty:
        return
    var k = 0
    for j in range(len(h[].active)):
        var i = h[].active[j]
        if _slot(h, i)[].state != _FREE:
            h[].active[k] = i
            k += 1
    while len(h[].active) > k:
        _ = h[].active.pop()
    h[].dirty = False


def _grow_slots(h: H2Ptr):
    """Room for twice the slots, up to _SLOTS. The slots move: nothing holds one's
    address across `_open_slot`, the only caller."""
    var n = len(h[].slots)
    var bigger = List[_Slot](unsafe_uninit_length=min(2 * n, _SLOTS))
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(bigger.unsafe_ptr())),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(h[].slots.unsafe_ptr())),
        count=n * size_of[_Slot](),
    )
    h[].slots = bigger^


def _open_slot(h: H2Ptr, sid: Int) -> Int:
    """A slot and context for a new stream (counted as open), or -1."""
    _sweep(h)
    if h[].open_count >= MAX_STREAMS or (len(h[].free_slots) == 0 and h[].fresh == _SLOTS):
        return -1
    var i: Int
    if len(h[].free_slots) > 0:
        i = h[].free_slots.pop()
    else:
        if h[].fresh == len(h[].slots):
            _grow_slots(h)
        i = h[].fresh
        h[].fresh += 1
    var s = _slot(h, i)
    s.unsafe_write(_Slot.empty())
    s[].id = sid
    s[].state = _OPEN
    s[].ctx = _ctx_get(h, i)
    s[].recv_window = DEFAULT_WINDOW
    s[].send_window = h[].peer_window
    s[].deadline = deadline_after(_now(h), h[].request_ns)
    h[].active.append(i)
    h[].open_count += 1
    return i


def _release(h: H2Ptr, i: Int):
    """Free a slot whose producer (if any) has returned. Its context goes
    back too, unless `_close_slot` keeps it until its response is written."""
    var s = _slot(h, i)
    _drop_file(s)
    if s[].state == _OPEN or s[].state == _RESPONDING:
        h[].open_count -= 1
    if not s[].task:
        h[].body_bytes -= s[].body
    s[].body = 0
    if s[].ctx != 0:
        _ctx_put(h, s[].ctx)
    s[].state = _FREE
    s[].ctx = 0
    h[].free_slots.append(i)
    h[].dirty = True
    if h[].open_count == 0:
        h[].idle_since = _now(h)


def _remember_reset(h: H2Ptr, sid: Int):
    if len(h[].resets) < _RESET_RING:
        if len(h[].resets) == 0:
            h[].resets.reserve(_RESET_RING)
        h[].resets.append(sid)
        return
    h[].resets[h[].reset_pos] = sid
    h[].reset_pos = (h[].reset_pos + 1) % _RESET_RING


def _was_reset(h: H2Ptr, sid: Int) -> Bool:
    for k in range(len(h[].resets)):
        if h[].resets[k] == sid:
            return True
    return False


def _wake_waiter(h: H2Ptr, s: SlotPtr):
    if s[].waiter_rec != 0:
        _ = exec_at(h[].ex)[].wake(WaitToken(s[].waiter_rec, s[].waiter_gen, s[].waiter_seq), WAKE_NOTIFY)
        s[].waiter_rec = 0


def _drop_file(s: SlotPtr):
    """Close the stream's file, or let go of its shared block, if it has
    one (sent, reset, or closing)."""
    if s[].file_fd >= 0:
        close_file(s[].file_fd)
        s[].file_fd = -1
    if s[].mem_block != 0:
        shared_release(s[].mem_block)
        s[].mem_block = 0
    s[].file_left = 0


def _abort(h: H2Ptr, i: Int, code: Int):
    """Close a stream now: reset it with `code` (none if negative: the peer
    reset it), drop its pending response, and stop its producer."""
    var s = _slot(h, i)
    if code >= 0:
        _reset_live(h, s[].id, code)
    var sc = _conn(s[].ctx)
    sc[].resp_body.clear()
    _drop_file(s)
    if s[].producing:
        raw_cancel(sc[].stream_task)
        _wake_waiter(h, s)
        _wake_sender(h, s)
        if s[].state == _OPEN or s[].state == _RESPONDING:
            h[].open_count -= 1
            if h[].open_count == 0:
                h[].idle_since = _now(h)
        if not s[].task:
            h[].body_bytes -= s[].body
        s[].body = 0
        s[].state = _ZOMBIE
    else:
        _release(h, i)


def _stream_error(h: H2Ptr, i: Int, code: Int):
    """A stream error the peer's own frame caused (a WINDOW_UPDATE of 0, DATA
    past END_STREAM or the window, a malformed request): the stream is reset
    as `_abort` resets it, and counted as a reset of the peer's. A client that
    makes the server reset its streams starts and stops as many handlers as
    one that resets them itself, and is held to the same rate (else Rapid
    Reset's limit is passed by not sending RST_STREAM: "MadeYouReset",
    CVE-2025-8671). A stream already closed and waiting for its handler costs
    nothing more, as in `_on_rst`."""
    if _slot(h, i)[].state != _ZOMBIE and not _spend(h, True):
        return  # the connection failed, and its streams with it
    _abort(h, i, code)


def _close_slot(h: H2Ptr, i: Int):
    """The response is complete (END_STREAM queued). The slot is free at
    once; the request ends once the output holding END_STREAM is written
    (`_written`). A WebSocket's stream first waits for the client's close,
    if it may still send one (`_ws_closing_data`): up to _WS_CLOSE_NS, then
    it's reset (CANCEL, `_on_timer`)."""
    var s = _slot(h, i)
    var sc = _conn(s[].ctx)
    if s[].state == _OPEN and sc[].ws != 0 and not s[].ws_closing and ws_open_input(s[].ctx):
        s[].ws_closing = True
        s[].end_pending = False
        s[].deadline = _now(h) + _WS_CLOSE_NS
        if not ws_closing_input(s[].ctx):  # what came already may hold it
            _ws_grant(h, s, sc)
            return
    if sc[].ws == 0:
        sc[].resp_done = True  # a WebSocket's was set as its handler returned (`ws_end`)
    if s[].state == _OPEN:
        # Answered before the request finished arriving: ask the peer to
        # stop sending it (RFC 9113 8.1).
        _reset_live(h, s[].id, NO_ERROR)
    var queued = _pending(h)
    if queued > 0:
        h[].flushing.append(s[].ctx)
        h[].flushing.append(h[].sent + queued)
        s[].ctx = 0
    _release(h, i)


def _written(h: H2Ptr):
    """End the requests whose responses are now written."""
    var k = 0
    while k < len(h[].flushing) and h[].flushing[k + 1] <= h[].sent:
        _ctx_put(h, h[].flushing[k])
        k += 2
    if k > 0:
        # In place, so the list keeps its capacity: a fresh list here cost
        # every write an allocation, and its regrowth more (2 a request one
        # stream at a time, 7 for 32 streams; bench/alloc_census.py).
        var rest = len(h[].flushing) - k
        for j in range(rest):
            h[].flushing[j] = h[].flushing[k + j]
        while len(h[].flushing) > rest:
            _ = h[].flushing.pop()


def _unflushed(h: H2Ptr):
    """The output won't be written (the transport failed, or the connection
    is closing with it): the waiting requests end incomplete."""
    var k = 0
    while k < len(h[].flushing):
        _conn(h[].flushing[k])[].resp_done = False
        _ctx_put(h, h[].flushing[k])
        k += 2
    h[].flushing.clear()


# --------------------------------------------------------------------------
# Output frames
# --------------------------------------------------------------------------


@always_inline
def _out(h: H2Ptr) -> Pointer[ByteBuf, MutUntrackedOrigin]:
    return Pointer(to=_c(h)[].out).unsafe_origin_cast[MutUntrackedOrigin]()


def _rst(h: H2Ptr, sid: Int, code: Int):
    var out = _out(h)
    append_frame_header(out[], 4, RST_STREAM, 0, sid)
    append_u32(out[], code)


def _reset_live(h: H2Ptr, sid: Int, code: Int):
    """Reset a stream that was open: frames the peer sent before seeing
    this are ignored (RFC 9113 5.1)."""
    _rst(h, sid, code)
    _remember_reset(h, sid)


def _window_update(h: H2Ptr, sid: Int, inc: Int):
    var out = _out(h)
    append_frame_header(out[], 4, WINDOW_UPDATE, 0, sid)
    append_u32(out[], inc)


def _goaway(h: H2Ptr, code: Int):
    var out = _out(h)
    append_frame_header(out[], 8, GOAWAY, 0, 0)
    append_u32(out[], h[].last_id)
    append_u32(out[], code)
    h[].goaway_sent = True
    h[].goaway_id = h[].last_id


def _fail(h: H2Ptr, code: Int):
    """Connection error: GOAWAY with `code`, abort every stream, close."""
    if h[].closing == _ABORTING:
        return
    _goaway(h, code)
    _abort_all(h)
    h[].closing = _ABORTING
    h[].write_since = -1


def _abort_all(h: H2Ptr):
    _sweep(h)
    for k in range(len(h[].active)):
        var i = h[].active[k]
        var s = _slot(h, i)
        if s[].state == _OPEN or s[].state == _RESPONDING:
            _abort(h, i, -1)


def _drain(h: H2Ptr):
    """Graceful close: no new streams, finish the others."""
    if h[].closing != _RUNNING:
        return
    if not h[].goaway_sent:
        _goaway(h, NO_ERROR)
    h[].closing = _DRAINING


def _spend(h: H2Ptr, reset: Bool) -> Bool:
    """Take a token from the reset or the flood bucket; on an empty bucket
    fail the connection (ENHANCE_YOUR_CALM) and return False."""
    var now = _now(h)
    if reset:
        h[].reset_tokens = min(
            _RESET_BURST * 1000, h[].reset_tokens + (now - h[].reset_at) * _RESET_RATE // 1_000_000
        )
        h[].reset_at = now
        if h[].reset_tokens < 1000:
            _fail(h, ENHANCE_YOUR_CALM)
            return False
        h[].reset_tokens -= 1000
    else:
        h[].flood_tokens = min(
            _FLOOD_BURST * 1000, h[].flood_tokens + (now - h[].flood_at) * _FLOOD_RATE // 1_000_000
        )
        h[].flood_at = now
        if h[].flood_tokens < 1000:
            _fail(h, ENHANCE_YOUR_CALM)
            return False
        h[].flood_tokens -= 1000
    return True


# --------------------------------------------------------------------------
# Requests: header blocks
# --------------------------------------------------------------------------


@always_inline
def _allowed_name(c: UInt8) -> Bool:
    return 0x20 < c < 0x7F and c != 0x3A and not (0x41 <= c <= 0x5A)


def _valid_field(base: Int, no: Int, nl: Int, vo: Int, vl: Int) -> Bool:
    """RFC 9113 8.2.1, for a regular (non-pseudo) field."""
    if nl == 0:
        return False
    if ascii_prefix[_allowed_name](base + no, nl) != nl:
        return False
    return sendable_value(base + vo, vl)


def _connection_specific[equal: def(Int, Int, StringSpan) thin -> Bool = eq_ignore_case](p: Int, n: Int) -> Bool:
    # A request field has already passed the lowercase check. An
    # application may write response fields in any ASCII case.
    return (
        equal(p, n, "connection")
        or equal(p, n, "keep-alive")
        or equal(p, n, "proxy-connection")
        or equal(p, n, "transfer-encoding")
        or equal(p, n, "upgrade")
    )


def _decimal(p: Int, n: Int) -> Int:
    if n == 0 or n > 18:
        return -1
    var v = 0
    for k in range(n):
        var c = _b(p + k)
        if c < 48 or c > 57:
            return -1
        v = v * 10 + c - 48
    return v


def _build_head(h: H2Ptr, i: Int) -> Bool:
    """Turn the decoded fields (h.fields, bytes in the context's inbuf) into
    the context's RequestHead. False if the request is malformed."""
    var s = _slot(h, i)
    var expect = -1
    var ok = build_request_head(_conn(s[].ctx), h[].fields, expect)
    s[].expect = expect
    s[].is_head = _conn(s[].ctx)[].is_head
    return ok


def _literal_pseudo(p: Int, n: Int) -> Int:
    """The same identifiers as the decoders use for static names, or 0."""
    if _eq(p, n, ":method"):
        return PSEUDO_METHOD
    if _eq(p, n, ":path"):
        return PSEUDO_PATH
    if _eq(p, n, ":scheme"):
        return PSEUDO_SCHEME
    if _eq(p, n, ":authority"):
        return PSEUDO_AUTHORITY
    if _eq(p, n, ":protocol"):
        return PSEUDO_PROTOCOL
    return 0


def build_request_head(sc: ConnPtr, fields: List[Int], mut expect_out: Int, http3: Bool = False) -> Bool:
    """A request's decoded fields (bytes in the context's inbuf, four Ints
    each) as the context's RequestHead, by HTTP/2's rules, which HTTP/3
    shares (RFC 9113 8.2-8.3, RFC 9114 4.2-4.3): pseudo-headers first and
    once each, no connection-specific fields, `te` only as "trailers", one
    content-length (into `expect_out`, -1 if none), an `:authority` and a
    `host` that are a host and perhaps a port, as HTTP/1.1's Host must be
    (`host_valid`). False if malformed.

    `http3`: HTTP/3 makes a rule of what HTTP/2 recommends (RFC 9114 4.3.1):
    a request for an "http" or "https" URI names its origin, in `:authority`
    or in Host; and a `:scheme` that is another is at least a scheme.

    The extended CONNECT (RFC 8441 4, RFC 9220 3): `:protocol` only on a
    CONNECT, which then has `:scheme` and `:path` as a GET does. For
    `websocket` the request is presented as the GET it stands for (RFC 8441
    5: method GET, the path as its target) and `ext_connect` is
    EXT_WEBSOCKET; for another protocol EXT_OTHER (answered 501)."""
    var base = sc[].inbuf.ptr()
    var hd = Pointer(to=sc[].head).unsafe_origin_cast[MutUntrackedOrigin]()
    hd[].reset()
    hd[].ready()
    sc[].ext_connect = 0
    var f = fields.unsafe_ptr()
    var nf = len(fields) // 4
    var method = -1
    var path = -1
    var scheme = -1
    var authority = -1
    var protocol = -1
    var first_regular = nf
    var host = False
    var host_at = -1
    var cookies = 0
    var expect = -1
    for k in range(nf):
        var no = f[unsafe_offset=4 * k]
        var nl = f[unsafe_offset=4 * k + 1]
        var vo = f[unsafe_offset=4 * k + 2]
        var vl = f[unsafe_offset=4 * k + 3]
        if no < 0 or (nl > 0 and _b(base + no) == 0x3A):
            # Static names and literal names share ordering, duplicate
            # and value checks. An indexed method or scheme has a
            # known token or ASCII scheme from the RFC table.
            var kind = no if no < 0 else _literal_pseudo(base + no, nl)
            if first_regular != nf:
                return False  # pseudo-header after a regular field
            # is_token, target_valid and host_valid already require
            # ASCII. Only scheme and protocol need a separate UTF-8 pass.
            if kind == PSEUDO_METHOD or kind == INDEXED_METHOD:
                # A token, as an HTTP/1.1 request line holds (RFC 9110 9.1):
                # whatever forwards this request writes it into one.
                if method >= 0 or (kind != INDEXED_METHOD and not is_token(base + vo, vl)):
                    return False
                method = k
            elif kind == PSEUDO_PATH or kind == INDEXED_PATH:
                if path >= 0 or vl == 0:
                    return False
                path = k
            elif kind == PSEUDO_SCHEME or kind == INDEXED_SCHEME:
                if scheme >= 0 or (kind != INDEXED_SCHEME and not utf8_valid(base + vo, vl)):
                    return False
                scheme = k
            elif kind == PSEUDO_AUTHORITY:
                if authority >= 0 or not host_valid(base + vo, vl):
                    return False
                authority = k
            elif kind == PSEUDO_PROTOCOL:
                if protocol >= 0 or vl == 0 or not utf8_valid(base + vo, vl):
                    return False
                protocol = k
            else:
                return False  # unknown, or a response pseudo-header
            continue
        first_regular = min(first_regular, k)
        if not _valid_field(base, no, nl, vo, vl) or _connection_specific[_eq](base + no, nl):
            return False
        if _eq(base + no, nl, "te"):
            if not eq_ignore_case(base + vo, vl, "trailers"):
                return False
        elif _eq(base + no, nl, "content-length"):
            var v = _decimal(base + vo, vl)
            if v < 0 or (expect >= 0 and v != expect):
                return False
            expect = v
        elif _eq(base + no, nl, "host"):
            # One Host, as HTTP/1.1 takes one (RFC 9112 3.2).
            if host or not host_valid(base + vo, vl):
                return False
            host = True
            host_at = k
        elif _eq(base + no, nl, "cookie"):
            cookies += 1
    if host and authority >= 0:
        # Both: they must name the same host (RFC 9113 8.3.1), or what routes
        # by one and what answers by the other disagree about whose request
        # this is. Compared as hosts are, without regard to case.
        var hl = f[unsafe_offset=4 * host_at + 3]
        if hl != f[unsafe_offset=4 * authority + 3]:
            return False
        var hp = base + f[unsafe_offset=4 * host_at + 2]
        var ap = base + f[unsafe_offset=4 * authority + 2]
        for j in range(hl):
            var x = _b(hp + j)
            var y = _b(ap + j)
            if (x + 32 if 65 <= x <= 90 else x) != (y + 32 if 65 <= y <= 90 else y):
                return False
    if method < 0:
        return False
    var connect = _eq(base + f[unsafe_offset=4 * method + 2], f[unsafe_offset=4 * method + 3], "CONNECT")
    if protocol >= 0 and not connect:
        return False  # :protocol belongs to the extended CONNECT
    if connect and protocol < 0:
        if authority < 0 or scheme >= 0 or path >= 0:
            return False
        path = authority
    elif scheme < 0 or path < 0:
        return False
    else:
        # :path is origin-form or "*" (RFC 9113 8.3.1), with HTTP/1.1's
        # target rules: ASCII, anything else percent-encoded. An extended
        # CONNECT's is checked as a GET's.
        var po = base + f[unsafe_offset=4 * path + 2]
        if _b(po) != 0x2F and _b(po) != 0x2A:
            return False
        var mp = Int("GET".ptr()) if connect else base + f[unsafe_offset=4 * method + 2]
        var mn = 3 if connect else f[unsafe_offset=4 * method + 3]
        if not target_valid(po, f[unsafe_offset=4 * path + 3], mp, mn):
            return False
    if http3 and scheme >= 0:
        # (Here, where what the request named is already known: asked of the
        # head once built, it was a search of the fields for each request.)
        var so = base + f[unsafe_offset=4 * scheme + 2]
        var sn = f[unsafe_offset=4 * scheme + 3]
        if _eq(so, sn, "https") or eq_ignore_case(so, sn, "https") or eq_ignore_case(so, sn, "http"):
            if not host and authority < 0:
                return False
        elif not _is_scheme(so, sn):
            return False
    hd[].method_off = f[unsafe_offset=4 * method + 2]
    hd[].method_len = f[unsafe_offset=4 * method + 3]
    if protocol >= 0:
        if eq_ignore_case(base + f[unsafe_offset=4 * protocol + 2], f[unsafe_offset=4 * protocol + 3], "websocket"):
            sc[].ext_connect = EXT_WEBSOCKET
            hd[].method_off = sc[].inbuf.end
            hd[].method_len = 3
            sc[].inbuf.append_str("GET")
        else:
            sc[].ext_connect = EXT_OTHER
    hd[].query_mark = -1
    hd[].target_off = f[unsafe_offset=4 * path + 2]
    hd[].target_len = f[unsafe_offset=4 * path + 3]
    hd[].content_length = expect
    if not host and authority >= 0:
        # First, where ASGI puts the Host it makes from :authority (and
        # HTTP/1.1 would have it).
        var at = sc[].inbuf.end
        sc[].inbuf.append_str("host")
        var row: Array[Int, 4] = [at, 4, f[unsafe_offset=4 * authority + 2], f[unsafe_offset=4 * authority + 3]]
        hd[].headers.extend(Span(row))
    # A contiguous suffix. Put it after the optional Host in one copy.
    if first_regular < nf:
        hd[].headers.extend(Span(fields)[4 * first_regular : 4 * nf])
    if cookies > 1:
        _join_cookies(sc)
    hd[].head_len = sc[].inbuf.end
    expect_out = expect
    # The buffer may have moved with what was appended ("host", "GET").
    sc[].is_head = is_head_method(sc[].inbuf.ptr() + hd[].method_off, hd[].method_len)
    return True


def _join_cookies(sc: ConnPtr):
    """Browsers split `cookie` into one field per pair for compression;
    join them with "; " (RFC 9113 8.2.3) into the first one."""
    var hd = Pointer(to=sc[].head).unsafe_origin_cast[MutUntrackedOrigin]()
    var first = -1
    var at = sc[].inbuf.end
    var k = 0
    while k < hd[].header_count():
        var base = sc[].inbuf.ptr()
        var no = hd[].headers[4 * k]
        var nl = hd[].headers[4 * k + 1]
        if not _eq(base + no, nl, "cookie"):
            k += 1
            continue
        if first < 0:
            first = k
        else:
            sc[].inbuf.append_str("; ")
        # (The value is bytes of this same buffer: `append` finds them again
        # if making room for them moves the buffer.)
        sc[].inbuf.append(sc[].inbuf.ptr() + hd[].headers[4 * k + 2], hd[].headers[4 * k + 3])
        if k != first:
            # Remove field k (keep the order of the rest).
            for _ in range(4):
                _ = hd[].headers.pop(4 * k)
            continue
        k += 1
    hd[].headers[4 * first + 2] = at
    hd[].headers[4 * first + 3] = sc[].inbuf.end - at


def _discard_block(h: H2Ptr, blk: Int, n: Int) -> Int:
    """Decode a block only for the HPACK state: how many pseudo-header
    fields it had, or -1 if the connection failed."""
    h[].scratch.clear()
    h[].fields.clear()
    var code = h[].dec.decode(_t(h)[], blk, n, h[].scratch, h[].fields, h[].max_head)
    if code == COMPRESSION_ERROR:
        _fail(h, H2_COMPRESSION_ERROR)
        return -1
    if code == LIST_ABUSIVE:
        _fail(h, ENHANCE_YOUR_CALM)
        return -1
    var pseudo = 0
    var base = h[].scratch.ptr()
    for k in range(len(h[].fields) // 4):
        if h[].fields[4 * k + 1] > 0 and _b(base + h[].fields[4 * k]) == 0x3A:
            pseudo += 1
    h[].fields.clear()
    return pseudo


def _header_block(h: H2Ptr, sid: Int, end_stream: Bool, bad_dep: Bool, blk: Int, n: Int):
    var i = _find(h, sid)
    if i >= 0:
        var s = _slot(h, i)
        var pseudo = _discard_block(h, blk, n)
        if pseudo < 0:
            return
        if s[].state != _OPEN:
            if s[].state == _RESPONDING:
                _stream_error(h, i, STREAM_CLOSED)
            return
        # Trailers: decoded for HPACK and dropped. They must end the stream
        # and carry no pseudo-header fields.
        if not end_stream or bad_dep or pseudo > 0:
            _stream_error(h, i, PROTOCOL_ERROR)
            return
        _request_done(h, i)
        return
    if sid <= h[].last_id:
        if _discard_block(h, blk, n) >= 0 and not _was_reset(h, sid):
            _fail(h, STREAM_CLOSED)
        return
    h[].last_id = sid
    if h[].closing != _RUNNING or (h[].goaway_sent and sid > h[].goaway_id):
        _ = _discard_block(h, blk, n)  # after GOAWAY: ignored
        return
    i = _open_slot(h, sid)
    if i < 0:
        if _discard_block(h, blk, n) >= 0:
            _reset_live(h, sid, REFUSED_STREAM)
        return
    var result = _decode_head(h, i, end_stream, bad_dep, blk, n)
    _accept_head(h, i, end_stream, result)


def _decode_head(h: H2Ptr, i: Int, end_stream: Bool, bad_dep: Bool, blk: Int, n: Int) -> Int:
    """Decode once, advancing the HPACK table even for a stream we reject."""
    var s = _slot(h, i)
    var sc = _conn(s[].ctx)
    h[].fields.clear()
    var code = h[].dec.decode[True](_t(h)[], blk, n, sc[].inbuf, h[].fields, h[].max_head)
    if end_stream:
        s[].state = _RESPONDING
        s[].deadline = -1
    if code == COMPRESSION_ERROR or code == LIST_ABUSIVE:
        return code
    if bad_dep or (code == HPACK_OK and not _build_head(h, i)):
        return PROTOCOL_ERROR
    return code


def _accept_head(h: H2Ptr, i: Int, end_stream: Bool, code: Int):
    var s = _slot(h, i)
    var sc = _conn(s[].ctx)
    h[].started += 1
    if code != HPACK_OK:
        if code == PROTOCOL_ERROR:
            _stream_error(h, i, PROTOCOL_ERROR)
        elif code == LIST_TOO_LARGE:
            _simple(h, i, 431)
        else:
            _release(h, i)
            _fail(h, H2_COMPRESSION_ERROR if code == COMPRESSION_ERROR else ENHANCE_YOUR_CALM)
        return
    if sc[].ext_connect == EXT_OTHER:
        _simple(h, i, 501)  # an extended CONNECT for a protocol we don't speak (RFC 9220 3)
        return
    if h[].max_requests > 0 and h[].started >= h[].max_requests:
        _drain(h)  # this one is answered; GOAWAY tells the peer to stop
    if end_stream and s[].expect > 0:
        _stream_error(h, i, PROTOCOL_ERROR)  # content-length without the body
        return
    _resolve_endpoint(s[].ctx)
    # A complete request for a shared body can go straight through
    # dispatch. Keep the task for middleware and requests still arriving.
    if sc[].endpoint.is_task() and not (end_stream and sc[].endpoint._shared and not sc[].head_hook):
        _start_task(h, i, end_stream)
        return
    if end_stream or sc[].ext_connect == EXT_WEBSOCKET:
        # A WebSocket's request has no body before its answer: a
        # synchronous handler, which can't accept, answers at once.
        _dispatch(h, i)
    elif s[].expect > h[].max_body:
        _simple(h, i, 413)


def _start_task(h: H2Ptr, i: Int, end_stream: Bool):
    """Start an async handler for a stream whose HEADERS are in."""
    var s = _slot(h, i)
    var sc = _conn(s[].ctx)
    sc[].body_streamed = True
    sc[].body_done = end_stream
    sc[].body_len = 0
    sc[].chunk_len = 0
    fresh_response(sc)
    sc[].keep_alive = True
    # DATA is appended behind the head while the handler may hold views of
    # it: room for a whole window keeps the buffer from moving. Not for a
    # request without a body (a GET): the room (128 KiB once doubled) put
    # the context past _POOL_BUF_MAX, so it was freed, not pooled, and
    # every such request built a new one (bench/alloc_census.py).
    if not end_stream:
        sc[].inbuf.reserve(DEFAULT_WINDOW + 1024)
    s[].task = True
    s[].deadline = -1
    s[].producing = True
    sc[].wait_since = -1
    sc[].body_start = _now(h)
    sc[].stream_task = sc[].endpoint._spawn(_req(s[].ctx), _res(s[].ctx))


def _request_done(h: H2Ptr, i: Int):
    """The request's END_STREAM arrived."""
    var s = _slot(h, i)
    s[].state = _RESPONDING
    if s[].ws_closing:
        _close_slot(h, i)  # the client ended its side: the WebSocket is over
        return
    if s[].task:
        if s[].expect >= 0 and s[].body != s[].expect:
            _stream_error(h, i, PROTOCOL_ERROR)
            return
        _conn(s[].ctx)[].body_done = True
        _wake_waiter(h, s)
        return
    if s[].head_sent:
        return  # answered already (an early error response)
    s[].deadline = -1
    if s[].expect >= 0 and s[].body != s[].expect:
        _stream_error(h, i, PROTOCOL_ERROR)
        return
    _dispatch(h, i)


def _grant(h: H2Ptr, i: Int):
    """Reopen a stream's receive window once half of it is used, while its
    body is within max_body. Past the connection's body budget only the
    oldest unfinished request gets more: it can always complete and free
    its bytes, so concurrent uploads queue instead of stalling each other
    (memory: the budget, one max_body, a window per stream)."""
    var s = _slot(h, i)
    # Half used means a window at half or below: 65535 - 32768 is 32767,
    # which is DEFAULT_WINDOW // 2 (with >= here, a client that had sent
    # exactly 32768 and was waiting on the connection's window got nothing
    # more, and waited for the body timeout).
    if s[].recv_window > DEFAULT_WINDOW // 2 or s[].body >= h[].max_body:
        return
    if h[].body_bytes >= h[].budget and s[].id != _oldest_receiving(h):
        h[].starved = True
        return
    var inc = DEFAULT_WINDOW - s[].recv_window
    _window_update(h, s[].id, inc)
    s[].recv_window += inc


def _oldest_receiving(h: H2Ptr) -> Int:
    var oldest = 0
    for k in range(len(h[].active)):
        var s = _slot(h, h[].active[k])
        if s[].state == _OPEN and not s[].head_sent and not s[].task and (oldest == 0 or s[].id < oldest):
            oldest = s[].id
    return oldest


def _regrant(h: H2Ptr):
    """Give windows held back by the budget, once bodies were released or
    the oldest request changed."""
    h[].starved = False
    for k in range(len(h[].active)):
        var i = h[].active[k]
        var s = _slot(h, i)
        if s[].state == _OPEN and not s[].head_sent and not s[].task:
            _grant(h, i)


# --------------------------------------------------------------------------
# Responses
# --------------------------------------------------------------------------


def _dispatch(h: H2Ptr, i: Int):
    var s = _slot(h, i)
    var sc = _conn(s[].ctx)
    var cx = _ctx(sc[].ctx)
    fresh_response(sc)
    sc[].streaming = False
    sc[].streamer = _no_stream
    sc[].keep_alive = True
    sc[].body_len = s[].body
    sc[].endpoint._call(_req(s[].ctx), _res(s[].ctx))
    cx[].requests += 1
    if sc[].resp_overflow or (not sc[].streaming and _declared_mismatch(sc, s[].file_left)):
        _drop_file(s)
        h[].body_bytes -= s[].body
        s[].body = 0
        _simple(h, i, 500)
        return
    h[].body_bytes -= s[].body  # read by now (the bytes stay until the stream ends)
    s[].body = 0
    if not sc[].keep_alive:
        _drain(h)  # Response.close_connection: finish what's in flight, then close
    _respond(h, i)


def _simple(h: H2Ptr, i: Int, code: Int):
    """An error response from the server itself (408, 413, 431)."""
    var sc = _conn(_slot(h, i)[].ctx)
    sc[].status = code
    sc[].streaming = False
    sc[].resp_headers.clear()
    sc[].resp_trailers.clear()
    sc[].resp_headers.append_str("Content-Type: text/plain\r\n")
    sc[].resp_body.clear()
    sc[].resp_body.append_int(code)
    sc[].resp_body.append_byte(UInt8(ord(" ")))
    sc[].resp_body.append_str(reason_phrase(code))
    sc[].resp_body.append_str("\n")
    _respond(h, i)


def _respond(h: H2Ptr, i: Int):
    """Send the response's HEADERS; its body follows through _schedule."""
    var s = _slot(h, i)
    var sc = _conn(s[].ctx)
    ws_unaccepted(sc)
    compress_buffered(sc)
    var code = sc[].status
    var bodyless = code == 204 or code == 304
    var streaming = sc[].streaming and not bodyless and not s[].is_head
    # A response with trailers ends where its stream does, as over HTTP/1.1 it
    # ends with its chunks: no content-length (gRPC's replies, for one).
    var trailing = sc[].resp_trailers.readable() > 0
    var size = sc[].resp_body.readable() + s[].file_left
    var length = -1 if sc[].streaming or bodyless or trailing else size
    if s[].is_head and not bodyless and not trailing and sc[].declared_len >= 0:
        length = sc[].declared_len  # what a GET would send
    var end = bodyless or s[].is_head or (not streaming and size == 0)
    var trailers = _has_trailers(s, sc) and not bodyless
    if not bodyless and not s[].is_head:
        sc[].resp_bytes = size
    _send_headers(h, s[].id, sc, code, length, end and not trailers)
    s[].head_sent = True
    s[].deadline = -1
    if end:
        if trailers:
            _send_trailers(h, s[].id, sc)
        sc[].resp_body.clear()
        _close_slot(h, i)
        return
    s[].end_pending = not streaming
    if streaming and not s[].task:
        sc[].stream_task = start_producer(sc)
        s[].producing = True


def _send_headers(h: H2Ptr, sid: Int, sc: ConnPtr, code: Int, length: Int, end: Bool):
    if sc[].head_hook:
        app_head(sc)
    sc[].head_made = True
    var t = _t(h)
    var hb = _out(h)
    var start = _begin_block(hb[], sid, end)
    var enc = Pointer(to=h[].enc).unsafe_origin_cast[MutUntrackedOrigin]()
    var cx = _ctx(sc[].ctx)
    cx[].date.update(exec_at(h[].ex)[].now())
    var nf = sc[].resp_headers.readable()
    enc[].begin_block(hb[])
    var num = Pointer(to=h[].num).unsafe_origin_cast[MutUntrackedOrigin]()
    if code == 200 or code == 204 or code == 206 or code == 304 or code == 400 or code == 404 or code == 500:
        encode_status(hb[], t[], code)  # a static entry: one byte
    else:
        num[].clear()
        num[].append_int(code)
        enc[].field(hb[], t[], Int(":status".ptr()), 7, num[].read_ptr(), num[].readable(), 8)
    if cx[].date.enabled:
        # The cached line is "Date: <29 characters>\r\n".
        enc[].field(hb[], t[], Int("date".ptr()), 4, cx[].date.line.read_ptr() + 6, cx[].date.line.readable() - 8, 33)
    if length >= 0:
        num[].clear()
        num[].append_int(length)
        enc[].field(hb[], t[], Int("content-length".ptr()), 14, num[].read_ptr(), num[].readable(), 28)
    if not h[].alt_svc_sent:
        h[].alt_svc_sent = True
        if alt_svc_due(cx[].alt_svc, sc[].resp_headers):
            # "Alt-Svc: <value>\r\n": the value, as a field.
            enc[].field(hb[], t[], Int("alt-svc".ptr()), 7, cx[].alt_svc.read_ptr() + 9, cx[].alt_svc.readable() - 11)
    _encode_fields(h, sc[].resp_headers.read_ptr(), nf)
    _finish_block(hb[], start, sid, h[].peer_max_frame)


def _has_trailers(s: SlotPtr, sc: ConnPtr) -> Bool:
    return sc[].resp_trailers.readable() > 0 and not s[].is_head


def _send_trailers(h: H2Ptr, sid: Int, sc: ConnPtr):
    """The response's trailers (`Response.trailer`): a HEADERS block that
    ends the stream."""
    var hb = _out(h)
    var start = _begin_block(hb[], sid, True)
    var enc = Pointer(to=h[].enc).unsafe_origin_cast[MutUntrackedOrigin]()
    enc[].begin_block(hb[])
    _encode_fields(h, sc[].resp_trailers.read_ptr(), sc[].resp_trailers.readable())
    _finish_block(hb[], start, sid, h[].peer_max_frame)


def _encode_fields(h: H2Ptr, start: Int, n: Int):
    """Fields as Response.header (or `trailer`) wrote them, "name: value\r\n"
    (already free of CR, LF and NUL), into the block being built."""
    var t = _t(h)
    var hb = _out(h)
    var enc = Pointer(to=h[].enc).unsafe_origin_cast[MutUntrackedOrigin]()
    var fields = ResponseFields(start, n)
    while fields.next():
        if fields.name_len > 0 and not _connection_specific(fields.name, fields.name_len):
            enc[].field(hb[], t[], fields.name, fields.name_len, fields.value, fields.value_len)


@always_inline
def _begin_block(mut out: ByteBuf, sid: Int, end: Bool) -> Int:
    """Encode straight into the output queue. Remember an offset from
    the unread bytes so compaction and growth leave it valid."""
    var at = out.readable()
    var flags = FLAG_END_HEADERS | (FLAG_END_STREAM if end else 0)
    append_frame_header(out, 0, HEADERS, flags, sid)
    return at


@always_inline
def _finish_block(mut out: ByteBuf, at: Int, sid: Int, limit: Int):
    var total = out.readable() - at - FRAME_HEADER
    var first = out.unsafe_tail().unsafe_offset(-total - FRAME_HEADER)
    if total <= limit:
        _put_length(first, total)
    else:
        _put_length(first, limit)
        first[unsafe_offset=4] &= UInt8(FLAG_END_STREAM)
        _split_block(out, total, sid, limit)


@no_inline
def _split_block(mut out: ByteBuf, total: Int, sid: Int, limit: Int):
    """Make room for CONTINUATION headers. Move each subsequent
    fragment once, last first so its source is still intact."""
    var last = (total - 1) // limit
    out.reserve(last * FRAME_HEADER)
    # One allocation with overlapping byte ranges, as in ByteBuf.compact.
    var data = out.write_ptr() - total
    for i in range(last, 0, -1):
        var off = i * limit
        var n = min(total - off, limit)
        var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=data + off + i * FRAME_HEADER)
        var src = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=data + off)
        unsafe_memmove(dest=dst, src=src, count=n)
        var flags = FLAG_END_HEADERS if i == last else 0
        _put_header(dst.unsafe_offset(-FRAME_HEADER), n, CONTINUATION, flags, sid)
    out.commit(last * FRAME_HEADER)


# --------------------------------------------------------------------------
# Frames
# --------------------------------------------------------------------------


def _on_frame(h: H2Ptr, p: Int, n: Int, kind: Int, flags: Int, sid: Int):
    if h[].hb_stream != 0 and kind != CONTINUATION:
        _fail(h, PROTOCOL_ERROR)  # a header block must be contiguous
        return
    if not h[].settings_seen:
        if kind != SETTINGS or (flags & FLAG_ACK) != 0:
            _fail(h, PROTOCOL_ERROR)  # the preface ends with SETTINGS
            return
        h[].settings_seen = True
    if kind == DATA:
        _on_data(h, p, n, flags, sid)
    elif kind == HEADERS:
        _on_headers(h, p, n, flags, sid)
    elif kind == CONTINUATION:
        _on_continuation(h, p, n, flags, sid)
    elif kind == SETTINGS:
        _on_settings(h, p, n, flags, sid)
    elif kind == WINDOW_UPDATE:
        _on_window_update(h, p, n, sid)
    elif kind == RST_STREAM:
        _on_rst(h, n, sid)
    elif kind == PING:
        _on_ping(h, p, n, flags, sid)
    elif kind == PRIORITY:
        _on_priority(h, p, n, sid)
    elif kind == GOAWAY:
        _on_goaway(h, p, n, sid)
    elif kind == PUSH_PROMISE:
        _fail(h, PROTOCOL_ERROR)  # clients can't push
    # Other types are extensions: ignored.


def _on_data(h: H2Ptr, p: Int, n: Int, flags: Int, sid: Int):
    if sid == 0:
        _fail(h, PROTOCOL_ERROR)
        return
    var data = p
    var length = n
    if flags & FLAG_PADDED:
        if n < 1:
            _fail(h, FRAME_SIZE_ERROR)
            return
        var pad = _b(p)
        if pad >= n:
            _fail(h, PROTOCOL_ERROR)
            return
        data = p + 1
        length = n - 1 - pad
    var i = _find(h, sid)
    if i < 0 and sid > h[].last_id:
        _fail(h, PROTOCOL_ERROR)  # idle stream
        return
    # The connection window counts every DATA frame, padding included.
    if n > h[].recv_window:
        _fail(h, FLOW_CONTROL_ERROR)
        return
    h[].recv_window -= n
    h[].recv_used += n
    if h[].recv_used >= _CONN_WINDOW // 2:
        _window_update(h, 0, h[].recv_used)
        h[].recv_window += h[].recv_used
        h[].recv_used = 0
    if i < 0:
        if h[].goaway_sent and sid > h[].goaway_id:
            return  # a stream after our GOAWAY: counted above, else ignored (RFC 9113 6.8)
        if not _was_reset(h, sid) and _spend(h, False):
            _rst(h, sid, STREAM_CLOSED)
        return
    var s = _slot(h, i)
    if s[].state != _OPEN:
        if s[].state == _RESPONDING:
            _stream_error(h, i, STREAM_CLOSED)  # half-closed (remote)
        return
    if n > s[].recv_window:
        _stream_error(h, i, FLOW_CONTROL_ERROR)
        return
    s[].recv_window -= n
    var end = (flags & FLAG_END_STREAM) != 0
    if length == 0 and not end and not _spend(h, False):
        return
    if s[].ws_closing:
        _ws_closing_data(h, i, data, length, end)
        return
    if s[].head_sent and not s[].task:
        # Answered early (413, 408): the rest of the body is dropped.
        if end:
            s[].state = _RESPONDING
        return
    var total = s[].body + length
    if s[].expect >= 0 and total > s[].expect:
        _stream_error(h, i, PROTOCOL_ERROR)
        return
    if not s[].task and total > h[].max_body:
        _simple(h, i, 413)
        return
    _conn(s[].ctx)[].inbuf.append(data, length)
    s[].body = total
    if s[].task:
        if end:
            _request_done(h, i)
        else:
            _wake_waiter(h, s)  # a handler waiting in Request.read
        return
    h[].body_bytes += length
    if end:
        _request_done(h, i)
    else:
        _grant(h, i)


def _on_headers(h: H2Ptr, p: Int, n: Int, flags: Int, sid: Int):
    if sid == 0 or sid % 2 == 0:
        _fail(h, PROTOCOL_ERROR)  # clients use odd stream identifiers
        return
    var off = 0
    var pad = 0
    if flags & FLAG_PADDED:
        if n < 1:
            _fail(h, FRAME_SIZE_ERROR)
            return
        pad = _b(p)
        off = 1
    var bad_dep = False
    if flags & FLAG_PRIORITY:
        if n < off + 5:
            _fail(h, FRAME_SIZE_ERROR)
            return
        bad_dep = (u32(p + off) & 0x7FFFFFFF) == sid
        off += 5
    if pad > n - off:
        _fail(h, PROTOCOL_ERROR)
        return
    var length = n - off - pad
    if flags & FLAG_END_HEADERS:
        _header_block(h, sid, (flags & FLAG_END_STREAM) != 0, bad_dep, p + off, length)
        return
    h[].hblock.clear()
    h[].hblock.append(p + off, length)
    h[].hb_stream = sid
    h[].hb_flags = flags
    h[].hb_frames = 0
    h[].hb_bad_dep = bad_dep


def _on_continuation(h: H2Ptr, p: Int, n: Int, flags: Int, sid: Int):
    if h[].hb_stream == 0 or sid != h[].hb_stream:
        _fail(h, PROTOCOL_ERROR)
        return
    h[].hb_frames += 1
    if h[].hblock.readable() + n > 2 * h[].max_head + DEFAULT_MAX_FRAME or h[].hb_frames > _MAX_CONTINUATIONS:
        _fail(h, ENHANCE_YOUR_CALM)  # CONTINUATION flood
        return
    h[].hblock.append(p, n)
    if flags & FLAG_END_HEADERS:
        h[].hb_stream = 0
        _header_block(
            h, sid, (h[].hb_flags & FLAG_END_STREAM) != 0, h[].hb_bad_dep, h[].hblock.read_ptr(), h[].hblock.readable()
        )


def _on_settings(h: H2Ptr, p: Int, n: Int, flags: Int, sid: Int):
    if sid != 0:
        _fail(h, PROTOCOL_ERROR)
        return
    if flags & FLAG_ACK:
        if n != 0:
            _fail(h, FRAME_SIZE_ERROR)
        return
    if n % 6 != 0:
        _fail(h, FRAME_SIZE_ERROR)
        return
    if not _spend(h, False):
        return
    var k = 0
    while k < n:
        var id = _b(p + k) << 8 | _b(p + k + 1)
        var value = u32(p + k + 2)
        k += 6
        if id == SETTINGS_HEADER_TABLE_SIZE:
            if value != h[].peer_table:
                h[].peer_table = value
                h[].enc.set_peer_limit(value)
        elif id == SETTINGS_ENABLE_PUSH or id == SETTINGS_ENABLE_CONNECT_PROTOCOL:
            if value > 1:
                _fail(h, PROTOCOL_ERROR)  # 0 or 1 (RFC 9113 6.5.2, RFC 8441 3)
                return
        elif id == SETTINGS_INITIAL_WINDOW_SIZE:
            if value > MAX_WINDOW:
                _fail(h, FLOW_CONTROL_ERROR)
                return
            var delta = value - h[].peer_window
            h[].peer_window = value
            for j in range(len(h[].active)):
                var s = _slot(h, h[].active[j])
                if s[].state == _OPEN or s[].state == _RESPONDING:
                    s[].send_window += delta
                    if s[].send_window > MAX_WINDOW:
                        _fail(h, FLOW_CONTROL_ERROR)
                        return
        elif id == SETTINGS_MAX_FRAME_SIZE:
            if value < DEFAULT_MAX_FRAME or value > 16777215:
                _fail(h, PROTOCOL_ERROR)
                return
            h[].peer_max_frame = value
        # SETTINGS_MAX_CONCURRENT_STREAMS (we start none),
        # SETTINGS_MAX_HEADER_LIST_SIZE (advisory) and unknown ids: ignored.
    append_frame_header(_out(h)[], 0, SETTINGS, FLAG_ACK, 0)


def _on_window_update(h: H2Ptr, p: Int, n: Int, sid: Int):
    if n != 4:
        _fail(h, FRAME_SIZE_ERROR)
        return
    var inc = u32(p) & 0x7FFFFFFF
    if sid == 0:
        if inc == 0:
            _fail(h, PROTOCOL_ERROR)
            return
        h[].send_window += inc
        if h[].send_window > MAX_WINDOW:
            _fail(h, FLOW_CONTROL_ERROR)
        return
    var i = _find(h, sid)
    if i < 0:
        if sid > h[].last_id:
            _fail(h, PROTOCOL_ERROR)  # idle stream
        return
    var s = _slot(h, i)
    if s[].state == _ZOMBIE:
        return
    if inc == 0:
        _stream_error(h, i, PROTOCOL_ERROR)
        return
    s[].send_window += inc
    if s[].send_window > MAX_WINDOW:
        _stream_error(h, i, FLOW_CONTROL_ERROR)


def _on_rst(h: H2Ptr, n: Int, sid: Int):
    if sid == 0:
        _fail(h, PROTOCOL_ERROR)
        return
    if n != 4:
        _fail(h, FRAME_SIZE_ERROR)
        return
    var i = _find(h, sid)
    if i < 0:
        if sid > h[].last_id:
            _fail(h, PROTOCOL_ERROR)  # idle stream
        return
    if _slot(h, i)[].state == _ZOMBIE:
        return
    # A reset of a stream we're still working on: rate limited (Rapid Reset).
    if not _spend(h, True):
        return
    _abort(h, i, -1)


def _on_ping(h: H2Ptr, p: Int, n: Int, flags: Int, sid: Int):
    if sid != 0:
        _fail(h, PROTOCOL_ERROR)
        return
    if n != 8:
        _fail(h, FRAME_SIZE_ERROR)
        return
    if flags & FLAG_ACK:
        return
    if not _spend(h, False):
        return
    var out = _out(h)
    append_frame_header(out[], 8, PING, FLAG_ACK, 0)
    out[].append(p, 8)


def _on_priority(h: H2Ptr, p: Int, n: Int, sid: Int):
    if sid == 0:
        _fail(h, PROTOCOL_ERROR)
        return
    var code = -1
    if n != 5:
        code = FRAME_SIZE_ERROR
    elif (u32(p) & 0x7FFFFFFF) == sid:
        code = PROTOCOL_ERROR  # depends on itself
    if not _spend(h, False) or code < 0:
        return
    var i = _find(h, sid)
    if i >= 0:
        _stream_error(h, i, code)
    else:
        _reset_live(h, sid, code)


def _on_goaway(h: H2Ptr, p: Int, n: Int, sid: Int):
    if sid != 0:
        _fail(h, PROTOCOL_ERROR)
        return
    if n < 8:
        _fail(h, FRAME_SIZE_ERROR)
        return
    if u32(p + 4) == NO_ERROR:
        _drain(h)  # the peer starts no more streams: finish ours
    else:
        _abort_all(h)  # the peer saw an error: it's closing
        h[].closing = _ABORTING


def _prepare_requests(h: H2Ptr, p: Int, avail: Int) -> Int:
    """Decode consecutive single-frame requests together while the HPACK
    decoder and parser are hot. Leave padding, priorities, continuations,
    trailers and refusals to the general frame reader. Return bytes taken."""
    if h[].hb_stream != 0 or not h[].settings_seen or h[].closing != _RUNNING or h[].goaway_sent:
        return 0
    var sid = h[].last_id
    var pos = 0
    while avail - pos >= FRAME_HEADER:
        var at = p + pos
        var n = frame_length(at)
        if n > DEFAULT_MAX_FRAME or n > avail - pos - FRAME_HEADER or frame_type(at) != HEADERS:
            break
        var flags = frame_flags(at)
        comptime both = FLAG_END_HEADERS | FLAG_END_STREAM
        if (flags & (both | FLAG_PADDED | FLAG_PRIORITY)) != both:
            break
        var stream = frame_stream(at)
        if stream <= sid or (stream & 1) == 0:
            break
        var i = _open_slot(h, stream)
        if i < 0:
            break
        sid = stream
        pos += FRAME_HEADER + n
        h[].prepared += 1
        h[].last_code = _decode_head(h, i, True, False, at + FRAME_HEADER, n)
        if h[].last_code != HPACK_OK:
            break
    return pos


def _run_prepared(h: H2Ptr):
    """Admit streams in order. A handler can close the connection, and
    a large response can pause dispatch until the next write. The slots
    hold no task or deadline before admission and remain the last active
    ones even if completed streams ahead of them are swept."""
    while h[].prepared > 0 and h[].closing != _ABORTING and _pending(h) < _OUT_HIGH:
        var i = h[].active[len(h[].active) - h[].prepared]
        h[].prepared -= 1
        var code = h[].last_code if h[].prepared == 0 else HPACK_OK
        h[].last_id = _slot(h, i)[].id
        if h[].closing == _RUNNING:
            _accept_head(h, i, True, code)
        else:
            _release(h, i)
            if code == COMPRESSION_ERROR or code == LIST_ABUSIVE:
                _fail(h, H2_COMPRESSION_ERROR if code == COMPRESSION_ERROR else ENHANCE_YOUR_CALM)


def _frames(h: H2Ptr) -> Bool:
    """Handle the complete frames in the input buffer (while output isn't
    congested). True if any were."""
    var c = _c(h)
    var progress = False
    if not h[].preface_done:
        var avail = c[].inbuf.readable()
        var q = Int(PREFACE.ptr())
        for k in range(min(avail, PREFACE_LEN)):
            if _b(c[].inbuf.read_ptr() + k) != _b(q + k):
                _fail(h, PROTOCOL_ERROR)
                return True
        if avail < PREFACE_LEN:
            return False
        c[].inbuf.consume(PREFACE_LEN)
        h[].preface_done = True
        progress = True
    while h[].closing != _ABORTING and _pending(h) < _OUT_HIGH:
        if h[].prepared > 0:
            _run_prepared(h)
            progress = True
            continue
        var avail = c[].inbuf.readable()
        if avail < FRAME_HEADER:
            break
        var p = c[].inbuf.read_ptr()
        var n = frame_length(p)
        if n > DEFAULT_MAX_FRAME:
            _fail(h, FRAME_SIZE_ERROR)  # we never raise SETTINGS_MAX_FRAME_SIZE
            break
        if avail < FRAME_HEADER + n:
            break
        var kind = frame_type(p)
        var used = _prepare_requests(h, p, avail) if kind == HEADERS else 0
        if used == 0:
            _on_frame(h, p + FRAME_HEADER, n, kind, frame_flags(p), frame_stream(p))
            used = FRAME_HEADER + n
        c[].inbuf.consume(used)
        progress = True
    return progress


def _frame_ready(h: H2Ptr) -> Bool:
    var c = _c(h)
    var avail = c[].inbuf.readable()
    if not h[].preface_done:
        return avail >= PREFACE_LEN
    return avail >= FRAME_HEADER and avail >= FRAME_HEADER + frame_length(c[].inbuf.read_ptr())


@always_inline
def _can_read(h: H2Ptr) -> Bool:
    return h[].closing != _ABORTING and not h[].peer_eof and _pending(h) < _OUT_HIGH


def _recv(h: H2Ptr) -> Int:
    var c = _c(h)
    # Room for what the transport has in hand, when it can say (io_uring): a frame's
    # worth reserved behind part of a frame doubled every busy connection's buffer to
    # 32 KiB for the few hundred bytes a batch of requests is.
    var room = FRAME_HEADER + DEFAULT_MAX_FRAME
    var queued = conn_tx(c)[].queued(c[].src, c[].gen, c[].tx_state)
    if queued >= 0:
        room = min(room, max(queued, 512))  # never 0: a read of 0 is the end
    c[].inbuf.reserve(room)
    var n = conn_tx(c)[].recv(c[].src, c[].gen, c[].tx_state, c[].inbuf.write_ptr(), c[].inbuf.writable())
    if n > 0:
        c[].inbuf.commit(n)
    return n


@always_inline
def _pending(h: H2Ptr) -> Int:
    """Output not yet written: `out`'s and `ext`'s."""
    return _c(h)[].out.readable() + h[].ext_bytes


def _ext_add(h: H2Ptr, addr: Int, n: Int, block: Int):
    """A DATA payload of `n` bytes at `addr` (in `block`, retained) goes
    after what's in `out` now, from where it is."""
    shared_retain(block)
    h[].ext.append(_Payload(h[].out_gone + _c(h)[].out.readable(), addr, n, block))
    h[].ext_bytes += n


def _ext_clear(h: H2Ptr):
    var k = h[].ext_head
    while k < len(h[].ext):
        shared_release(h[].ext[k].block)
        k += 1
    h[].ext.clear()
    h[].ext_head = 0
    h[].ext_off = 0
    h[].ext_bytes = 0


comptime _MAX_PIECES = 32
"""Pieces in one record at most (`_flush_pieces`)."""


@always_inline
def _piece(h: H2Ptr, addr: Int, n: Int):
    var pair: Array[Int, 2] = [addr, n]
    h[].pieces.extend(Span(pair))


@always_inline
def _gather_record(h: H2Ptr, room: Int, mut used: Int, mut k: Int, mut eo: Int) -> Int:
    """List one record's pieces, up to `room` bytes, in output order: `out`'s
    bytes up to the next payload, then the payload. Its length; `used` of
    `out`'s bytes went in, and the payloads up to `k`, plus `eo` of that one."""
    var c = _c(h)
    var total = 0
    var avail = c[].out.readable()
    while total < room and len(h[].pieces) < 2 * _MAX_PIECES:
        var before: Int
        if k < len(h[].ext):
            before = h[].ext[k].at - (h[].out_gone + used)
        else:
            before = avail - used
            if before == 0:
                break
        if before > 0:
            var take = min(before, room - total)
            _piece(h, c[].out.read_ptr() + used, take)
            used += take
            total += take
            continue
        var left = h[].ext[k].n - eo
        var take = min(left, room - total)
        _piece(h, h[].ext[k].addr + eo, take)
        total += take
        if take == left:
            k += 1
            eo = 0
        else:
            eo += take
    return total


@always_inline
def _record_taken(h: H2Ptr, used: Int, k: Int, eo: Int, total: Int):
    """The transport has the record: what went into it is gone."""
    var c = _c(h)
    c[].out.consume(used)
    h[].out_gone += used
    # Everything in the record outside `out` came from file blocks,
    # including partial chunks on either end.
    h[].ext_bytes -= total - used
    for j in range(h[].ext_head, k):
        shared_release(h[].ext[j].block)
    h[].ext_head = k
    h[].ext_off = eo
    h[].sent += total
    h[].write_since = -1


def _flush_pieces(h: H2Ptr) -> Int:
    """Over TLS, while `ext` has payloads to go: records of up to a
    record's room each, sealed from `out`'s bytes and the payloads
    together in output order (frame headers and all), so a cached file's
    bytes are encrypted straight from it. 1 once `ext` is empty (what's
    left in `out` then goes as usual), WANT_READ/WANT_WRITE, or an error."""
    var c = _c(h)
    var tx = conn_tx(c)
    var room = tx[].record_room(c[].tx_state)
    while h[].ext_head < len(h[].ext):
        h[].pieces.clear()
        var used = 0
        var k = h[].ext_head
        var eo = h[].ext_off
        var total = _gather_record(h, room, used, k, eo)
        var r = tx[].send_pieces(c[].src, c[].gen, c[].tx_state, Int(h[].pieces.unsafe_ptr()), len(h[].pieces) // 2, total)
        if r < 0:
            _written(h)
            return r
        _record_taken(h, used, k, eo, total)
    h[].ext.clear()
    h[].ext_head = 0
    h[].ext_off = 0
    return 1


def _flush(h: H2Ptr) -> Int:
    """Send the output buffer: 1 when it's empty, WANT_READ/WANT_WRITE, or
    an error code."""
    var c = _c(h)
    if h[].ext_bytes > 0:
        conn_tx(c)[].expect(c[].src, c[].gen, c[].tx_state, c[].out.readable() + h[].ext_bytes)
        var r = _flush_pieces(h)
        if r != 1:
            return r
    h[].out_batch = c[].out.readable()
    if c[].tls != 0 and h[].out_batch > 16384:
        conn_tx(c)[].expect(c[].src, c[].gen, c[].tx_state, h[].out_batch)  # several records
    while c[].out.readable() > 0:
        var n = conn_send(c, c[].out)
        if n < 0:
            _written(h)
            return n
        h[].out_gone += n
        h[].sent += n
        h[].write_since = -1
    _written(h)
    _ready_output(h)
    return 1


def _lost(h: H2Ptr):
    """The transport failed (or the peer stopped reading): no more I/O."""
    _c(h)[].out.clear()
    _ext_clear(h)
    _unflushed(h)
    h[].lost = True
    _abort_all(h)
    h[].closing = _ABORTING


def _on_eof(h: H2Ptr):
    """The peer closed its side of the connection (an HTTP/2 client says
    it's done with GOAWAY, not by half-closing): it left. Requests still
    arriving can't complete, and handlers still working are cancelled, as
    for a reset; responses already made still go out, then the connection
    closes."""
    h[].peer_eof = True
    for k in range(len(h[].active)):
        var i = h[].active[k]
        var s = _slot(h, i)
        if s[].state == _OPEN and (not s[].head_sent or s[].task):
            _abort(h, i, CANCEL)
        elif s[].state == _RESPONDING and s[].producing:
            _abort(h, i, -1)
    _drain(h)


# --------------------------------------------------------------------------
# Producers and DATA
# --------------------------------------------------------------------------


def _reap(h: H2Ptr) -> Bool:
    """Collect producers that returned. True if any did."""
    var progress = False
    for k in range(len(h[].active)):
        var i = h[].active[k]
        var s = _slot(h, i)
        if not s[].producing:
            continue
        var sc = _conn(s[].ctx)
        if not raw_done(sc[].stream_task):
            continue
        var ok = _stream_result(sc[].stream_task) or sc[].settled
        raw_release[Int](sc[].stream_task)
        sc[].stream_task = RawTask(0, 0)
        s[].producing = False
        s[].waiter_rec = 0
        s[].tx_rec = 0
        progress = True
        if s[].task:
            _count_request(sc)
        if s[].state == _ZOMBIE:
            _release(h, i)
        elif s[].task and not s[].head_sent:
            # An async handler that never sent: its response, buffered.
            if sc[].aborted:
                _abort(h, i, INTERNAL_ERROR)  # abandoned (`Response.abort`)
            elif not ok or sc[].resp_overflow or _declared_mismatch(sc):
                _simple(h, i, 500)
            else:
                sc[].streaming = sc[].stream_quiet
                _respond(h, i)
        elif sc[].ws != 0:
            # A WebSocket's handler returned: our close (if none went out),
            # then END_STREAM, and the client's close is awaited (`_close_slot`).
            ws_end(s[].ctx, ok)
            s[].end_pending = True
        elif ok and s[].task and sc[].declared_len >= 0 and sc[].resp_bytes != sc[].declared_len:
            _abort(h, i, INTERNAL_ERROR)  # fewer bytes than declared
        elif ok:
            if sc[].zstream:
                # A gzip-coded stream's last block and trailer, as its last DATA.
                var size = 0
                var end = stream_end(sc, size)
                sc[].resp_body.append(end, size)
                sc[].resp_bytes += size
                sc[].zstream = False
            s[].end_pending = True
        else:
            _abort(h, i, INTERNAL_ERROR)
    return progress


@always_inline
def _ends_stream(s: SlotPtr, sc: ConnPtr, m: Int, pending: Int) -> Bool:
    """Whether `m` of a file body's `pending` bytes are all the stream has left."""
    return s[].end_pending and m == pending and sc[].resp_body.readable() == 0


@always_inline
def _data_flags(s: SlotPtr, sc: ConnPtr, last: Bool) -> Int:
    return FLAG_END_STREAM if last and not _has_trailers(s, sc) else 0


@always_inline
def _file_frame(h: H2Ptr, s: SlotPtr, sc: ConnPtr, buf: Pointer[ByteBuf, MutUntrackedOrigin], var m: Int, pending: Int) -> Int:
    """A DATA frame of up to `m` bytes of a file body: the bytes it took, or
    0 or less when the file ended early or failed."""
    if s[].mem_block != 0 and _c(h)[].tls != 0 and m >= _EXT_MIN:
        # Over TLS: the header here, the payload left where it is
        # (`ext`), sealed straight from the cached file at `_flush`.
        append_frame_header(buf[], m, DATA, _data_flags(s, sc, _ends_stream(s, sc, m, pending)), s[].id)
        _ext_add(h, shared_bytes(s[].mem_block) + s[].file_off, m, s[].mem_block)
    else:
        # Read the frame's payload straight into the output, after
        # room for its header, then write the header for what came.
        buf[].reserve(9 + m)
        if s[].mem_block != 0:
            copy_bytes(buf[].write_ptr() + 9, shared_bytes(s[].mem_block) + s[].file_off, m)
        else:
            m = pread(s[].file_fd, buf[].write_ptr() + 9, m, s[].file_off)
            if m <= 0:
                return m
        append_frame_header(buf[], m, DATA, _data_flags(s, sc, _ends_stream(s, sc, m, pending)), s[].id)
        buf[].commit(m)
    s[].file_off += m
    s[].file_left -= m
    if s[].file_left == 0:
        _drop_file(s)
    return m


@always_inline
def _frame_sent(h: H2Ptr, i: Int, s: SlotPtr, sc: ConnPtr, last: Bool):
    """After a stream's DATA frame: its end, or wake whoever waits for room."""
    if last:
        if _has_trailers(s, sc):
            _send_trailers(h, s[].id, sc)
        _close_slot(h, i)
    elif sc[].ws != 0:
        # A WebSocket's sender waits for room, its reader (maybe)
        # for the window held back while its output was full.
        if sc[].resp_body.readable() < _STREAM_BUF // 2:
            _wake_sender(h, s)
            _ws_grant(h, s, sc)
    elif s[].tx_rec != 0 and s[].file_left == 0 and sc[].resp_body.readable() < _STREAM_BUF // 2:
        _wake_sender(h, s)


@always_inline
def _schedule_stream(h: H2Ptr, i: Int, buf: Pointer[ByteBuf, MutUntrackedOrigin]) -> Bool:
    """One stream's turn: a DATA frame within the windows, or its end.
    Whether anything went out."""
    var s = _slot(h, i)
    if s[].state == _FREE or s[].state == _ZOMBIE or not s[].head_sent:
        return False
    var sc = _conn(s[].ctx)
    # A file body (`h2_file_send`) goes before the queued bytes,
    # which were all queued after it.
    var from_file = s[].file_left > 0
    var pending = s[].file_left if from_file else sc[].resp_body.readable()
    if pending == 0:
        if not s[].end_pending:
            return False
        if _has_trailers(s, sc):
            _send_trailers(h, s[].id, sc)
        else:
            append_frame_header(buf[], 0, DATA, FLAG_END_STREAM, s[].id)
        _close_slot(h, i)
        return True
    var m = min(pending, h[].peer_max_frame, s[].send_window, h[].send_window)
    if m <= 0:
        # Stopped by the peer's windows. By its own, the stream has a write
        # timeout to move on; by the connection's alone, it waits its turn
        # and the connection is what is timed (h2/stall.mojo).
        if s[].send_window <= 0:
            s[].stall.shut(_now(h), h[].write_ns)
        elif s[].stall.wait(_now(h)):
            h[].stall.wait(_now(h), h[].write_ns)
        return False
    var last: Bool
    if from_file:
        m = _file_frame(h, s, sc, buf, m, pending)
        if m <= 0:
            _abort(h, i, INTERNAL_ERROR)  # the file ended early or failed
            return True
        last = _ends_stream(s, sc, m, pending)
    else:
        last = s[].end_pending and m == pending
        append_frame_header(buf[], m, DATA, _data_flags(s, sc, last), s[].id)
        buf[].append(sc[].resp_body.read_ptr(), m)
        sc[].resp_body.consume(m)
    s[].send_window -= m
    h[].send_window -= m
    # A stream the window had stopped is held to its deadline until a
    # frame's worth has gone since, or all that was queued: a peer that
    # opens the window a byte at a time is held to a rate, not let off for
    # each byte, and one that took all there was owes nothing.
    s[].stall.moved(m, last or (s[].file_left == 0 and sc[].resp_body.readable() == 0))
    h[].stall.moved(m)
    _frame_sent(h, i, s, sc, last)
    return True


def _schedule(h: H2Ptr) -> Bool:
    """Move pending bodies into DATA frames, a frame per stream per round,
    within the flow-control windows, until the output buffer fills."""
    var n = len(h[].active)
    if n == 0:
        return False
    var out = _out(h)
    var progress = False
    var full = False
    while not full:
        var sent = False
        for k in range(n):
            if out[].readable() + h[].ext_bytes >= _COALESCE:
                full = True
                break
            if _schedule_stream(h, h[].active[(h[].rr + k) % n], out):
                sent = True
        if not sent:
            break
        progress = True
    h[].rr = (h[].rr + 1) % n
    return progress


@no_inline
def _h2_send_head(ca: Int, n: Int, compress: Bool = True) -> Int:
    """Before an async handler's first piece of body on its stream: HEADERS
    (with a declared length, else none), refusing a first send of `n`
    bytes past a declared length. 0 to go on, ERR_TOO_LARGE (nothing
    committed: the response is as it was), or 1 when the response is quiet
    (HEAD, 204, 304: HEADERS only, when the handler returns)."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    var s = _slot(h, sc[].h2_slot)
    if s[].task and not s[].head_sent and not sc[].stream_quiet:
        ws_unaccepted(sc)
        var code = sc[].status
        var quiet = s[].is_head or code == 204 or code == 304
        if not quiet and sc[].declared_len >= 0 and sc[].resp_body.readable() + max(n, 0) > sc[].declared_len:
            return ERR_TOO_LARGE
        if quiet:
            sc[].stream_quiet = True
        else:
            # The handler's first send: HEADERS now, without a length,
            # gzip-coded as it goes if `Compress` may (not for a file).
            sc[].streaming = True
            if compress:
                compress_buffered(sc)
            else:
                sc[].compress_level = 0
            _send_headers(h, s[].id, sc, code, sc[].declared_len, False)
            s[].head_sent = True
            s[].end_pending = False
            sc[].head_out = True
            sc[].resp_bytes = sc[].resp_body.readable()  # the buffered prefix
            _notify(h)
    return 1 if sc[].stream_quiet else 0


@no_inline
def _h2_wait_room(ca: Int) -> Int:
    """Wait (IO_PENDING) until the stream's queue drains below half of
    _STREAM_BUF, or ERR_CANCELLED."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    var ex = exec_at(h[].ex)
    var s = _slot(h, sc[].h2_slot)
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    # (The sender's own waiter: another task may be waiting in
    # `Request.read` on this stream meanwhile, as the reverse proxy's is.)
    var tok = ex[].begin_wait()
    s[].tx_rec = tok.rec
    s[].tx_gen = tok.gen
    s[].tx_seq = tok.seq
    return IO_PENDING


@no_inline
def h2_stream_send(ca: Int, data: Int, n: Int, resumed: Bool) -> Int:
    """`Stream.send` on an HTTP/2 stream: 0 once the bytes are buffered
    (waiting while the stream has _STREAM_BUF unsent), IO_PENDING, or an
    error (the stream was reset or the connection is closing). The bytes
    are copied at once, since the caller's may be a temporary, so the queue
    can reach _STREAM_BUF plus one send. While a file body is going out,
    they queue behind it."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    if resumed:
        var w = io_wake_check(h[].ex)
        if w != 0:
            return w
    var s = _slot(h, sc[].h2_slot)
    var live = s[].state == _RESPONDING or (s[].task and s[].state == _OPEN)
    if not live or s[].ctx != ca or h[].closing == _ABORTING:
        return ERR_CLOSED
    if not resumed:
        var head = _h2_send_head(ca, n)
        if head < 0:
            return head
        if n <= 0 or head == 1:
            return 0
        if sc[].declared_len >= 0 and sc[].resp_bytes + n > sc[].declared_len:
            return ERR_TOO_LARGE
        if sc[].zstream:
            var size = 0
            var coded = compress_piece(sc, data, n, size)
            sc[].resp_body.append(coded, size)
            sc[].resp_bytes += size
        else:
            sc[].resp_body.append(data, n)
            sc[].resp_bytes += n
        _notify(h)
    if sc[].resp_body.readable() < _STREAM_BUF:
        return 0
    return _h2_wait_room(ca)


@no_inline
def h2_file_send(ca: Int, fd: Int, offset: Int, n: Int, resumed: Bool) -> Int:
    """`Response.send_file` on an HTTP/2 stream: the stream takes its own
    descriptor for the file (`dup`), and `_schedule` reads its `n` bytes
    from `offset` straight into the output, a frame at a time within the
    flow-control windows. No buffer per stream, and the handler isn't woken
    for each piece. Returns `n` once it has taken the file; before that it
    waits (IO_PENDING) while anything is still queued on the stream, which
    must go first. Errors as `h2_stream_send`'s, or ERR_FILE."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    if resumed:
        var w = io_wake_check(h[].ex)
        if w != 0:
            return w
    var s = _slot(h, sc[].h2_slot)
    var live = s[].state == _RESPONDING or (s[].task and s[].state == _OPEN)
    if not live or s[].ctx != ca or h[].closing == _ABORTING:
        return ERR_CLOSED
    if n <= 0:
        return 0
    if not resumed:
        var head = _h2_send_head(ca, n, compress=False)
        if head < 0:
            return head
        if head == 1:
            return n  # quiet: the bytes are taken, none go out
        if sc[].declared_len >= 0 and sc[].resp_bytes + n > sc[].declared_len:
            return ERR_TOO_LARGE
    if sc[].zstream:
        # Within a gzip-coded stream: read and coded as a piece, queued as
        # `h2_stream_send` queues one (waiting while the queue is full).
        if sc[].resp_body.readable() >= _STREAM_BUF:
            return _h2_wait_room(ca)
        var got = 0
        var size = 0
        var coded = compress_file_piece(sc, fd, offset, n, got, size)
        if got <= 0:
            return ERR_FILE
        sc[].resp_body.append(coded, size)
        sc[].resp_bytes += size
        _notify(h)
        return got
    if s[].file_left > 0 or sc[].resp_body.readable() > 0:
        return _h2_wait_room(ca)  # `_schedule` wakes it as they drain
    var own = dup_fd(fd)
    if own < 0:
        return ERR_FILE
    s[].file_fd = own
    s[].file_off = offset
    s[].file_left = n
    sc[].resp_bytes += n
    _notify(h)
    return n


@always_inline
def _attach_shared(s: SlotPtr, block: Int, offset: Int, n: Int):
    shared_retain(block)
    s[].mem_block = block
    s[].file_off = offset
    s[].file_left = n


def h2_shared_body(ca: Int, block: Int, offset: Int, n: Int):
    """A synchronous handler has a whole immutable body. The slot owns
    the bytes from here until DATA consumes them or the stream closes."""
    var sc = _conn(ca)
    var s = _slot(_h2(sc[].h2), sc[].h2_slot)
    _attach_shared(s, block, offset, n)


@no_inline
def h2_shared_send(ca: Int, block: Int, offset: Int, n: Int, resumed: Bool) -> Int:
    """`Response.send_shared` on an HTTP/2 stream: as `h2_file_send`, with
    the block as the body's source (the stream takes a reference)."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    if resumed:
        var w = io_wake_check(h[].ex)
        if w != 0:
            return w
    var s = _slot(h, sc[].h2_slot)
    var live = s[].state == _RESPONDING or (s[].task and s[].state == _OPEN)
    if not live or s[].ctx != ca or h[].closing == _ABORTING:
        return ERR_CLOSED
    if n <= 0:
        return 0
    if not resumed:
        var head = _h2_send_head(ca, n, compress=False)
        if head < 0:
            return head
        if head == 1:
            return n  # quiet: the bytes are taken, none go out
        if sc[].declared_len >= 0 and sc[].resp_bytes + n > sc[].declared_len:
            return ERR_TOO_LARGE
    if sc[].zstream:
        if sc[].resp_body.readable() >= _STREAM_BUF:
            return _h2_wait_room(ca)
        var m = min(n, 65536)
        var size = 0
        var coded = compress_piece(sc, shared_bytes(block) + offset, m, size)
        sc[].resp_body.append(coded, size)
        sc[].resp_bytes += size
        _notify(h)
        return m
    if s[].file_left > 0 or sc[].resp_body.readable() > 0:
        return _h2_wait_room(ca)  # `_schedule` wakes it as they drain
    _attach_shared(s, block, offset, n)
    sc[].resp_bytes += n
    _notify(h)
    return n


@no_inline
def h2_body_step(ca: Int, all: Bool, resumed: Bool) -> Int:
    """`Request.read` (`all`: `read_body`) on an HTTP/2 stream an async
    handler owns: as there, or IO_PENDING while waiting for DATA. Taking
    bytes reopens the stream's window."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    var ex = exec_at(h[].ex)
    if resumed:
        var w = io_wake_check(h[].ex)
        if w != 0:
            return w
    var s = _slot(h, sc[].h2_slot)
    var live = s[].state == _OPEN or s[].state == _RESPONDING
    if not live or s[].ctx != ca or h[].closing == _ABORTING:
        return ERR_CLOSED
    var hl = sc[].head.head_len
    if not resumed:
        var n = sc[].chunk_len
        if n > 0:
            # The last chunk is taken: what came after it moves down.
            var base = sc[].inbuf.ptr()
            var rest = sc[].inbuf.end - hl - n
            if rest > 0:
                unsafe_memmove(
                    dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base + hl),
                    src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=base + hl + n),
                    count=rest,
                )
            sc[].inbuf.end -= n
            sc[].chunk_len = 0
        if all:
            _collect_begin(sc)
    var avail = sc[].inbuf.end - hl
    if avail > 0:
        sc[].wait_since = -1  # progress
        if not all:
            sc[].chunk_len = avail
            _credit(h, s, sc, all)
            return avail
        if sc[].body_len + avail > h[].max_body:
            return ERR_TOO_LARGE
        _buf(sc[].body_buf)[].append(sc[].inbuf.ptr() + hl, avail)
        sc[].body_len += avail
        sc[].inbuf.end = hl
    _credit(h, s, sc, all)
    if sc[].body_done:
        return 0
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    var cfg = _ctx(sc[].ctx)[].config
    var now = _now(h)
    if sc[].wait_since < 0:
        sc[].wait_since = now
    var deadline = deadline_after(sc[].wait_since, _ctx(sc[].ctx)[].body_idle_ns)
    if cfg.body_deadline_ms > 0:
        deadline = min(deadline, deadline_after(sc[].body_start, _ctx(sc[].ctx)[].body_deadline_ns))
    if deadline <= now:
        return ERR_TIMED_OUT
    var tok = ex[].begin_wait()
    s[].waiter_rec = tok.rec
    s[].waiter_gen = tok.gen
    s[].waiter_seq = tok.seq
    ex[].arm_timer(deadline, tok)
    return IO_PENDING


def _credit(h: H2Ptr, s: SlotPtr, sc: ConnPtr, all: Bool):
    """Reopen a handler's stream window for the bytes it has taken: the
    unread bytes and the window together stay within one window (for
    `read_body`, within max_body)."""
    if s[].state != _OPEN:
        return
    var room: Int
    if all:
        room = min(DEFAULT_WINDOW, h[].max_body + 1 - sc[].body_len)
    else:
        room = DEFAULT_WINDOW - (sc[].inbuf.end - sc[].head.head_len)
    var inc = room - s[].recv_window
    if inc <= 0 or s[].recv_window >= room // 2:
        return
    _window_update(h, s[].id, inc)
    s[].recv_window += inc
    _notify(h)


# --------------------------------------------------------------------------
# WebSockets (RFC 8441): an extended CONNECT's stream once accepted
# --------------------------------------------------------------------------
#
# The handler accepts (`h2_ws_accept`): HEADERS with :status 200 and no
# END_STREAM. Its frames then go out as any streamed body's (`h2_ws_out`:
# the stream's pending DATA, scheduled within the windows), and the client's
# arrive as a body does, behind the head, where the WebSocket's reader
# decodes them (`h2_ws_input` waits for more, and reopens the window for
# what it took). When the handler returns, our close and END_STREAM go;
# the stream then waits up to _WS_CLOSE_NS for the client's close or
# END_STREAM (`_ws_closing_data`), and is reset with CANCEL if neither
# comes (RFC 8441 5: END_STREAM is the orderly end, RST_STREAM(CANCEL) the
# other).


@always_inline
def _notify(h: H2Ptr):
    """Wake the connection's task (it sends what was queued)."""
    if h[].notify_rec != 0:
        _ = exec_at(h[].ex)[].wake(WaitToken(h[].notify_rec, h[].notify_gen, h[].notify_seq), WAKE_NOTIFY)


def _wake_sender(h: H2Ptr, s: SlotPtr):
    if s[].tx_rec != 0:
        _ = exec_at(h[].ex)[].wake(WaitToken(s[].tx_rec, s[].tx_gen, s[].tx_seq), WAKE_NOTIFY)
        s[].tx_rec = 0


def _ws_grant(h: H2Ptr, s: SlotPtr, sc: ConnPtr):
    """Reopen a WebSocket stream's receive window for the bytes its reader
    has decoded: undecoded bytes and the window stay within one window, so
    the input buffer never grows (the head's views stay put). Not while
    _STREAM_BUF of its output waits: a client that sends pings but doesn't
    read the pongs is held to a window of them."""
    if s[].state != _OPEN or sc[].resp_body.readable() >= _STREAM_BUF:
        return
    var room = DEFAULT_WINDOW - (sc[].inbuf.end - sc[].head.head_len)
    var inc = room - s[].recv_window
    if inc <= 0 or s[].recv_window >= room // 2:
        return
    _window_update(h, s[].id, inc)
    s[].recv_window += inc
    _notify(h)


def _ws_closing_data(h: H2Ptr, i: Int, data: Int, n: Int, end: Bool):
    """DATA while the stream waits for the client's close (`_close_slot`):
    decoded only for that close, the rest dropped. The close, or the
    client's END_STREAM, ends the stream (a reset with NO_ERROR if the
    client's side is still open: RFC 9113 8.1)."""
    var s = _slot(h, i)
    var sc = _conn(s[].ctx)
    if end:
        s[].state = _RESPONDING
        _close_slot(h, i)
        return
    sc[].inbuf.append(data, n)
    if ws_closing_input(s[].ctx):
        _close_slot(h, i)
        return
    _ws_grant(h, s, sc)


def _ws_stream(ca: Int) -> SlotPtr:
    var sc = _conn(ca)
    return _slot(_h2(sc[].h2), sc[].h2_slot)


@always_inline
def _ws_live(h: H2Ptr, s: SlotPtr, ca: Int) -> Bool:
    return (s[].state == _OPEN or s[].state == _RESPONDING) and s[].ctx == ca and h[].closing != _ABORTING


@no_inline
def h2_ws_accept(ca: Int) -> Int:
    """`WebSocket.accept` on an extended CONNECT: HEADERS with :status 200
    (`status`) and the response's fields, no content-length and no
    END_STREAM (RFC 8441 5). 0, or ERR_CLOSED if the stream is gone."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    var s = _ws_stream(ca)
    if not _ws_live(h, s, ca) or s[].head_sent:
        return ERR_CLOSED
    sc[].compress_level = 0
    sc[].streaming = True
    sc[].head_hook = False  # (a handshake is not a response for `on_head`)
    _send_headers(h, s[].id, sc, sc[].status, -1, False)
    s[].head_sent = True
    s[].end_pending = False
    sc[].head_out = True
    _notify(h)
    return 0


@no_inline
def h2_ws_out(ca: Int, wait: Bool) -> Int:
    """The WebSocket's frames queued in `stream_out` join the stream's
    pending DATA (`resp_body`), which `_schedule` sends within the windows.
    1; with `wait`, IO_PENDING while _STREAM_BUF bytes are unsent (it's
    woken as they drain); ERR_CLOSED once the stream is gone (reset, or
    the connection closing), ERR_CANCELLED."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    var s = _ws_stream(ca)
    if not _ws_live(h, s, ca):
        sc[].stream_out.clear()
        return ERR_CLOSED
    if sc[].stream_out.readable() > 0:
        sc[].resp_body.append(sc[].stream_out.read_ptr(), sc[].stream_out.readable())
        sc[].stream_out.clear()
        _notify(h)
    if not wait or sc[].resp_body.readable() < _STREAM_BUF:
        return 1
    var ex = exec_at(h[].ex)
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    var tok = ex[].begin_wait()
    s[].tx_rec = tok.rec
    s[].tx_gen = tok.gen
    s[].tx_seq = tok.seq
    return IO_PENDING


@no_inline
def h2_ws_input(ca: Int, deadline: Int) -> Int:
    """The WebSocket's reader decoded what had come and wants more: the
    window reopens for what it took (`_ws_grant`). 0 once the client ended
    its side (END_STREAM), ERR_CLOSED once the stream is gone,
    ERR_TIMED_OUT past `deadline` (if > 0), ERR_CANCELLED, or IO_PENDING
    until DATA comes (or the deadline)."""
    var sc = _conn(ca)
    var h = _h2(sc[].h2)
    var s = _ws_stream(ca)
    if not _ws_live(h, s, ca):
        return ERR_CLOSED
    _ws_grant(h, s, sc)
    if sc[].body_done:
        return 0
    var ex = exec_at(h[].ex)
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if deadline > 0 and deadline <= _now(h):
        return ERR_TIMED_OUT
    var tok = ex[].begin_wait()
    s[].waiter_rec = tok.rec
    s[].waiter_gen = tok.gen
    s[].waiter_seq = tok.seq
    if deadline > 0:
        ex[].arm_timer(deadline, tok)
    return IO_PENDING


@no_inline
def h2_drain(addr: Int):
    """Graceful shutdown of the server: GOAWAY, finish the streams in
    progress, then close (called while the connection's task waits)."""
    var h = _h2(addr)
    _drain(h)
    for k in range(len(h[].active)):
        var s = _slot(h, h[].active[k])
        if s[].producing and s[].ctx != 0 and _conn(s[].ctx)[].ws != 0:
            _wake_waiter(h, s)  # a WebSocket's receive closes with 1001
    _notify(h)


# --------------------------------------------------------------------------
# Deadlines, waiting, the step
# --------------------------------------------------------------------------


def _next_deadline(h: H2Ptr) -> Int:
    if h[].lingering:
        return h[].linger_until
    var d = -1
    if h[].write_since >= 0:
        d = deadline_after(h[].write_since, h[].write_ns)
    if h[].stall.until >= 0 and (d < 0 or h[].stall.until < d):
        d = h[].stall.until
    for k in range(len(h[].active)):
        var s = _slot(h, h[].active[k])
        if s[].state == _OPEN or s[].state == _RESPONDING:
            if s[].deadline >= 0 and (d < 0 or s[].deadline < d):
                d = s[].deadline
            if s[].stall.until >= 0 and (d < 0 or s[].stall.until < d):
                d = s[].stall.until
    if h[].open_count == 0 and h[].closing == _RUNNING:
        var idle = deadline_after(h[].idle_since, h[].idle_ns)
        if d < 0 or idle < d:
            d = idle
    return d


def _settle_stall(h: H2Ptr, now: Int):
    """The connection's period is over (h2/stall.mojo): of the responses
    that waited through it for the connection's window, reset the newest
    that the connection did not send enough for."""
    var judged = 0
    var waiting = 0
    for k in range(len(h[].active)):
        var s = _slot(h, h[].active[k])
        if (s[].state == _OPEN or s[].state == _RESPONDING) and s[].stall.waiting >= 0:
            if h[].send_window > 0:
                s[].stall.waiting = -1  # the window has room: it waits no more
                continue
            waiting += 1
            if h[].stall.judged(s[].stall.waiting):
                judged += 1
    if h[].send_window > 0:
        h[].stall.rest()
        return
    var since = h[].stall.since
    var shed = h[].stall.settle(now, h[].write_ns, judged, waiting)
    var k = len(h[].active) - 1
    while shed > 0 and k >= 0:
        var i = h[].active[k]
        var s = _slot(h, i)
        if (s[].state == _OPEN or s[].state == _RESPONDING) and s[].stall.waiting >= 0 and s[].stall.waiting <= since:
            _abort(h, i, CANCEL)  # the connection's window stayed shut
            shed -= 1
        k -= 1


def _on_timer(h: H2Ptr):
    var now = _now(h)
    if h[].lingering:
        h[].linger_left = 0  # long enough
        return
    if h[].write_since >= 0 and now >= deadline_after(h[].write_since, h[].write_ns):
        _lost(h)  # the peer stopped reading
        return
    for k in range(len(h[].active)):
        var i = h[].active[k]
        var s = _slot(h, i)
        if s[].state != _OPEN and s[].state != _RESPONDING:
            continue
        if s[].stall.overdue(now):
            _abort(h, i, CANCEL)  # the peer's window stayed shut
        elif s[].deadline >= 0 and now >= s[].deadline:
            if s[].state == _OPEN and not s[].head_sent:
                _simple(h, i, 408)  # the request didn't arrive in time
            else:
                _abort(h, i, CANCEL)  # a WebSocket's close didn't come
    if h[].stall.due(now):
        _settle_stall(h, now)
    if h[].open_count == 0 and h[].closing == _RUNNING and now >= deadline_after(h[].idle_since, h[].idle_ns):
        _drain(h)


def _finished(h: H2Ptr) -> Bool:
    if h[].closing == _RUNNING:
        return False
    var out_done = _pending(h) == 0 or h[].lost
    for k in range(len(h[].active)):
        var s = _slot(h, h[].active[k])
        if s[].state != _FREE and (h[].closing == _DRAINING or s[].producing):
            return False
    return out_done


def _wait(h: H2Ptr) -> Int:
    """Wait for whatever can move the connection on. IO_PENDING, or 0 if a
    cancellation was found instead (the caller goes round again)."""
    var ex = exec_at(h[].ex)
    if rec_at(ex[].current)[].cancel_requested and h[].closing != _ABORTING:
        _fail(h, NO_ERROR)  # the server is stopping
        return 0
    var tok = ex[].begin_wait()
    var c = _c(h)
    var src = src_at(c[].src)
    if h[].read_want == WANT_READ or h[].write_want == WANT_READ:
        src[].set_reader(tok)
    if h[].read_want == WANT_WRITE or h[].write_want == WANT_WRITE:
        src[].set_writer(tok)
    h[].notify_rec = tok.rec
    h[].notify_gen = tok.gen
    h[].notify_seq = tok.seq
    for k in range(len(h[].active)):
        var s = _slot(h, h[].active[k])
        if s[].producing:
            raw_set_joiner(_conn(s[].ctx)[].stream_task, tok)
    var d = _next_deadline(h)
    if d >= 0:
        ex[].arm_timer(d, tok)
    return IO_PENDING


@always_inline
def _ready_output(h: H2Ptr):
    """Room for a batch like the last one, when that was large and the output
    buffer is empty: reserved at once, rather than doubled and copied up to
    it as it's written."""
    var c = _c(h)
    if h[].out_batch >= _OUT_RESERVE_MIN and c[].out.readable() == 0 and c[].out.cap < h[].out_batch:
        ref pool = exec_at(h[].ex)[].io.bufs
        pool.give(c[].out)
        pool.take(c[].out, h[].out_batch)


@always_inline
def _borrow_buffers(h: H2Ptr):
    """The connection's input and output, while its task runs."""
    var c = _c(h)
    ref pool = exec_at(h[].ex)[].io.bufs
    pool.take(c[].inbuf, FRAME_HEADER + DEFAULT_MAX_FRAME)
    pool.take(c[].out, 4096)
    _ready_output(h)


@always_inline
def _return_buffers(h: H2Ptr):
    """Back to the worker's pool, if nothing's in them, while it waits."""
    var c = _c(h)
    ref pool = exec_at(h[].ex)[].io.bufs
    if c[].inbuf.readable() == 0:
        pool.give(c[].inbuf)
    if _pending(h) == 0:
        pool.give(c[].out)


@no_inline
def h2_step(ca: Int, resumed: Bool) -> Int:
    """Advance an HTTP/2 connection (`ca`: its Conn). IO_PENDING to suspend;
    0 when the connection is closed."""
    var c = _conn(ca)
    if c[].h2 == 0:
        c[].h2 = _h2_new(ca)
        ref pool = exec_at(_h2(c[].h2)[].ex)[].io.bufs
        pool.give(c[].resp_headers)  # HTTP/1.1's, borrowed before the preface was seen
        pool.give(c[].resp_body)
        if _ctx(c[].ctx)[].draining:
            _drain(_h2(c[].h2))  # the server is shutting down
    var h = _h2(c[].h2)
    _borrow_buffers(h)
    if resumed:
        var w = io_wake_check(h[].ex)
        if w == ERR_CANCELLED:
            _fail(h, NO_ERROR)
        elif w == ERR_TIMED_OUT:
            _on_timer(h)
    while True:
        h[].read_want = 0
        h[].write_want = 0
        if h[].lingering:
            var r = _linger(h)
            if r != 0:
                return r
            break
        var progress = _reap(h)
        var got = 0
        if _can_read(h):
            if _frames(h):
                progress = True
            if _can_read(h) and not _frame_ready(h):
                got = _recv(h)
                if got > 0:
                    progress = True
                elif got == WANT_READ or got == WANT_WRITE:
                    h[].read_want = got
                elif got == 0:
                    _on_eof(h)
                    progress = True
                else:
                    _lost(h)
                    progress = True
        if h[].starved:
            _regrant(h)
        if _schedule(h):
            progress = True
        _sweep(h)
        if _pending(h) > 0 and not h[].lost and (got <= 0 or _pending(h) >= _COALESCE):
            var r = _flush(h)
            if r == 1:
                progress = True
            elif r == WANT_WRITE or r == WANT_READ:
                h[].write_want = r
                if h[].write_since < 0:
                    h[].write_since = _now(h)
            else:
                _lost(h)
                progress = True
        if _finished(h):
            if not h[].goaway_sent or h[].lost or h[].peer_eof or _cancelled(h):
                break
            h[].lingering = True
            h[].linger_until = _now(h) + LINGER_NS
            h[].linger_left = LINGER_BYTES
            continue
        if progress:
            if io_budget_yield(h[].ex):
                return IO_PENDING
            continue
        if _wait(h) == IO_PENDING:
            _return_buffers(h)
            return IO_PENDING
    conn_tx(c)[].close(c[].src, c[].gen, c[].tx_state)
    _h2_free(h)
    c[].h2 = 0
    return 0


@always_inline
def _cancelled(h: H2Ptr) -> Bool:
    var ex = exec_at(h[].ex)
    return rec_at(ex[].current)[].cancel_requested


def _linger(h: H2Ptr) -> Int:
    """End our sending side (so the peer reads the GOAWAY and then the end
    of input), then drop input until the peer closes, the time or byte
    budget runs out, or the transport fails: then 0 (close). IO_PENDING
    while waiting."""
    var c = _c(h)
    if not h[].shut:
        var r = conn_tx(c)[].shutdown(c[].src, c[].gen, c[].tx_state)
        if r == WANT_READ or r == WANT_WRITE:
            if _cancelled(h):
                return 0
            h[].write_want = r
            return _wait(h)
        if r != 1:
            return 0
        h[].shut = True
    while h[].linger_left > 0:
        c[].inbuf.clear()
        var n = _recv(h)
        if n > 0:
            h[].linger_left -= n
            continue
        if n != WANT_READ and n != WANT_WRITE:
            return 0  # end of input or an error
        if _cancelled(h):
            return 0
        h[].read_want = n
        return _wait(h)
    return 0
