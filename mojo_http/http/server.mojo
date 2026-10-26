"""HTTP/1.1 server.

    def hello(req: Request, res: Response):
        res.header("Content-Type", "text/plain")
        res.text("Hello, World!")

    serve(hello, "0.0.0.0", 8080, workers=4)

Architecture:
- `WorkerGroup` threads share one listening socket; each worker runs an
  accept loop and one long-lived task per connection, on the worker that
  accepted it.
- A connection is driven by a synchronous state machine (`_conn_step`):
  read head -> [100 Continue] -> read body (Content-Length or chunked) ->
  call the handler -> write the response -> next request or close. The
  connection's coroutine only loops `step / suspend` with one Int across the
  suspension, so parsing and connection state never depend on coroutine
  lowering (see docs/PLAN.md, async envelope).
- Bytes move through the connection's transport (`mojo_http/net/transport.mojo`;
  plain TCP today), which never waits: the state machine waits on the socket
  in whichever direction the transport asks for.
- Requests are parsed in place: `Request` accessors return views into the
  connection's input buffer, valid until the handler returns.
- The application (`mojo_http/http/app.mojo`) picks an endpoint for each
  request once its head has arrived. A synchronous handler runs directly
  on the worker after the body (up to `max_body`) is buffered. An async
  handler starts at once as its own task on the same worker, reads the
  body as it arrives and may stream the response; the connection waits
  for it to return (S_TASK_WAIT).
- Streaming responses: a handler calls `res.stream[producer]()`; the server
  sends the head (chunked for HTTP/1.1, close-delimited for 1.0), runs
  `producer(Stream)` as its own task on the same worker, and continues the
  connection when it returns. The producer sends with `__await s.send(...)`
  and may sleep or wait on channels between sends.
- HTTP/2 (`ServerConfig.h2`): a connection that negotiates `h2` with ALPN,
  or starts with the HTTP/2 preface in cleartext, is handed to
  `mojo_http/h2/server.mojo` (same handlers, one request context per
  stream).
- Shutdown: `stop` cancels everything at once. `shutdown(grace_ms)` drains
  instead: each worker's supervisor task stops accepting, closes idle
  connections, lets requests in progress finish (their responses close
  the connection; HTTP/2 gets a GOAWAY) and cancels what is left when the
  grace period ends. The per-worker context is freed by whichever of its
  holders (accept loop, supervisor, connections) finishes last.
"""

from std.atomic import Atomic, Ordering
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memmove

from mojo_http.h2.frame import PREFACE, PREFACE_LEN
from mojo_http.h2.server import h2_body_step, h2_drain, h2_step, h2_stream_send, h2_tables_free
from mojo_http.net.tcp import SharedListener
from mojo_http.net.transport import (
    LINGER_BYTES,
    LINGER_NS,
    PROTO_H2,
    PROTO_HTTP11,
    WANT_READ,
    WANT_WRITE,
    TcpTransport,
    TransportOps,
    transport_ops,
)
from mojo_http.runtime import WorkerGroup, sleep_ms, spawn, wait_drain
from mojo_http.runtime._coro import suspend_into
from mojo_http.tls.session import H2_ALPN, HTTP11_ALPN, TlsConfig, TlsTransport
from mojo_http.runtime.executor import (
    RawTask,
    current_executor,
    exec_at,
    raw_cancel,
    raw_join_step,
    raw_release,
)
from mojo_http.runtime.io import (
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    IO_PENDING,
    src_at,
)
from mojo_http.runtime.io_wait import io_begin_wait, io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at
from .app import App, Endpoint, FnApp, Resolver, _resolve
from .buffer import ByteBuf
from .parser import (
    ChunkedDecoder,
    RequestHead,
    eq_ignore_case,
    find_head_end,
    parse_complete_head,
)
from .response import DateCache, reason_phrase, unix_time_seconds

comptime Handler = def(Request, Response) thin -> None
comptime Streamer = __async def(Stream) thin -> Int
"""A streaming body producer, run as its own task after the handler opts in
with `Response.stream[producer]()`. Return 0 normally; any other value closes
the connection after the stream ends."""

comptime _StreamSpawner = def(Stream) thin -> RawTask
"""Mojo 1.1.0 cannot call an async function through a runtime pointer
("indirect calls to async functions not yet supported"), so the connection
stores a synchronous thunk, instantiated per producer at compile time, that
spawns the producer's task."""


def _spawn_stream[producer: Streamer](s: Stream) -> RawTask:
    return spawn(producer(s)).into_raw()


def _no_handler(req: Request, res: Response):
    pass


def _no_stream(s: Stream) -> RawTask:
    return RawTask(0, 0)


@fieldwise_init
struct ServerConfig(ImplicitlyCopyable, TrivialRegisterPassable):
    var max_head: Int
    """Largest request head (request line + fields), bytes. Beyond: 431."""
    var max_body: Int
    """Largest request body, bytes. Beyond: 413. An async handler reading
    the body piece by piece (`Request.read`) is not limited; its
    `read_body` is."""
    var idle_timeout_ms: Int
    """How long a keep-alive connection may sit idle between requests."""
    var request_timeout_ms: Int
    """Time allowed to receive a whole request once its first byte arrived
    (slow-client protection). Beyond: 408. For an async handler, the time
    each body read may wait for more."""
    var write_timeout_ms: Int
    """Time allowed to send a response to a slow reader."""
    var max_requests_per_conn: Int
    """0 = unlimited. With HTTP/2, the number of streams per connection."""
    var h2: Bool
    """Serve HTTP/2 too (the default): offered first in ALPN over TLS, and
    accepted with prior knowledge (the connection preface) in cleartext."""

    @staticmethod
    def default() -> Self:
        return Self(16 * 1024, 1024 * 1024, 5_000, 10_000, 10_000, 0, True)


# --------------------------------------------------------------------------
# Per-worker context and per-connection state
# --------------------------------------------------------------------------


struct ServerCtx(Movable):
    var app: Int
    """The application (shared by every worker; see `app.mojo`)."""
    var resolve: Resolver
    var config: ServerConfig
    var date: DateCache
    var executor: Int
    var connections: Int
    var requests: Int
    var tx: TransportOps
    """How connections move bytes (`mojo_http/net/transport.mojo`)."""
    var tx_config: Int
    """The transport's listener-wide configuration (0 for plain TCP)."""
    var h2_tables: Int
    """HPACK tables (built by the first HTTP/2 connection), or 0."""
    var args: Int
    """The server's `_ServeArgs` (for the shutdown grace period)."""
    var conns: List[Int]
    """Every open connection (`Conn.reg` is its index), for draining."""
    var holders: Int
    """Tasks using this context: the accept loop, the supervisor and each
    connection. The last one to finish frees it."""
    var draining: Bool
    """`HttpServer.shutdown` was called: finish what's in progress, then
    close."""
    var accept_task: RawTask
    var watch: WaitToken
    """The supervisor's wait for the last connection to close (rec 0 if
    none)."""

    def __init__(
        out self, app: Int, resolve: Resolver, config: ServerConfig, executor: Int, tx: TransportOps, tx_config: Int, args: Int
    ):
        self.app = app
        self.resolve = resolve
        self.config = config
        self.date = DateCache()
        self.executor = executor
        self.connections = 0
        self.requests = 0
        self.tx = tx
        self.tx_config = tx_config
        self.h2_tables = 0
        self.args = args
        self.conns = List[Int]()
        self.holders = 1
        self.draining = False
        self.accept_task = RawTask(0, 0)
        self.watch = WaitToken(0, 0, 0)


comptime CtxPtr = Pointer[ServerCtx, MutUntrackedOrigin]

comptime S_HEAD = 0
comptime S_CONTINUE = 1
comptime S_BODY = 2
comptime S_DISPATCH = 3
comptime S_WRITE = 4
comptime S_CLOSE = 5
comptime S_STREAM_HEAD = 6
comptime S_STREAM_WAIT = 7
comptime S_FLUSH = 8
"""Sending pipelined responses before waiting for more input."""
comptime S_H2 = 9
"""The connection speaks HTTP/2 (`h2_step` drives it)."""
comptime S_LINGER = 10
"""After the last response: a lingering close (see `_begin_linger`)."""
comptime S_SPAWN = 11
"""Starting an async handler's task."""
comptime S_TASK_WAIT = 12
"""An async handler's task is running; waiting for it to return."""

comptime _NEED_FLUSH = -(1 << 59)
"""`_recv` result: it would wait for input while responses are pending."""
comptime _COALESCE_MAX = 64 * 1024
"""Pending pipelined responses are sent once they reach this many bytes."""


struct Conn(Movable):
    var src: Int
    var gen: Int
    var ctx: Int
    var inbuf: ByteBuf
    var out: ByteBuf
    var resp_headers: ByteBuf
    var resp_body: ByteBuf
    var head: RequestHead
    var dec: ChunkedDecoder
    var state: Int
    var scan: Int
    """find_head_end resume position (bytes are scanned once)."""
    var body_len: Int
    var body_pos: Int
    """Chunked: next undecoded byte (offset from the buffer start)."""
    var req_end: Int
    """Bytes of the current request (head + encoded body) at the buffer start."""
    var status: Int
    var keep_alive: Bool
    var is_head: Bool
    var deadline: Int
    var request_started: Bool
    var requests: Int
    var streaming: Bool
    var streamer: _StreamSpawner
    var stream_chunked: Bool
    var stream_task: RawTask
    var stream_out: ByteBuf
    var flush_return: Int
    """State to resume after S_FLUSH."""
    var tx: TransportOps
    var tx_state: Int
    var h2_probe: Bool
    """Still deciding whether the connection is HTTP/2 (before its first
    request)."""
    var h2: Int
    """The HTTP/2 connection state; for a stream's context, its
    connection's."""
    var h2_slot: Int
    """For an HTTP/2 stream's context, its slot; -1 otherwise."""
    var peer_eof: Bool
    """The peer ended its sending side."""
    var unread: Bool
    """An error was answered before the request was read completely."""
    var shut: Bool
    """Our sending side is ended (lingering close)."""
    var linger_left: Int
    var endpoint: Endpoint
    """What runs the current request (resolved once its head is here)."""
    var head_out: Bool
    """The response head was sent by a `send` (streaming)."""
    var stream_quiet: Bool
    """A streamed response that may not have a body (HEAD, 204, 304):
    `send` sends the head and drops the rest."""
    var body_streamed: Bool
    """The body is read by the handler (`Request.read`), not buffered
    before it runs."""
    var body_done: Bool
    """Every body byte was received (streamed) or handed out (buffered)."""
    var cl_left: Int
    """Streamed Content-Length body: bytes not yet received."""
    var raw_pos: Int
    """Streamed body: offset of the first byte not yet decoded."""
    var chunk_len: Int
    """The last `Request.read` chunk: bytes at the end of the head."""
    var dec_base: Int
    """`Request.read_body` of a chunked body: the decoder's output base."""
    var continue_due: Bool
    """`Expect: 100-continue` to answer when the handler first reads."""
    var params: List[Int]
    """Path parameters (`Request.add_param`): name address, name length,
    value address, value length; a value inside the input buffer is kept
    as an offset (flagged by a negative length) as the buffer can move."""
    var task: RawTask
    """This connection's own task (cancelled to close it while draining)."""
    var reg: Int
    """Index in its context's `conns`, or -1 (HTTP/2 stream contexts)."""

    def __init__(out self, src: Int, gen: Int, ctx: Int, tx: TransportOps, tx_state: Int):
        self.src = src
        self.gen = gen
        self.ctx = ctx
        self.tx = tx
        self.tx_state = tx_state
        self.inbuf = ByteBuf(4096)
        self.out = ByteBuf(4096)
        self.resp_headers = ByteBuf(256)
        self.resp_body = ByteBuf(1024)
        self.head = RequestHead()
        self.dec = ChunkedDecoder()
        self.state = S_HEAD
        self.scan = 0
        self.body_len = 0
        self.body_pos = 0
        self.req_end = 0
        self.status = 200
        self.keep_alive = True
        self.is_head = False
        self.deadline = -1
        self.request_started = False
        self.requests = 0
        self.streaming = False
        self.streamer = _no_stream
        self.stream_chunked = True
        self.stream_task = RawTask(0, 0)
        self.stream_out = ByteBuf(256)
        self.flush_return = S_HEAD
        self.h2_probe = False
        self.h2 = 0
        self.h2_slot = -1
        self.peer_eof = False
        self.unread = False
        self.shut = False
        self.linger_left = 0
        self.endpoint = Endpoint.call(_no_handler)
        self.head_out = False
        self.stream_quiet = False
        self.body_streamed = False
        self.body_done = False
        self.cl_left = 0
        self.raw_pos = 0
        self.chunk_len = 0
        self.dec_base = 0
        self.continue_due = False
        self.params = List[Int]()
        self.task = RawTask(0, 0)
        self.reg = -1


comptime ConnPtr = Pointer[Conn, MutUntrackedOrigin]


@always_inline
def _conn(addr: Int) -> ConnPtr:
    return ConnPtr(unsafe_from_address=addr)


@always_inline
def _ctx(addr: Int) -> CtxPtr:
    return CtxPtr(unsafe_from_address=addr)


# --------------------------------------------------------------------------
# Request / Response handles (valid only during the handler call)
# --------------------------------------------------------------------------


@always_inline
def _view(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
            length=n,
        )
    )


@fieldwise_init
struct Request(TrivialRegisterPassable):
    """The request being handled. Returned views point into the connection's
    input buffer and must not be kept after the handler returns."""

    var _c: Int

    @always_inline
    def _base(self) -> Int:
        return _conn(self._c)[].inbuf.ptr()

    def method(self) -> StringSpan[ImmUntrackedOrigin]:
        var c = _conn(self._c)
        return _view(self._base() + c[].head.method_off, c[].head.method_len)

    def target(self) -> StringSpan[ImmUntrackedOrigin]:
        """The request target as sent (path and query)."""
        var c = _conn(self._c)
        return _view(self._base() + c[].head.target_off, c[].head.target_len)

    def path(self) -> StringSpan[ImmUntrackedOrigin]:
        var c = _conn(self._c)
        var p = self._base() + c[].head.target_off
        var n = c[].head.target_len
        var i = 0
        var bp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
        while i < n and bp[unsafe_offset=i] != UInt8(ord("?")):
            i += 1
        return _view(p, i)

    def query(self) -> StringSpan[ImmUntrackedOrigin]:
        var c = _conn(self._c)
        var p = self._base() + c[].head.target_off
        var n = c[].head.target_len
        var i = 0
        var bp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
        while i < n and bp[unsafe_offset=i] != UInt8(ord("?")):
            i += 1
        if i >= n:
            return _view(p, 0)
        return _view(p + i + 1, n - i - 1)

    def version_minor(self) -> Int:
        """1 for HTTP/1.1 and HTTP/2, 0 for HTTP/1.0."""
        return _conn(self._c)[].head.version_minor

    def is_http2(self) -> Bool:
        return _conn(self._c)[].h2_slot >= 0

    def header_count(self) -> Int:
        return _conn(self._c)[].head.header_count()

    def header_name(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        var c = _conn(self._c)
        return _view(self._base() + c[].head.headers[4 * i], c[].head.headers[4 * i + 1])

    def header_value(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        var c = _conn(self._c)
        return _view(self._base() + c[].head.headers[4 * i + 2], c[].head.headers[4 * i + 3])

    def header(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """First field value with this name (case-insensitive), else empty."""
        var c = _conn(self._c)
        var base = self._base()
        var i = 0
        while i < c[].head.header_count():
            if eq_ignore_case(base + c[].head.headers[4 * i], c[].head.headers[4 * i + 1], name):
                return _view(base + c[].head.headers[4 * i + 2], c[].head.headers[4 * i + 3])
            i += 1
        return _view(base, 0)

    def has_header(self, name: StringSpan) -> Bool:
        var c = _conn(self._c)
        var base = self._base()
        var i = 0
        while i < c[].head.header_count():
            if eq_ignore_case(base + c[].head.headers[4 * i], c[].head.headers[4 * i + 1], name):
                return True
            i += 1
        return False

    def body(self) -> StringSpan[ImmUntrackedOrigin]:
        """The (de-chunked) request body. Bytes, viewed as a string span."""
        var c = _conn(self._c)
        return _view(self._base() + c[].head.head_len, c[].body_len)

    def body_len(self) -> Int:
        return _conn(self._c)[].body_len

    def body_ptr(self) -> Int:
        var c = _conn(self._c)
        return self._base() + c[].head.head_len

    def read(self) -> BodyRead:
        """Awaitable: the next piece of the body (async handlers). Returns
        how many bytes `chunk()` now holds, 0 at the end of the body, or a
        negative error: the client went away or reset the stream, a read
        timed out (`request_timeout_ms` without progress), the task was
        cancelled, or chunked framing was malformed (-400). Each call
        replaces the previous chunk. A synchronous handler's (buffered)
        body comes back whole, as one chunk.

            while True:
                var n = __await req.read()
                if n <= 0:
                    break
                ...  # req.chunk()
        """
        return BodyRead(self._c, False)

    def read_body(self) -> BodyRead:
        """Awaitable: read the rest of the body into `body()` (async
        handlers). Returns 0, -413 if it is longer than `max_body` (then
        answer 413: the connection closes afterwards), or an error as for
        `read`. A buffered body is already there: 0."""
        return BodyRead(self._c, True)

    def chunk(self) -> StringSpan[ImmUntrackedOrigin]:
        """The bytes of the last `read` (valid until the next read)."""
        var c = _conn(self._c)
        return _view(self._base() + c[].head.head_len, c[].chunk_len)

    def param(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """A path parameter the application recorded (`add_param`; the
        router's `:name` segments), else empty."""
        var c = _conn(self._c)
        var k = 0
        while k < len(c[].params):
            if c[].params[k + 1] == name.byte_length() and _same_bytes(c[].params[k], Int(name.unsafe_ptr()), c[].params[k + 1]):
                var n = c[].params[k + 3]
                if n < 0:
                    return _view(self._base() + c[].params[k + 2], -n - 1)
                return _view(c[].params[k + 2], n)
            k += 4
        return _view(self._base(), 0)

    def add_param(self, name: StringSpan, value: StringSpan):
        """Record a path parameter for `param`. `name` must stay valid as
        long as the server runs (an application's own strings); `value`
        is usually a view of `path()`."""
        var c = _conn(self._c)
        var v = Int(value.unsafe_ptr())
        var n = value.byte_length()
        c[].params.append(Int(name.unsafe_ptr()))
        c[].params.append(name.byte_length())
        var base = self._base()
        if v >= base and v + n <= base + c[].inbuf.cap:
            c[].params.append(v - base)
            c[].params.append(-n - 1)
        else:
            c[].params.append(v)
            c[].params.append(n)


def _same_bytes(a: Int, b: Int, n: Int) -> Bool:
    var pa = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=a)
    var pb = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b)
    var i = 0
    while i < n:
        if pa[unsafe_offset=i] != pb[unsafe_offset=i]:
            return False
        i += 1
    return True


struct BodyRead:
    var c: Int
    var all: Bool

    def __init__(out self, c: Int, all: Bool):
        self.c = c
        self.all = all

    @always_inline
    def __await__(self) -> Int:
        var code = _body_step(self.c, self.all, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_conn_executor(self.c)))
            code = _body_step(self.c, self.all, True)
        return code


@always_inline
def _safe_field_bytes(s: StringSpan, name: Bool) -> Bool:
    """No CR/LF/NUL (response splitting); names must be tokens."""
    for b in s.as_bytes():
        if b == UInt8(13) or b == UInt8(10) or b == UInt8(0):
            return False
        if name and (b <= UInt8(32) or b == UInt8(ord(":")) or b >= UInt8(127)):
            return False
    return s.byte_length() > 0 or not name


@fieldwise_init
struct Response(TrivialRegisterPassable):
    """The response being built. Content-Length, Date and Connection are
    added by the server."""

    var _c: Int

    def status(self, code: Int):
        if code >= 200 and code <= 999:
            _conn(self._c)[].status = code

    def header(self, name: StringSpan, value: StringSpan):
        """Add a response field. Fields containing CR/LF/NUL (or a non-token
        name) are dropped: they would allow response splitting."""
        if not _safe_field_bytes(name, True) or not _safe_field_bytes(value, False):
            return
        if eq_ignore_case(Int(name.unsafe_ptr()), name.byte_length(), "content-length"):
            return  # always computed by the server
        var c = _conn(self._c)
        c[].resp_headers.append_str(name)
        c[].resp_headers.append_str(": ")
        c[].resp_headers.append_str(value)
        c[].resp_headers.append_str("\r\n")

    def text(self, s: StringSpan):
        """Replace the body."""
        var c = _conn(self._c)
        c[].resp_body.clear()
        c[].resp_body.append_str(s)

    def write(self, s: StringSpan):
        """Append to the body."""
        _conn(self._c)[].resp_body.append_str(s)

    def write_bytes(self, addr: Int, n: Int):
        _conn(self._c)[].resp_body.append(addr, n)

    def close_connection(self):
        """Close the connection after this response (HTTP/2: GOAWAY, and
        the connection closes once its other streams have finished)."""
        _conn(self._c)[].keep_alive = False

    def stream[producer: Streamer](self):
        """Send the body incrementally: after this handler returns, the head
        is sent and `producer(Stream)` runs as a task on this worker (with
        HTTP/2, one per stream, sending as DATA frames within the stream's
        flow-control window). Any body set with `text`/`write` is sent
        first:

            res.stream[ticker]()

        For synchronous handlers; an async handler sends itself (`send`).
        """
        var c = _conn(self._c)
        if c[].endpoint.is_task():
            return
        c[].streaming = True
        c[].streamer = _spawn_stream[producer]

    def send(self, text: StringSpan) -> StreamSend:
        """Awaitable (async handlers): send `text` as the next piece of the
        body. The first call sends the head: the status and fields set so
        far, chunked transfer coding on HTTP/1.1 (HTTP/1.0: the body ends
        when the connection closes), and any body set with `text`/`write`
        as the first piece; `send("")` sends just the head. Returns 0, or a
        negative error (the client went away, the stream was reset): stop
        then and return nonzero."""
        return StreamSend(self._c, Int(text.unsafe_ptr()), text.byte_length())

    def send_bytes(self, addr: Int, n: Int) -> StreamSend:
        return StreamSend(self._c, addr, n)


@fieldwise_init
struct Stream(TrivialRegisterPassable):
    """Handle given to a streaming producer (see `Response.stream`)."""

    var _c: Int

    def send(self, text: StringSpan) -> StreamSend:
        """Awaitable: send `text` as the next piece of the body. Returns 0,
        or a negative error (e.g. the client went away): stop producing then.
        """
        return StreamSend(self._c, Int(text.unsafe_ptr()), text.byte_length())

    def send_bytes(self, addr: Int, n: Int) -> StreamSend:
        return StreamSend(self._c, addr, n)

    def request(self) -> Request:
        """The request being answered (valid until the producer returns)."""
        return Request(self._c)


struct StreamSend:
    var c: Int
    var data: Int
    var n: Int

    def __init__(out self, c: Int, data: Int, n: Int):
        self.c = c
        self.data = data
        self.n = n

    @always_inline
    def __await__(self) -> Int:
        # The bytes are copied into the connection by the first step (before
        # any suspension), so the caller's buffer may be a temporary.
        var code = _stream_send_step(self.c, self.data, self.n, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_conn_executor(self.c)))
            code = _stream_send_step(self.c, self.data, self.n, True)
        return code


# --------------------------------------------------------------------------
# Socket helpers (synchronous; used only inside the step function)
# --------------------------------------------------------------------------


def _recv(c: ConnPtr, want: Int) -> Int:
    """Read into the input buffer: bytes read, 0 at EOF, IO_PENDING, or an
    error code. Waits (with the connection's deadline) when the transport
    needs the socket ready, except that it returns _NEED_FLUSH instead of
    waiting for input while responses to pipelined requests are still
    pending: those go out before any read wait."""
    c[].inbuf.reserve(want)
    var n = c[].tx.recv(c[].src, c[].gen, c[].tx_state, c[].inbuf.write_ptr(), c[].inbuf.writable())
    if n > 0:
        c[].inbuf.commit(n)
        return n
    if n == WANT_READ:
        if c[].out.readable() > 0:
            return _NEED_FLUSH
        return io_begin_wait[False](c[].src, c[].deadline)
    if n == WANT_WRITE:
        return io_begin_wait[True](c[].src, c[].deadline)
    return n  # 0 (end of input) or an error code


def _send_buf(c: ConnPtr, b: Pointer[ByteBuf, MutUntrackedOrigin]) -> Int:
    """Send a buffer's pending bytes: 1 when everything is sent, IO_PENDING,
    or an error code."""
    while True:
        var left = b[].readable()
        if left == 0:
            return 1
        var n = c[].tx.send(c[].src, c[].gen, c[].tx_state, b[].read_ptr(), left)
        if n >= 0:
            b[].consume(n)
        elif n == WANT_WRITE:
            return io_begin_wait[True](c[].src, c[].deadline)
        elif n == WANT_READ:
            return io_begin_wait[False](c[].src, c[].deadline)
        else:
            return n


@always_inline
def _send_out(c: ConnPtr) -> Int:
    return _send_buf(c, Pointer(to=c[].out).unsafe_origin_cast[MutUntrackedOrigin]())


@no_inline
def _conn_executor(ca: Int) -> Int:
    return _ctx(_conn(ca)[].ctx)[].executor


@no_inline
def _stream_send_step(ca: Int, data: Int, n: Int, resumed: Bool) -> Int:
    """One step of `Stream.send`: 0 when sent, IO_PENDING, or an error."""
    var c = _conn(ca)
    if c[].h2_slot >= 0:
        return h2_stream_send(ca, data, n, resumed)
    if resumed:
        var w = io_wake_check(_ctx(c[].ctx)[].executor)
        if w != 0:
            return w
    else:
        c[].stream_out.clear()
        if not c[].head_out:
            # An async handler's first send: the head goes first.
            _begin_streamed_response(c)
            c[].stream_out.append(c[].out.read_ptr(), c[].out.readable())
            c[].out.clear()
        elif n <= 0 or c[].stream_quiet:
            return 0  # an empty chunk would terminate the body
        if n > 0 and not c[].stream_quiet:
            if c[].stream_chunked:
                c[].stream_out.append_hex(n)
                c[].stream_out.append_str("\r\n")
                c[].stream_out.append(data, n)
                c[].stream_out.append_str("\r\n")
            else:
                c[].stream_out.append(data, n)
        c[].deadline = _now_ns(c) + _ctx(c[].ctx)[].config.write_timeout_ms * 1_000_000
    var r = _send_buf(c, Pointer(to=c[].stream_out).unsafe_origin_cast[MutUntrackedOrigin]())
    if r == 1:
        return 0
    return r


comptime _NO_LIMIT = 1 << 62


@no_inline
def _body_step(ca: Int, all: Bool, resumed: Bool) -> Int:
    """One step of `Request.read` (`all`: `read_body`): see there for the
    results; IO_PENDING to wait."""
    var c = _conn(ca)
    if not c[].body_streamed:
        # Buffered before the handler ran: the whole body is one chunk.
        if all or c[].body_done:
            c[].chunk_len = 0
            return 0
        c[].body_done = True
        c[].chunk_len = c[].body_len
        return c[].body_len
    if c[].h2_slot >= 0:
        return h2_body_step(ca, all, resumed)
    if resumed:
        var w = io_wake_check(_ctx(c[].ctx)[].executor)
        if w != 0:
            return w
    var hl = c[].head.head_len
    var cfg = _ctx(c[].ctx)[].config
    if not resumed:
        _drop_chunk(c)
        if all:
            c[].body_len = 0
            c[].dec_base = hl - c[].dec.body_len
            if not c[].head.chunked and c[].cl_left > cfg.max_body:
                return -413
    while True:
        if c[].out.readable() > 0:
            # The 100 Continue owed to the client before it sends the body.
            var s = _send_out(c)
            if s != 1:
                return s
            c[].out.clear()
        if c[].body_done:
            return 0
        var p = c[].inbuf.read_ptr()
        var end = c[].inbuf.readable()
        if c[].head.chunked:
            var before = c[].dec.body_len
            var dst = c[].dec_base if all else hl - before
            var r = c[].dec.feed(p, dst, c[].raw_pos, end, _NO_LIMIT)
            if r < 0:
                return r
            c[].raw_pos = r
            var n = c[].dec.body_len - before
            if c[].dec.done():
                c[].body_done = True
                c[].req_end = r
            if all:
                c[].body_len += n
                if c[].body_len > cfg.max_body:
                    return -413
            elif n > 0:
                c[].chunk_len = n
                return n
        else:
            var n = min(end - c[].raw_pos, c[].cl_left)
            c[].cl_left -= n
            c[].raw_pos += n
            if c[].cl_left == 0:
                c[].body_done = True
                c[].req_end = c[].raw_pos
            if all:
                c[].body_len += n
            elif n > 0:
                c[].chunk_len = n
                return n
        if c[].body_done:
            return 0
        if c[].continue_due:
            c[].continue_due = False
            c[].out.append_str("HTTP/1.1 100 Continue\r\n\r\n")
            continue
        c[].deadline = _now_ns(c) + cfg.request_timeout_ms * 1_000_000
        var got = _recv(c, 16384)
        if got == IO_PENDING:
            return IO_PENDING
        if got == 0:
            c[].peer_eof = True
            return ERR_CLOSED
        if got < 0:
            return got


def _drop_chunk(c: ConnPtr):
    """Forget the last chunk handed out: undecoded bytes move down to the
    end of the head."""
    var hl = c[].head.head_len
    var gap = c[].raw_pos - hl
    if gap <= 0:
        c[].chunk_len = 0
        return
    var base = c[].inbuf.ptr()
    var n = c[].inbuf.end - c[].raw_pos
    if n > 0:
        unsafe_memmove(
            dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base + hl),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=base + c[].raw_pos),
            count=n,
        )
    c[].inbuf.end -= gap
    c[].raw_pos = hl
    c[].chunk_len = 0
    if c[].body_done:
        c[].req_end -= gap


def _finish_body(c: ConnPtr) -> Bool:
    """After an async handler: whether the request's body is complete, so
    the connection can go on to the next request. The part the handler
    didn't read is skipped if it is already buffered; otherwise the
    connection closes (lingering)."""
    if not c[].body_streamed or c[].body_done:
        return True
    var end = c[].inbuf.readable()
    if c[].head.chunked:
        var r = c[].dec.feed(c[].inbuf.read_ptr(), c[].raw_pos - c[].dec.body_len, c[].raw_pos, end, _NO_LIMIT)
        if r < 0 or not c[].dec.done():
            return False
        c[].req_end = r
    else:
        if end - c[].raw_pos < c[].cl_left:
            return False
        c[].req_end = c[].raw_pos + c[].cl_left
    c[].body_done = True
    return True


@always_inline
def _now_ns(c: ConnPtr) -> Int:
    return exec_at(_ctx(c[].ctx)[].executor)[].now()


# --------------------------------------------------------------------------
# Response assembly
# --------------------------------------------------------------------------


def _begin_response(c: ConnPtr, code: Int):
    """Start a response in `out`, after any pipelined responses still
    pending there."""
    var ctx = _ctx(c[].ctx)
    ctx[].date.refresh(unix_time_seconds())
    c[].out.append_str("HTTP/1.1 ")
    c[].out.append_int(code)
    c[].out.append_byte(UInt8(ord(" ")))
    c[].out.append_str(reason_phrase(code))
    c[].out.append_str("\r\n")
    c[].out.append(ctx[].date.line.read_ptr(), ctx[].date.line.readable())


def _assemble(c: ConnPtr):
    var code = c[].status
    _begin_response(c, code)
    var bodyless = code == 204 or code == 304 or code < 200
    if not bodyless:
        c[].out.append_str("Content-Length: ")
        c[].out.append_int(c[].resp_body.readable())
        c[].out.append_str("\r\n")
    if not c[].keep_alive:
        c[].out.append_str("Connection: close\r\n")
    elif c[].head.version_minor == 0:
        c[].out.append_str("Connection: keep-alive\r\n")
    c[].out.append(c[].resp_headers.read_ptr(), c[].resp_headers.readable())
    c[].out.append_str("\r\n")
    if not bodyless and not c[].is_head:
        c[].out.append(c[].resp_body.read_ptr(), c[].resp_body.readable())


@no_inline
def _stream_result(t: RawTask) -> Bool:
    """Whether the finished producer returned 0."""
    from mojo_http.runtime.task import rec_at

    var r = rec_at(t.rec)
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=r[].cell)[] == 0


def _assemble_stream_head(c: ConnPtr):
    """Head for a streamed body; any body already set becomes the first
    piece. HTTP/1.1 uses chunked coding, 1.0 a close-delimited body."""
    _begin_response(c, c[].status)
    c[].stream_chunked = c[].head.version_minor == 1
    if c[].stream_chunked:
        c[].out.append_str("Transfer-Encoding: chunked\r\n")
    else:
        c[].keep_alive = False
    if not c[].keep_alive:
        c[].out.append_str("Connection: close\r\n")
    c[].out.append(c[].resp_headers.read_ptr(), c[].resp_headers.readable())
    c[].out.append_str("\r\n")
    var first = c[].resp_body.readable()
    if first > 0 and not c[].is_head:
        if c[].stream_chunked:
            c[].out.append_hex(first)
            c[].out.append_str("\r\n")
            c[].out.append(c[].resp_body.read_ptr(), first)
            c[].out.append_str("\r\n")
        else:
            c[].out.append(c[].resp_body.read_ptr(), first)


def _begin_streamed_response(c: ConnPtr):
    """An async handler's first `send`: its head (and any body it set) into
    `out`. A response that may have no body (HEAD, 204, 304, 1xx) gets the
    head alone and later sends are dropped."""
    c[].head_out = True
    c[].streaming = True
    var code = c[].status
    if code == 204 or code == 304 or code < 200:
        c[].stream_quiet = True
        c[].stream_chunked = False
        c[].resp_body.clear()
        _assemble(c)
        return
    c[].stream_quiet = c[].is_head
    _assemble_stream_head(c)


def _error_response(c: ConnPtr, code: Int):
    """Queue a minimal error response and close afterwards."""
    c[].keep_alive = False
    c[].unread = True
    c[].status = code
    c[].is_head = False
    c[].resp_headers.clear()
    c[].resp_headers.append_str("Content-Type: text/plain\r\n")
    c[].resp_body.clear()
    c[].resp_body.append_int(code)
    c[].resp_body.append_byte(UInt8(ord(" ")))
    c[].resp_body.append_str(reason_phrase(code))
    c[].resp_body.append_str("\n")
    _assemble(c)
    c[].deadline = _now_ns(c) + _ctx(c[].ctx)[].config.write_timeout_ms * 1_000_000
    c[].state = S_WRITE


def _dispatch(ca: Int):
    var c = _conn(ca)
    var ctx = _ctx(c[].ctx)
    c[].status = 200
    c[].resp_headers.clear()
    c[].resp_body.clear()
    c[].endpoint._call(Request(ca), Response(ca))
    _count_request(c)
    c[].deadline = _now_ns(c) + ctx[].config.write_timeout_ms * 1_000_000
    var code = c[].status
    if c[].streaming and not (code == 204 or code == 304):
        _assemble_stream_head(c)
        if c[].is_head:
            c[].streaming = False  # the head is the whole HEAD response
            c[].state = S_WRITE
        else:
            c[].state = S_STREAM_HEAD
    else:
        c[].streaming = False
        _assemble(c)
        c[].state = S_WRITE


def _count_request(c: ConnPtr):
    var ctx = _ctx(c[].ctx)
    c[].requests += 1
    ctx[].requests += 1
    var limit = ctx[].config.max_requests_per_conn
    if limit > 0 and c[].requests >= limit:
        c[].keep_alive = False


def _resolve_endpoint(ca: Int):
    """Ask the application what runs this request (its head is parsed)."""
    var c = _conn(ca)
    var ctx = _ctx(c[].ctx)
    c[].params.clear()
    c[].endpoint = ctx[].resolve(ctx[].app, Request(ca))
    if ctx[].draining:
        c[].keep_alive = False


def _begin_task(c: ConnPtr, end: Int, avail: Int):
    """Set up an async handler's request: its body stays unread, for the
    handler's `Request.read`."""
    var h = Pointer(to=c[].head)
    c[].body_streamed = True
    c[].body_len = 0
    c[].chunk_len = 0
    c[].raw_pos = end
    c[].cl_left = 0
    c[].dec.reset()
    c[].body_done = not h[].has_body()
    if c[].body_done:
        c[].req_end = end
    else:
        if not h[].chunked:
            c[].cl_left = h[].content_length
        c[].continue_due = h[].expect_continue and avail <= end
    c[].status = 200
    c[].resp_headers.clear()
    c[].resp_body.clear()
    c[].head_out = False
    c[].stream_quiet = False
    c[].streaming = False
    c[].state = S_SPAWN
    if c[].out.readable() > 0:
        _begin_flush(c)  # earlier pipelined responses go out first


def _task_done(c: ConnPtr, ok: Bool):
    """An async handler returned: finish its response."""
    _count_request(c)
    if _ctx(c[].ctx)[].draining:
        c[].keep_alive = False
    if not _finish_body(c):
        c[].keep_alive = False
        c[].unread = True
    c[].deadline = _now_ns(c) + _ctx(c[].ctx)[].config.write_timeout_ms * 1_000_000
    if c[].head_out:
        c[].streaming = False
        if not ok or not (c[].stream_chunked or c[].stream_quiet):
            c[].keep_alive = False  # failed, or a close-delimited body
        if ok and c[].stream_chunked and not c[].stream_quiet:
            c[].out.append_str("0\r\n\r\n")
        c[].state = S_WRITE
    elif not ok:
        _error_response(c, 500)
    else:
        c[].streaming = False
        _assemble(c)
        c[].state = S_WRITE


def _start_next_request(c: ConnPtr):
    """Drop the finished request's bytes; pipelined bytes move to the front
    so every request head starts at offset 0."""
    c[].inbuf.consume(c[].req_end)
    c[].inbuf.compact()
    c[].head.reset()
    c[].dec.reset()
    c[].scan = 0
    c[].body_len = 0
    c[].body_pos = 0
    c[].req_end = 0
    c[].is_head = False
    c[].streaming = False
    c[].streamer = _no_stream
    c[].stream_task = RawTask(0, 0)
    c[].head_out = False
    c[].stream_quiet = False
    c[].body_streamed = False
    c[].body_done = False
    c[].chunk_len = 0
    c[].cl_left = 0
    c[].continue_due = False
    c[].request_started = c[].inbuf.readable() > 0
    _set_read_deadline(c)
    c[].state = S_HEAD


def _set_read_deadline(c: ConnPtr):
    """Request timeout once the next request's first byte is here, idle
    timeout before that."""
    var cfg = _ctx(c[].ctx)[].config
    var now = _now_ns(c)
    if c[].request_started:
        c[].deadline = now + cfg.request_timeout_ms * 1_000_000
    else:
        c[].deadline = now + cfg.idle_timeout_ms * 1_000_000


def _begin_flush(c: ConnPtr):
    """Send the pending responses (write timeout), then resume reading."""
    c[].flush_return = c[].state
    c[].deadline = _now_ns(c) + _ctx(c[].ctx)[].config.write_timeout_ms * 1_000_000
    c[].state = S_FLUSH


def _on_eof(c: ConnPtr):
    """The peer finished sending: answer what it already sent, then close."""
    c[].peer_eof = True
    if c[].out.readable() > 0:
        c[].keep_alive = False
        c[].deadline = _now_ns(c) + _ctx(c[].ctx)[].config.write_timeout_ms * 1_000_000
        c[].state = S_WRITE
    else:
        c[].state = S_CLOSE


# --------------------------------------------------------------------------
# The connection state machine
# --------------------------------------------------------------------------


def _h2_probe(c: ConnPtr) -> Int:
    """Before the first request: 1 if the connection is HTTP/2 (ALPN chose
    h2, or the bytes so far are the preface), -1 if it isn't, 0 if it can't
    be told yet."""
    var proto = c[].tx.protocol(c[].tx_state)
    if proto == PROTO_H2:
        return 1
    if proto == PROTO_HTTP11:
        return -1
    var avail = c[].inbuf.readable()
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=c[].inbuf.read_ptr())
    var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(PREFACE.ptr()))
    for i in range(min(avail, PREFACE_LEN)):
        if p[unsafe_offset=i] != q[unsafe_offset=i]:
            return -1
    return 1 if avail >= PREFACE_LEN else 0


def _begin_linger(c: ConnPtr):
    """After the last response: if input may be left unread, end our side
    and drop input until the peer closes (LINGER_NS, LINGER_BYTES; RFC 9112
    9.6). Closing with it unread (an upload answered with 413, requests
    pipelined behind a `Connection: close`) would reset the connection and
    throw away the end of the response. Like Go and nginx, only then: a
    plain close after a request read completely, with nothing behind it
    buffered or waiting in the socket, closes at once (lingering every
    time cost 12-20% more server CPU per connection, one request each, on
    one worker)."""
    var maybe_unread = c[].unread or c[].inbuf.readable() > c[].req_end or src_at(c[].src)[].readable
    if c[].peer_eof or not maybe_unread:
        c[].state = S_CLOSE
        return
    c[].inbuf.clear()
    c[].linger_left = LINGER_BYTES
    c[].deadline = _now_ns(c) + LINGER_NS
    c[].state = S_LINGER


def _on_wait_failure(c: ConnPtr, code: Int):
    """A wait ended by timeout, cancellation or an I/O error."""
    if c[].state == S_STREAM_WAIT or c[].state == S_TASK_WAIT:
        # The producer (or handler) task still uses this connection: never
        # abandon it. Cancel it and keep waiting for it to return.
        raw_cancel(c[].stream_task)
        return
    if code == ERR_TIMED_OUT and c[].state == S_HEAD and c[].request_started:
        _error_response(c, 408)
    elif code == ERR_TIMED_OUT and c[].state == S_BODY:
        _error_response(c, 408)
    else:
        c[].state = S_CLOSE  # idle timeout, cancellation, reset, write timeout


@no_inline
def _conn_step(ca: Int, resumed: Bool) -> Int:
    """Advance the connection. IO_PENDING to suspend; 0 when finished."""
    var c = _conn(ca)
    if c[].state == S_H2:
        return h2_step(ca, resumed)
    var ex = _ctx(c[].ctx)[].executor
    if resumed:
        var w = io_wake_check(ex)
        if w != 0:
            _on_wait_failure(c, w)
    var cfg = _ctx(c[].ctx)[].config
    while True:
        var st = c[].state
        if st == S_HEAD:
            var p = c[].inbuf.read_ptr()
            var avail = c[].inbuf.readable()
            var undecided = False
            if c[].h2_probe:
                var proto = _h2_probe(c)
                if proto > 0:
                    c[].h2_probe = False
                    c[].state = S_H2
                    return h2_step(ca, False)
                undecided = proto == 0
                c[].h2_probe = undecided
            var end = -1 if undecided else find_head_end(p, avail, c[].scan)
            if end < 0:
                if avail >= cfg.max_head:
                    _error_response(c, 431)
                    continue
                c[].scan = 0 if undecided else (avail - 3 if avail > 3 else 0)
                var r = _recv(c, 4096)
                if r == IO_PENDING:
                    return IO_PENDING
                if r == _NEED_FLUSH:
                    _begin_flush(c)
                    continue
                if r > 0 and not c[].request_started:
                    c[].request_started = True
                    c[].deadline = _now_ns(c) + cfg.request_timeout_ms * 1_000_000
                if r == 0:
                    _on_eof(c)  # clean between requests
                elif r < 0:
                    _on_wait_failure(c, r)
                continue
            if end > cfg.max_head:
                _error_response(c, 431)  # whole head arrived in one read
                continue
            var code = parse_complete_head(p, end, c[].head)
            if code < 0:
                _error_response(c, -code)
                continue
            var h = Pointer(to=c[].head)
            c[].keep_alive = h[].keep_alive
            c[].is_head = eq_ignore_case(p + h[].method_off, h[].method_len, "HEAD")
            c[].req_end = end
            _resolve_endpoint(ca)
            if c[].endpoint.is_task():
                _begin_task(c, end, avail)
                continue
            if h[].content_length > cfg.max_body:
                _error_response(c, 413)
                continue
            if h[].has_body():
                c[].body_pos = end
                var have_body = avail > end
                if h[].expect_continue and not have_body:
                    # Queued behind any pending pipelined responses.
                    c[].out.append_str("HTTP/1.1 100 Continue\r\n\r\n")
                    c[].state = S_CONTINUE
                else:
                    c[].state = S_BODY
            else:
                c[].body_len = 0
                c[].state = S_DISPATCH
        elif st == S_CONTINUE:
            var r = _send_out(c)
            if r == IO_PENDING:
                return IO_PENDING
            if r < 0:
                c[].state = S_CLOSE
            else:
                c[].out.clear()
                c[].state = S_BODY
        elif st == S_BODY:
            var hl = c[].head.head_len
            if c[].head.chunked:
                var total = c[].inbuf.readable()
                var r = c[].dec.feed(c[].inbuf.read_ptr(), hl, c[].body_pos, total, cfg.max_body)
                if r < 0:
                    _error_response(c, -r)
                    continue
                c[].body_pos = r
                if r - hl > 2 * cfg.max_body + 65536:
                    # Framing overhead (tiny chunks, long extensions) also
                    # occupies the buffer until the request completes.
                    _error_response(c, 413)
                    continue
                if c[].dec.done():
                    c[].body_len = c[].dec.body_len
                    c[].req_end = r
                    c[].state = S_DISPATCH
                    continue
            else:
                var cl = c[].head.content_length
                if c[].inbuf.readable() - hl >= cl:
                    c[].body_len = cl
                    c[].req_end = hl + cl
                    c[].state = S_DISPATCH
                    continue
            # Need more body bytes (the head stays at offset 0: reserve only
            # grows, it never compacts a buffer whose read cursor is 0).
            var want = 16384
            if not c[].head.chunked:
                want = c[].head.content_length - (c[].inbuf.readable() - hl)
            var r = _recv(c, want)
            if r == IO_PENDING:
                return IO_PENDING
            if r == _NEED_FLUSH:
                _begin_flush(c)
            elif r == 0:
                _on_eof(c)  # peer gave up mid-body; earlier answers still go out
            elif r < 0:
                _on_wait_failure(c, r)
        elif st == S_DISPATCH:
            _dispatch(ca)
        elif st == S_STREAM_HEAD:
            var r = _send_out(c)
            if r == IO_PENDING:
                return IO_PENDING
            if r < 0:
                c[].state = S_CLOSE
                continue
            c[].out.clear()
            c[].head_out = True
            c[].stream_task = c[].streamer(Stream(ca))
            c[].state = S_STREAM_WAIT
        elif st == S_STREAM_WAIT:
            if not raw_join_step(c[].stream_task):
                return IO_PENDING
            var ok = _stream_result(c[].stream_task)
            raw_release[Int](c[].stream_task)
            c[].stream_task = RawTask(0, 0)
            c[].streaming = False
            if not ok:
                c[].keep_alive = False
            if c[].stream_chunked and ok:
                c[].out.append_str("0\r\n\r\n")
            else:
                c[].keep_alive = False  # close-delimited (HTTP/1.0) or failed
            c[].deadline = _now_ns(c) + cfg.write_timeout_ms * 1_000_000
            c[].state = S_WRITE
        elif st == S_WRITE:
            if (
                c[].keep_alive
                and c[].inbuf.readable() > c[].req_end
                and c[].out.readable() < _COALESCE_MAX
            ):
                # The next pipelined request is already buffered: answer it
                # first and send the responses together. They go out before
                # any wait for input (_recv) or at EOF.
                _start_next_request(c)
            else:
                var r = _send_out(c)
                if r == IO_PENDING:
                    return IO_PENDING
                if r < 0:
                    c[].state = S_CLOSE
                    continue
                if not c[].keep_alive or _ctx(c[].ctx)[].draining:
                    _begin_linger(c)
                    continue
                c[].out.clear()
                _start_next_request(c)
            # Pipelined or back-to-back requests still let others run.
            if io_budget_yield(ex):
                return IO_PENDING
        elif st == S_FLUSH:
            var r = _send_out(c)
            if r == IO_PENDING:
                return IO_PENDING
            if r < 0:
                c[].state = S_CLOSE
                continue
            c[].out.clear()
            _set_read_deadline(c)
            c[].state = c[].flush_return
        elif st == S_SPAWN:
            c[].stream_task = c[].endpoint._spawn(Request(ca), Response(ca))
            c[].state = S_TASK_WAIT
        elif st == S_TASK_WAIT:
            if not raw_join_step(c[].stream_task):
                return IO_PENDING
            var ok = _stream_result(c[].stream_task)
            raw_release[Int](c[].stream_task)
            c[].stream_task = RawTask(0, 0)
            _task_done(c, ok)
        elif st == S_LINGER:
            if not c[].shut:
                var r = c[].tx.shutdown(c[].src, c[].gen, c[].tx_state)
                if r == WANT_READ or r == WANT_WRITE:
                    var w: Int
                    if r == WANT_READ:
                        w = io_begin_wait[False](c[].src, c[].deadline)
                    else:
                        w = io_begin_wait[True](c[].src, c[].deadline)
                    if w == IO_PENDING:
                        return IO_PENDING
                    c[].state = S_CLOSE
                    continue
                if r != 1:
                    c[].state = S_CLOSE
                    continue
                c[].shut = True
            c[].inbuf.clear()
            var r = _recv(c, 16384)
            if r == IO_PENDING:
                return IO_PENDING
            if r > 0 and r < c[].linger_left:
                c[].linger_left -= r
                continue
            c[].state = S_CLOSE  # the peer closed, the budget ran out, or an error
        else:
            c[].tx.close(c[].src, c[].gen, c[].tx_state)
            return 0


# --------------------------------------------------------------------------
# Tasks
# --------------------------------------------------------------------------


@no_inline
def _conn_new(src: Int, gen: Int, ctx: Int) -> Int:
    var cx = _ctx(ctx)
    var tx_state = cx[].tx.open(src, gen, cx[].tx_config)
    var a = alloc(Layout[Conn].single())
    a.unsafe_ptr().unsafe_write(Conn(src, gen, ctx, cx[].tx, tx_state if tx_state > 0 else 0))
    var addr = Int(a^.unsafe_leak())
    var c = _conn(addr)
    var ex = exec_at(cx[].executor)
    cx[].connections += 1
    cx[].holders += 1
    c[].reg = len(cx[].conns)
    cx[].conns.append(addr)
    c[].task = RawTask(ex[].current, rec_at(ex[].current)[].gen)
    c[].h2_probe = cx[].config.h2
    c[].deadline = ex[].now() + cx[].config.idle_timeout_ms * 1_000_000
    if tx_state < 0:
        c[].state = S_CLOSE  # the transport refused the connection
    return addr


@no_inline
def _conn_free(addr: Int):
    var c = _conn(addr)
    var ctx = c[].ctx
    var cx = _ctx(ctx)
    cx[].connections -= 1
    var last = cx[].conns.pop()
    if last != addr:
        cx[].conns[c[].reg] = last
        _conn(last)[].reg = c[].reg
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[Conn].single()))
    if cx[].watch.rec != 0 and cx[].connections == 0:
        _ = exec_at(cx[].executor)[].wake(cx[].watch, WAKE_NOTIFY)
        cx[].watch = WaitToken(0, 0, 0)
    _ctx_release(ctx)


__async def _serve_conn(src: Int, gen: Int, ctx: Int) -> Int:
    var c = _conn_new(src, gen, ctx)
    var code = _conn_step(c, False)
    while code == IO_PENDING:
        suspend_into(io_slot(_ctx(ctx)[].executor))
        code = _conn_step(c, True)
    _conn_free(c)
    return 0


struct _ServeArgs(Movable):
    var fd: Int
    var app: Int
    var resolve: Resolver
    var config: ServerConfig
    var tx: TransportOps
    var tx_config: Int
    """The transport's configuration (a TlsConfig's address, or 0)."""
    var grace_ms: Int
    """Set by `HttpServer.shutdown` before it signals the workers."""
    var accepting: Atomic[Int]
    """Workers still accepting. The last one to stop closes the listening
    socket, so new clients are refused rather than left in the backlog."""
    var fd_closed: Bool

    def __init__(
        out self, fd: Int, app: Int, resolve: Resolver, config: ServerConfig, tx: TransportOps, tx_config: Int, workers: Int
    ):
        self.fd = fd
        self.app = app
        self.resolve = resolve
        self.config = config
        self.tx = tx
        self.tx_config = tx_config
        self.grace_ms = 0
        self.accepting = Atomic[Int](workers)
        self.fd_closed = False


comptime _ArgsPtr = Pointer[_ServeArgs, MutUntrackedOrigin]


@no_inline
def _stop_accepting(args: Int):
    var a = _ArgsPtr(unsafe_from_address=args)
    if a[].accepting.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        SharedListener(a[].fd).close()
        a[].fd_closed = True


@no_inline
def _ctx_new(args: Int) -> Int:
    var a = _ArgsPtr(unsafe_from_address=args)
    var mem = alloc(Layout[ServerCtx].single())
    mem.unsafe_ptr().unsafe_write(
        ServerCtx(a[].app, a[].resolve, a[].config, Int(current_executor()), a[].tx, a[].tx_config, args)
    )
    return Int(mem^.unsafe_leak())


@no_inline
def _ctx_free(addr: Int):
    var p = _ctx(addr)
    if p[].h2_tables != 0:
        h2_tables_free(p[].h2_tables)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[ServerCtx].single()))


@no_inline
def _ctx_release(addr: Int):
    var p = _ctx(addr)
    p[].holders -= 1
    if p[].holders == 0:
        _ctx_free(addr)


@no_inline
def _ctx_start(ctx: Int):
    """The accept loop (the running task) is starting; the supervisor will
    hold the context too."""
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    cx[].accept_task = RawTask(ex[].current, rec_at(ex[].current)[].gen)
    cx[].holders += 1


@no_inline
def _begin_drain(ctx: Int) -> Int:
    """Start a graceful shutdown on this worker; returns its deadline."""
    var cx = _ctx(ctx)
    cx[].draining = True
    raw_cancel(cx[].accept_task)
    var k = 0
    while k < len(cx[].conns):
        _drain_conn(cx[].conns[k])
        k += 1
    return exec_at(cx[].executor)[].now() + _ArgsPtr(unsafe_from_address=cx[].args)[].grace_ms * 1_000_000


def _drain_conn(addr: Int):
    """Idle HTTP/1.1 connections close now; one with a request in progress
    closes after its response (`draining` is checked then); HTTP/2 sends a
    GOAWAY and finishes its streams."""
    var c = _conn(addr)
    if c[].state == S_H2:
        if c[].h2 != 0:
            h2_drain(c[].h2)
        return
    if c[].state == S_HEAD and not c[].request_started and c[].inbuf.readable() == 0 and c[].out.readable() == 0:
        raw_cancel(c[].task)


@no_inline
def _cancel_conns(ctx: Int):
    var cx = _ctx(ctx)
    var k = 0
    while k < len(cx[].conns):
        raw_cancel(_conn(cx[].conns[k])[].task)
        k += 1


@no_inline
def _conns_closed_step(ctx: Int, deadline: Int, resumed: Bool) -> Int:
    """0 once every connection has closed, ERR_TIMED_OUT at the deadline,
    ERR_CANCELLED, or IO_PENDING."""
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    if resumed:
        var w = io_wake_check(cx[].executor)
        if w != 0:
            cx[].watch = WaitToken(0, 0, 0)
            return w
    if cx[].connections == 0:
        return 0
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if deadline <= ex[].now():
        return ERR_TIMED_OUT
    cx[].watch = ex[].begin_wait()
    ex[].arm_timer(deadline, cx[].watch)
    return IO_PENDING


struct _ConnsClosed:
    var ctx: Int
    var deadline: Int

    def __init__(out self, ctx: Int, deadline: Int):
        self.ctx = ctx
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Int:
        var code = _conns_closed_step(self.ctx, self.deadline, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctx(self.ctx)[].executor))
            code = _conns_closed_step(self.ctx, self.deadline, True)
        return code


__async def _http_supervisor(ctx: Int) -> Int:
    """Waits for `HttpServer.shutdown`, drains this worker's connections,
    and cancels those still open when the grace period ends. Under `stop`
    it is cancelled with everything else."""
    var st = __await wait_drain()
    if st.ok():
        var deadline = _begin_drain(ctx)
        var code = __await _ConnsClosed(ctx, deadline)
        if code == ERR_TIMED_OUT:
            _cancel_conns(ctx)
    _ctx_release(ctx)
    return 0


__async def _http_worker(worker: Int, args: Int) -> Int:
    var ctx = _ctx_new(args)
    var l = SharedListener(_ArgsPtr(unsafe_from_address=args)[].fd).attach()
    if l.src == 0:
        _stop_accepting(args)
        _ctx_release(ctx)
        return 1
    _ctx_start(ctx)
    spawn(_http_supervisor(ctx)).detach()
    while True:
        var a = __await l.accept()
        if a.ok():
            spawn(_serve_conn(a.stream.src, a.stream.gen, ctx)).detach()
        elif a.err == ERR_CANCELLED:
            # `stop` (everything is cancelled) or `shutdown` (the
            # supervisor drains the connections). The context lives until
            # its last holder is done.
            l.close()
            _stop_accepting(args)
            _ctx_release(ctx)
            return 0
        else:
            _ = __await sleep_ms(10)  # EMFILE etc.: back off


def _free_app[A: App](addr: Int):
    var p = Pointer[A, MutUntrackedOrigin](unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[A].single()))


struct HttpServer(Movable):
    """A running server: `start` returns immediately; `shutdown` (graceful)
    or `stop` (at once), then `join`, end it."""

    var listener: SharedListener
    var group: WorkerGroup
    var _port: Int
    var _args: Int
    var _app: Int
    var _app_free: def(Int) thin -> None
    var _tls: Int
    """The TlsConfig shared by every connection (0 without TLS)."""
    var _tls_free: def(Int) thin -> None
    """Frees `_tls`. Only `start_tls` sets a real one, so programs that
    never use TLS don't link the TLS code or AWS-LC."""

    def __init__(
        out self,
        listener: SharedListener,
        var group: WorkerGroup,
        args: Int,
        app: Int,
        app_free: def(Int) thin -> None,
        tls: Int = 0,
        tls_free: def(Int) thin -> None = _no_tls_free,
    ):
        self.listener = listener
        self.group = group^
        self._port = listener.local_port()
        self._args = args
        self._app = app
        self._app_free = app_free
        self._tls = tls
        self._tls_free = tls_free

    @staticmethod
    def start(
        handler: Handler,
        host: StringSpan,
        port: Int,
        workers: Int = 1,
        config: ServerConfig = ServerConfig.default(),
    ) raises -> HttpServer:
        """Serve a synchronous handler (`HttpServer.start(hello, ...)`)."""
        return HttpServer.start(FnApp(handler), host, port, workers, config)

    @staticmethod
    def start[A: App](
        var app: A,
        host: StringSpan,
        port: Int,
        workers: Int = 1,
        config: ServerConfig = ServerConfig.default(),
    ) raises -> HttpServer:
        """Serve an application (`mojo_http/http/app.mojo`): a `Router`,
        `Async[handler]()`, or your own `App`. The server owns it from now
        on and shares it between the workers."""
        return HttpServer._start(app^, host, port, workers, config, transport_ops[TcpTransport](), 0)

    @staticmethod
    def start_tls(
        handler: Handler,
        host: StringSpan,
        port: Int,
        cert_pem: StringSpan,
        key_pem: StringSpan,
        workers: Int = 1,
        config: ServerConfig = ServerConfig.default(),
    ) raises -> HttpServer:
        return HttpServer.start_tls(FnApp(handler), host, port, cert_pem, key_pem, workers, config)

    @staticmethod
    def start_tls[A: App](
        var app: A,
        host: StringSpan,
        port: Int,
        cert_pem: StringSpan,
        key_pem: StringSpan,
        workers: Int = 1,
        config: ServerConfig = ServerConfig.default(),
    ) raises -> HttpServer:
        """Like `start`, over TLS 1.3 (mojo_http/tls): `cert_pem` holds the
        certificate chain (leaf first), `key_pem` its unencrypted private
        key (ECDSA P-256 or RSA). ALPN offers h2 (with `config.h2`) and
        http/1.1."""
        var mem = alloc(Layout[TlsConfig].single())
        try:
            mem.unsafe_ptr().unsafe_write(TlsConfig(cert_pem, key_pem, H2_ALPN if config.h2 else HTTP11_ALPN))
        except e:
            dealloc(mem^)
            raise e^
        var tls = Int(mem^.unsafe_leak())
        var server = HttpServer._start(app^, host, port, workers, config, transport_ops[TlsTransport](), tls)
        server._tls_free = _free_tls_config
        return server^

    @staticmethod
    def _start[A: App](
        var app: A,
        host: StringSpan,
        port: Int,
        workers: Int,
        config: ServerConfig,
        tx: TransportOps,
        tls: Int,
    ) raises -> HttpServer:
        var listener = SharedListener.bind(host, port, backlog=4096)
        var m = alloc(Layout[A].single())
        m.unsafe_ptr().unsafe_write(app^)
        var app_addr = Int(m^.unsafe_leak())
        var a = alloc(Layout[_ServeArgs].single())
        a.unsafe_ptr().unsafe_write(_ServeArgs(listener.fd, app_addr, _resolve[A], config, tx, tls, workers))
        var args = Int(a^.unsafe_leak())
        var group = WorkerGroup.start[_http_worker](workers, args)
        return HttpServer(listener, group^, args, app_addr, _free_app[A], tls)

    def port(self) -> Int:
        return self._port

    def stop(self):
        """Close every connection now (requests in progress are cancelled)."""
        self.group.stop()

    def shutdown(self, grace_ms: Int = 10_000):
        """Graceful shutdown: stop accepting, close idle connections, let
        requests in progress finish (each response closes its connection;
        HTTP/2 connections get a GOAWAY and finish their streams), and
        cancel whatever is still open after `grace_ms`. Returns at once;
        `join` waits. Safe from any thread."""
        _ArgsPtr(unsafe_from_address=self._args)[].grace_ms = grace_ms
        self.group.drain()

    def join(mut self) -> Int:
        var failures = self.group.join()
        return failures

    def __deinit__(deinit self):
        _ = self.group.join()
        var p = _ArgsPtr(unsafe_from_address=self._args)
        if not p[].fd_closed:
            self.listener.close()
        p.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_ServeArgs].single()))
        self._app_free(self._app)
        if self._tls != 0:
            self._tls_free(self._tls)


def _no_tls_free(addr: Int):
    pass


def _free_tls_config(addr: Int):
    var t = Pointer[TlsConfig, MutUntrackedOrigin](unsafe_from_address=addr)
    t.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=t).unsafe_with_layout(Layout[TlsConfig].single()))


def serve(
    handler: Handler,
    host: StringSpan,
    port: Int,
    workers: Int = 1,
    config: ServerConfig = ServerConfig.default(),
) raises:
    """Serve a synchronous handler forever with `workers` worker threads."""
    serve(FnApp(handler), host, port, workers, config)


def serve[A: App](
    var app: A,
    host: StringSpan,
    port: Int,
    workers: Int = 1,
    config: ServerConfig = ServerConfig.default(),
) raises:
    """Serve an application forever (see `HttpServer.start`)."""
    var server = HttpServer.start(app^, host, port, workers, config)
    print("mojo_http listening on", host, "port", server.port(), "with", workers, "worker(s)", flush=True)
    _ = server.join()


def serve_tls(
    handler: Handler,
    host: StringSpan,
    port: Int,
    cert_pem: StringSpan,
    key_pem: StringSpan,
    workers: Int = 1,
    config: ServerConfig = ServerConfig.default(),
) raises:
    serve_tls(FnApp(handler), host, port, cert_pem, key_pem, workers, config)


def serve_tls[A: App](
    var app: A,
    host: StringSpan,
    port: Int,
    cert_pem: StringSpan,
    key_pem: StringSpan,
    workers: Int = 1,
    config: ServerConfig = ServerConfig.default(),
) raises:
    """Serve HTTPS (TLS 1.3) forever; see `HttpServer.start_tls`."""
    var server = HttpServer.start_tls(app^, host, port, cert_pem, key_pem, workers, config)
    print("mojo_http (TLS 1.3) listening on", host, "port", server.port(), "with", workers, "worker(s)", flush=True)
    _ = server.join()
