"""HTTP/1.1 server.

    def hello(req: Request, res: Response):
        res.header("Content-Type", "text/plain")
        res.text("Hello, World!")

    serve(hello, "0.0.0.0", 8080, workers=4)

Architecture:
- `WorkerGroup` threads share one listening socket, or have one each
  (`reuse_port`); each worker runs an accept loop and one long-lived task
  per connection, on the worker that accepted it.
- A connection is driven by a synchronous state machine (`_conn_step`):
  read head -> [100 Continue] -> read body (Content-Length or chunked) ->
  call the handler -> write the response -> next request or close. The
  connection's coroutine only loops `step / suspend` with one Int across the
  suspension, so parsing and connection state never depend on coroutine
  lowering (see docs/ASYNC-ENVELOPE.md).
- Bytes move through the connection's transport (`mojo_http/net/transport.mojo`:
  plain TCP or TLS), which never waits: the state machine waits on the socket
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
from std.os import getenv
from std.sys import CompilationTarget, size_of

from mojo_http.h2.frame import PREFACE, PREFACE_LEN
from mojo_http.h2.server import (
    h2_body_step,
    h2_drain,
    h2_file_send,
    h2_pool_free,
    h2_shared_send,
    h2_step,
    h2_stream_send,
    h2_tables_free,
)
from mojo_http.h3.server import (
    h3_body_step,
    h3_drain,
    h3_endpoint,
    h3_endpoint_free,
    h3_file_send,
    h3_server_of,
    h3_shared_send,
    h3_stream_send,
    h3_tables_free,
)
from mojo_http.quic.server import serve_quic
from .shared import shared_bytes
from .compress import compress_buffered, compress_file_piece, compress_piece, compressor_free, stream_end
from mojo_http.net.tcp import LISTEN_FD_ENV, SharedListener, unbind_unix, unix_path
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
from mojo_http.platform.clock import monotonic_ns
from mojo_http.platform.fs import pread
from mojo_http.platform.socket import PEEK_DATA, PEEK_NONE, Ipv6, format_ipv4, format_ipv6, sys_peek
from mojo_http.runtime import WorkerGroup, sleep_ms, spawn, wait_drain
from mojo_http.runtime._coro import suspend_into
from mojo_http.quic.token import TOKEN_KEY_LEN
from mojo_http.tls.crypto import random_bytes
from mojo_http.tls.identity import CLIENT_AUTH_NONE, ClientAuth, ClientCertificate, no_client_certificate
from mojo_http.tls.session import H2_ALPN, H3_ALPN, HTTP11_ALPN, TlsConfig, TlsTransport, tls_client_certificate, tls_reload
from mojo_http.runtime.executor import (
    RawTask,
    current_executor,
    exec_at,
    raw_cancel,
    raw_done,
    raw_join_step,
    raw_release,
    raw_set_joiner,
)
from mojo_http.runtime.io import (
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    IO_PENDING,
    src_at,
)
from mojo_http.runtime.io_wait import io_begin_sleep, io_begin_wait, io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, Status, WaitToken, rec_at
from .app import App, Endpoint, FnApp, ResponseHook, ResponseInfo, Resolver, _on_response, _resolve
from .buffer import ByteBuf
from .parser import (
    ChunkedDecoder,
    RequestHead,
    byte,
    eq_ignore_case,
    is_token,
    sendable_value,
    load8,
    printable8,
    find_head_end,
    parse_complete_head,
    path_start,
    utf8_valid,
)
from .response import DateCache, reason_phrase
from .websocket import WebSocket, is_upgrade, ws_closing_step, ws_drain, ws_finish, ws_free
from mojo_http.platform.signal import unblock_stop_signals, wait_stop_signal

comptime Handler = def(Request, Response) thin -> None
comptime Streamer = __async def(Stream) thin -> Int
"""A streaming body producer, run as its own task after the handler opts in
with `Response.stream[producer]()`. Return 0 normally; any other value closes
the connection after the stream ends."""

comptime _StreamSpawner = def(Stream) thin -> RawTask
"""Mojo 1.1.0 and 1.2.0 cannot call an async function through a runtime pointer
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
    """Time allowed to receive a request's head, and for a synchronous
    handler its whole body, once its first byte arrived (slow-client
    protection). Beyond: 408."""
    var write_timeout_ms: Int
    """Time allowed to send a response to a slow reader."""
    var max_requests_per_conn: Int
    """0 = unlimited. With HTTP/2, the number of streams per connection."""
    var h2: Bool
    """Serve HTTP/2 too (the default): offered first in ALPN over TLS, and
    accepted with prior knowledge (the connection preface) in cleartext."""
    var body_idle_timeout_ms: Int
    """An async handler's body read fails (ERR_TIMED_OUT) after waiting this
    long with no body bytes arriving. Time the handler spends between reads
    doesn't count: the client can't send while it isn't read."""
    var body_deadline_ms: Int
    """If nonzero, an async handler's body must be complete this long after
    its head arrived; reads fail after that (ERR_TIMED_OUT)."""
    var max_connections: Int
    """If nonzero, at most this many open connections, shared out evenly
    between the workers (a worker at its share stops accepting; further
    clients wait in the listen backlog)."""
    var ws_max_message: Int
    """Largest WebSocket message, bytes: one received (fragments joined;
    beyond it the connection closes with 1009) or sent (`ERR_TOO_LARGE`).
    See `websocket.mojo`."""
    var ws_message_timeout_ms: Int
    """A WebSocket message must arrive whole within this long of its first
    byte (control frames don't extend it); else the connection closes with
    1008. An idle WebSocket may wait indefinitely."""
    var reuse_port: Bool
    """Bind the listening socket with SO_REUSEPORT, so that several
    processes can listen on the same port; on Linux the kernel spreads the
    connections between them (one process per core, say)."""
    var h3: Bool
    """Over TLS (`start_tls`), serve HTTP/3 too: QUIC on the same port
    number over UDP, a socket per worker (mojo_http/h3). Off by default."""
    var ws_deflate: Bool
    """Accept a WebSocket client's permessage-deflate offer (RFC 7692):
    messages are then compressed both ways. Off by default: it costs CPU
    per message, and a WebSocket whose client keeps its window holds 64 KiB
    more for it. See `websocket.mojo`."""
    var h3_retry: Bool
    """HTTP/3: prove each new client's address with a QUIC Retry before
    its handshake (RFC 9000 8.1.2), so a forged source address gets no
    handshake (nor three times its bytes) out of the server. It costs a new
    client a round trip; one back with a token from its last connection
    (NEW_TOKEN) skips it. Off by default, as in nginx's `quic_retry`."""
    var io_uring: Bool
    """Linux: accepted connections' reads and writes go through each
    worker's io_uring (runtime/io.mojo), batched into one system call per
    turn of its loop rather than two per request. On by default; a kernel
    before 5.19 (provided-buffer rings) or a container that refuses
    io_uring (Docker's default seccomp profile) gets epoll as before. The
    environment's MOJO_HTTP_IO_URING (0 or 1) overrides it. Elsewhere it
    does nothing."""

    @staticmethod
    def default() -> Self:
        return Self(
            16 * 1024,
            1024 * 1024,
            5_000,
            10_000,
            10_000,
            0,
            True,
            10_000,
            0,
            0,
            1024 * 1024,
            30_000,
            False,
            False,
            False,
            False,
            True,
        )


# --------------------------------------------------------------------------
# Per-worker context and per-connection state
# --------------------------------------------------------------------------


struct _Stats(Movable):
    """One worker's counters: written by that worker, read by `stats()`
    from any thread (relaxed atomics). Padded to 128 bytes, the fields
    written per request first, so that neighbouring workers' counters
    never share a cache line."""

    var accepted: Atomic[Int]
    var closed: Atomic[Int]
    var requests: Atomic[Int]
    var aborted: Atomic[Int]
    var body_bytes: Atomic[Int]
    var s1xx: Atomic[Int]
    var s2xx: Atomic[Int]
    var s3xx: Atomic[Int]
    var s4xx: Atomic[Int]
    var s5xx: Atomic[Int]
    var _pad: Array[Int, 6]

    def __init__(out self):
        comptime assert size_of[Self]() == 128, "_Stats is padded to 128 bytes"
        self._pad = Array[Int, 6](fill=0)
        self.accepted = Atomic[Int](0)
        self.closed = Atomic[Int](0)
        self.requests = Atomic[Int](0)
        self.aborted = Atomic[Int](0)
        self.body_bytes = Atomic[Int](0)
        self.s1xx = Atomic[Int](0)
        self.s2xx = Atomic[Int](0)
        self.s3xx = Atomic[Int](0)
        self.s4xx = Atomic[Int](0)
        self.s5xx = Atomic[Int](0)


comptime _StatsPtr = Pointer[_Stats, MutUntrackedOrigin]


@always_inline
def _bump(mut a: Atomic[Int], n: Int):
    """Add to one of the worker's own counters. Only that worker writes
    them, so a relaxed load and store suffice: no read-modify-write."""
    a.store[ordering=Ordering.RELAXED](a.load[ordering=Ordering.RELAXED]() + n)


@fieldwise_init
struct ServerStats(ImplicitlyCopyable, Writable):
    """Totals over every worker since the server started (`HttpServer.stats`)."""

    var connections: Int
    """Open now."""
    var accepted: Int
    var requests: Int
    """Requests finished (complete or aborted)."""
    var aborted: Int
    var body_bytes: Int
    """Response body bytes handed to connections."""
    var s1xx: Int
    var s2xx: Int
    var s3xx: Int
    var s4xx: Int
    var s5xx: Int
    """Complete responses by status class."""

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "connections=", self.connections, " accepted=", self.accepted, " requests=", self.requests,
            " 2xx=", self.s2xx, " 3xx=", self.s3xx, " 4xx=", self.s4xx, " 5xx=", self.s5xx,
            " aborted=", self.aborted, " body_bytes=", self.body_bytes,
        )


struct ServerCtx(Movable):
    var app: Int
    """The application (shared by every worker; see `app.mojo`)."""
    var resolve: Resolver
    var config: ServerConfig
    var date: DateCache
    var alt_svc: ByteBuf
    """`Alt-Svc: h3=":<port>"; ma=86400` and CRLF while this worker serves
    HTTP/3, else empty: the first response on each TCP connection carries
    it (`_alt_svc_line`), unless the application set its own."""
    var executor: Int
    var connections: Int
    var requests: Int
    var tx: TransportOps
    """How connections move bytes (`mojo_http/net/transport.mojo`)."""
    var tx_config: Int
    """The transport's listener-wide configuration (0 for plain TCP)."""
    var h2_tables: Int
    """HPACK tables (built by the first HTTP/2 connection), or 0."""
    var h3_tables: Int
    """QPACK tables (built by the first HTTP/3 connection), or 0."""
    var h2_pool: List[Int]
    """HTTP/2 stream contexts kept for reuse by any of the worker's
    connections."""
    var gzip: Int
    """The response compressor (made by the first response `Compress`
    codes), or 0."""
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
    var h3_task: RawTask
    """The worker's HTTP/3 endpoint (`start_tls` with `config.h3`), for a
    shutdown to stop; rec 0 if none."""
    var h3_env: Int
    """Its H3Env (0 if none), for a graceful shutdown to drain."""
    var h3_draining: Bool
    """Draining it counts in `pending` until its loop returns."""
    var watch: WaitToken
    """The supervisor's wait for the last connection to close (rec 0 if
    none)."""
    var ctl_pool: Int
    """This worker's request control records (owned by `_ServeArgs`)."""
    var app_drop: def(Int) thin -> None
    """Stops and frees this worker's application instance."""
    var response_hook: ResponseHook
    var stats: Int
    """This worker's `_Stats` (owned by `_ServeArgs`)."""
    var conn_cap: Int
    """This worker's share of max_connections (0: no limit)."""
    var slot_wait: WaitToken
    """The accept loop waiting for a connection to close (at the cap)."""
    var pending: Int
    """The application's supervised work in flight (`app_work_begin`): a
    graceful shutdown waits for it as for the connections."""
    var background: List[RawTask]
    """Those tasks, once running, for the grace period's end to cancel."""
    var background_cancelled: Bool
    """The grace period ended: work that starts later starts cancelled."""
    var client_cert: def(Int) thin -> ClientCertificate
    """A TLS session's client certificate (`Request.client_certificate`):
    only `start_tls` sets a real one, as for `_tls_free`."""

    def __init__(
        out self, app: Int, resolve: Resolver, config: ServerConfig, executor: Int, tx: TransportOps, tx_config: Int, args: Int
    ):
        self.app = app
        self.resolve = resolve
        self.config = config
        self.date = DateCache()
        self.alt_svc = ByteBuf(48)
        self.executor = executor
        self.connections = 0
        self.requests = 0
        self.tx = tx
        self.tx_config = tx_config
        self.h2_tables = 0
        self.h3_tables = 0
        self.h2_pool = List[Int]()
        self.gzip = 0
        self.args = args
        self.conns = List[Int]()
        self.holders = 1
        self.draining = False
        self.accept_task = RawTask(0, 0)
        self.h3_task = RawTask(0, 0)
        self.h3_env = 0
        self.h3_draining = False
        self.watch = WaitToken(0, 0, 0)
        self.ctl_pool = 0
        self.app_drop = _no_app_drop
        self.response_hook = _no_hook
        self.client_cert = no_client_certificate
        self.stats = 0
        self.conn_cap = 0
        self.slot_wait = WaitToken(0, 0, 0)
        self.pending = 0
        self.background = List[RawTask]()
        self.background_cancelled = False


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
comptime S_WS_CLOSE = 13
"""A WebSocket's handler returned: the closing handshake
(`websocket.mojo`)."""

comptime EXT_WEBSOCKET = 1
"""`Conn.ext_connect`: an extended CONNECT with `:protocol websocket`."""
comptime EXT_OTHER = 2
"""`Conn.ext_connect`: an extended CONNECT for another protocol."""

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
    var resp_trailers: ByteBuf
    """Fields to send after the body (`Response.trailer`), as "name: value\r\n"."""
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
    var head_since: Int
    """When the current head's first byte was seen: `ResponseInfo.duration_ns`
    starts there for a head the core rejects (400, 408, 431)."""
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
    var h3: Int
    """For an HTTP/3 request's context, its stream's state (mojo_http/h3);
    0 otherwise."""
    var peer_eof: Bool
    """The peer ended its sending side."""
    var watch_off: Bool
    """Don't watch the socket for the client leaving while this request's
    async handler runs: an upgrade (the handler reads the socket), or a
    further request was already sent (it's answered in turn)."""
    var peer: Int
    """The peer's IPv4 address << 16 | port, from accept (0: unknown); kept
    here because the socket's record is recycled when it closes, which can
    be before the request is over (`App.on_response`). An IPv6 peer: its
    port, and its address in `peer6`."""
    var peer6: Ipv6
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
    var ctl: Int
    """The current request's control record (see "Request / Response
    handles"), or 0 between requests."""
    var ctl_gen: Int
    var body_buf: Int
    """A heap ByteBuf for `read_body` (0 until first needed), so collecting
    a body never moves the head that views point into."""
    var body_collected: Bool
    """`body_bytes()` is in `body_buf`."""
    var resp_overflow: Bool
    """The buffered response outgrew its bounds: it becomes a 500."""
    var read_busy: Bool
    var send_busy: Bool
    """A task is waiting in a read (send) on this request."""
    var wait_since: Int
    """When the current body read started waiting for bytes (-1: not
    waiting)."""
    var body_start: Int
    """When an async handler's request head arrived (for body_deadline_ms)."""
    var req_start: Int
    """When the request's head was parsed (`ResponseInfo.duration_ns`)."""
    var resp_bytes: Int
    """Response body bytes handed to the connection so far."""
    var resp_done: Bool
    """The response was produced completely (`ResponseInfo.complete`)."""
    var aborted: Bool
    """The response is abandoned (`Response.abort`): when the handler
    returns, nothing is sent and the connection (an HTTP/2 stream) is
    reset."""
    var after_write: Bool
    """The request ends only once its response is written
    (`request_ends_after_write`): it isn't coalesced with a pipelined
    successor's, whose request would end it first."""
    var declared_len: Int
    """`Response.content_length` (-1: not declared)."""
    var file_got: Int
    """The bytes `Response.send_file` read for the write in progress."""
    var ext_data: Int
    var ext_left: Int
    """A send's bytes still to go straight from the caller's memory, after
    `stream_out` (`_h1_send_step`): a large piece isn't copied there."""
    var ext_pieces: Array[Int, 4]
    """(address, length) pairs for a TLS record sealed from `stream_out` and
    `ext_data`. In the connection's memory, not the stack (C16)."""
    var compress_level: Int
    """`Request.compress_response`'s level for this response (0: none)."""
    var compress_min: Int
    var zstream: Bool
    """This streamed response is gzip-coded as it goes (`compress.mojo`)."""
    var zlevel: Int
    var zcrc: UInt32
    var zsize: Int
    var head_made: Bool
    """A response head was produced (else `ResponseInfo.status` is 0)."""
    var alt_svc_sent: Bool
    """This connection's first response went out (with Alt-Svc, if any)."""
    var ws: Int
    """The request's WebSocket state once its handler accepted one, else 0
    (`websocket.mojo`)."""
    var tls: Int
    """The TLS session the request came over (its address: the
    connection's `tx_state` over TCP, the QUIC connection's over HTTP/3),
    or 0 without TLS."""
    var ext_connect: Int
    """An HTTP/2 or HTTP/3 request's extended CONNECT (RFC 8441, RFC 9220):
    EXT_WEBSOCKET for `:protocol websocket` (presented as the GET it stands
    for), EXT_OTHER for another protocol (answered 501), else 0."""

    def __init__(out self, src: Int, gen: Int, ctx: Int, tx: TransportOps, tx_state: Int):
        self.src = src
        self.gen = gen
        self.ctx = ctx
        self.tx = tx
        self.tx_state = tx_state
        self.inbuf = ByteBuf(0)
        self.out = ByteBuf(0)
        self.resp_headers = ByteBuf(0)
        self.resp_trailers = ByteBuf(0)
        self.resp_body = ByteBuf(0)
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
        self.head_since = 0
        self.requests = 0
        self.streaming = False
        self.streamer = _no_stream
        self.stream_chunked = True
        self.stream_task = RawTask(0, 0)
        self.stream_out = ByteBuf(0)
        self.flush_return = S_HEAD
        self.h2_probe = False
        self.h2 = 0
        self.h2_slot = -1
        self.h3 = 0
        self.peer_eof = False
        self.watch_off = False
        self.peer = src_at(src)[].peer if src != 0 else 0
        self.peer6 = src_at(src)[].peer6 if src != 0 else Ipv6(0, 0)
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
        self.ctl = 0
        self.ctl_gen = 0
        self.body_buf = 0
        self.body_collected = False
        self.resp_overflow = False
        self.read_busy = False
        self.send_busy = False
        self.wait_since = -1
        self.body_start = 0
        self.req_start = 0
        self.resp_bytes = 0
        self.resp_done = False
        self.aborted = False
        self.after_write = False
        self.declared_len = -1
        self.file_got = 0
        self.ext_data = 0
        self.ext_left = 0
        self.ext_pieces = Array[Int, 4](fill=0)
        self.compress_level = 0
        self.compress_min = 0
        self.zstream = False
        self.zlevel = 0
        self.zcrc = 0
        self.zsize = 0
        self.head_made = False
        self.alt_svc_sent = False
        self.ws = 0
        self.tls = tx_state
        self.ext_connect = 0

    def __deinit__(deinit self):
        if self.body_buf != 0:
            var b = _buf(self.body_buf)
            b.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=b).unsafe_with_layout(Layout[ByteBuf].single()))


comptime ConnPtr = Pointer[Conn, MutUntrackedOrigin]


@always_inline
def _conn(addr: Int) -> ConnPtr:
    return ConnPtr(unsafe_from_address=addr)


@always_inline
def _ctx(addr: Int) -> CtxPtr:
    return CtxPtr(unsafe_from_address=addr)


# --------------------------------------------------------------------------
# Request / Response handles
# --------------------------------------------------------------------------
#
# A handle is a control record and its generation. Each request takes a
# record from its worker's pool when its head is parsed and gives it back
# (generation bumped) when it is over; records are only freed with the
# server, after its workers have stopped. So a handle kept past its request
# finds a newer generation and gets empty views and ERR_CLOSED instead of
# reaching a connection that was freed or now serves another request.
# Handles belong to their worker: using one on another thread is not
# supported.

comptime ERR_MALFORMED = -400
"""`Request.read`: the body's framing (chunked coding) is malformed."""
comptime ERR_TOO_LARGE = -413
"""`Request.read_body`: the body is longer than `max_body`."""
comptime ERR_BUSY = -409
"""Another task is already reading (or sending) on this request."""
comptime ERR_FILE = -500
"""`Response.send_file`: the file couldn't be read, or ended early."""

comptime _MAX_RESPONSE_BODY = 64 * 1024 * 1024
"""A buffered response body (`text`/`write`) beyond this becomes a 500:
stream larger responses with `send`."""
comptime _MAX_RESPONSE_FIELDS = 64 * 1024
"""Bytes of response fields; more becomes a 500."""


struct _Ctl(Movable):
    var gen: Int
    var conn: Int
    """The request's context while it lasts, else 0; _CLEANUP_CALL for a
    dependency cleanup's call (`cleanup_context`)."""
    var ex: Int
    """Its worker's executor (handles suspend on it)."""
    var next: Int
    var deadline: Int
    """A cleanup call's phase deadline (monotonic ns), or 0: its contexts'
    waits end there, cancelled."""

    def __init__(out self, ex: Int):
        self.gen = 1
        self.conn = 0
        self.ex = ex
        self.next = 0
        self.deadline = 0


comptime _CLEANUP_CALL = -1
"""`_Ctl.conn` of a cleanup call: live, but no connection."""


comptime _CtlPtr = Pointer[_Ctl, MutUntrackedOrigin]


@always_inline
def _ctl(addr: Int) -> _CtlPtr:
    return _CtlPtr(unsafe_from_address=addr)


struct _CtlPool(Movable):
    """One worker's control records (see above). Padded to 128 bytes: the
    workers' pools sit side by side, and `free` changes on every request."""

    var free: Int
    var all: List[Int]
    var _pad: Array[Int, 12]

    def __init__(out self):
        comptime assert size_of[Self]() == 128, "_CtlPool is padded to 128 bytes"
        self.free = 0
        self.all = List[Int]()
        self._pad = Array[Int, 12](fill=0)

    def __deinit__(deinit self):
        for k in range(len(self.all)):
            var p = _ctl(self.all[k])
            p.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Ctl].single()))


@no_inline
def _req_begin(ca: Int):
    """A request starts on context `ca`: give it a control record."""
    var c = _conn(ca)
    if c[].ctl != 0:
        return
    var cx = _ctx(c[].ctx)
    var pool = Pointer[_CtlPool, MutUntrackedOrigin](unsafe_from_address=cx[].ctl_pool)
    var k = pool[].free
    if k != 0:
        pool[].free = _ctl(k)[].next
    else:
        var mem = alloc(Layout[_Ctl].single())
        mem.unsafe_ptr().unsafe_write(_Ctl(cx[].executor))
        k = Int(mem^.unsafe_leak())
        pool[].all.append(k)
    _ctl(k)[].conn = ca
    c[].ctl = k
    c[].ctl_gen = _ctl(k)[].gen
    c[].req_start = exec_at(cx[].executor)[].now()
    c[].resp_bytes = 0
    c[].resp_done = False
    c[].aborted = False
    c[].after_write = False
    c[].declared_len = -1
    c[].compress_level = 0
    c[].zstream = False
    c[].head_made = False


@no_inline
def _req_end(ca: Int):
    """The request on context `ca` is over: its handles go stale."""
    var c = _conn(ca)
    var k = c[].ctl
    if k == 0:
        return
    var cx = _ctx(c[].ctx)
    var info = ResponseInfo(
        c[].status if c[].head_made else 0,
        c[].resp_bytes,
        exec_at(cx[].executor)[].now() - c[].req_start,
        c[].resp_done,
    )
    var st = _StatsPtr(unsafe_from_address=cx[].stats)
    _bump(st[].requests, 1)
    _bump(st[].body_bytes, c[].resp_bytes)
    if not c[].resp_done:
        _bump(st[].aborted, 1)
    elif c[].status < 200:
        _bump(st[].s1xx, 1)
    elif c[].status < 300:
        _bump(st[].s2xx, 1)
    elif c[].status < 400:
        _bump(st[].s3xx, 1)
    elif c[].status < 500:
        _bump(st[].s4xx, 1)
    else:
        _bump(st[].s5xx, 1)
    cx[].response_hook(cx[].app, Request(k, c[].ctl_gen), info)
    var pool = Pointer[_CtlPool, MutUntrackedOrigin](unsafe_from_address=cx[].ctl_pool)
    _ctl(k)[].gen += 1
    _ctl(k)[].conn = 0
    _ctl(k)[].next = pool[].free
    pool[].free = k
    c[].ctl = 0
    ws_free(c)


@always_inline
def _live(h: Int, g: Int) -> Int:
    """The context of a handle's request, or 0 if the request is over."""
    var k = _ctl(h)
    return k[].conn if k[].gen == g else 0


@always_inline
def _req(ca: Int) -> Request:
    var c = _conn(ca)
    return Request(c[].ctl, c[].ctl_gen)


@always_inline
def _res(ca: Int) -> Response:
    var c = _conn(ca)
    return Response(c[].ctl, c[].ctl_gen)


@always_inline
def _view(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
            length=n,
        )
    )


@always_inline
def _bytes(addr: Int, n: Int) -> Span[UInt8, ImmUntrackedOrigin]:
    return Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        length=n,
    )


@always_inline
def _empty() -> StringSpan[ImmUntrackedOrigin]:
    return _view(Int("".ptr()), 0)


def _text(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    """The bytes as text if they are UTF-8, else empty."""
    if utf8_valid(addr, n):
        return _view(addr, n)
    return _empty()


@fieldwise_init
struct Request(TrivialRegisterPassable):
    """The request being handled (a handle; see "Request / Response
    handles"). Views of the head (method, target, fields, parameters) are
    text and stay valid until the request is over; body views as stated on
    each method. After the request, every view is empty."""

    var _h: Int
    var _g: Int

    @always_inline
    def _c(self) -> Int:
        return _live(self._h, self._g)

    def method(self) -> StringSpan[ImmUntrackedOrigin]:
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        return _view(c[].inbuf.ptr() + c[].head.method_off, c[].head.method_len)

    def target(self) -> StringSpan[ImmUntrackedOrigin]:
        """The request target as sent: in absolute-form, with the scheme
        and authority."""
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        return _view(c[].inbuf.ptr() + c[].head.target_off, c[].head.target_len)

    def path(self) -> StringSpan[ImmUntrackedOrigin]:
        """The target's path, undecoded. In absolute-form it follows the
        authority, and is "/" when there is none; CONNECT's authority-form
        has none."""
        var t = self.target()
        var p = Int(t.unsafe_ptr())
        var n = t.byte_length()
        if n == 0:
            return _view(p, 0)
        var m = self.method()
        var s = path_start(p, n, Int(m.unsafe_ptr()), m.byte_length())
        if s < 0:
            return _view(p, 0)
        var i = s
        var bp = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
        while i < n and bp[unsafe_offset=i] != byte["?"]():
            i += 1
        if i == s:
            return _view(Int("/".ptr()), 1)
        return _view(p + s, i - s)

    def query(self) -> StringSpan[ImmUntrackedOrigin]:
        var t = self.target()
        var p = Int(t.unsafe_ptr())
        var n = t.byte_length()
        var i = 0
        var bp = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
        while i < n and bp[unsafe_offset=i] != byte["?"]():
            i += 1
        if i >= n:
            return _view(p, 0)
        return _view(p + i + 1, n - i - 1)

    def version_minor(self) -> Int:
        """1 for HTTP/1.1 and HTTP/2, 0 for HTTP/1.0."""
        var a = self._c()
        return _conn(a)[].head.version_minor if a != 0 else 1

    def is_http2(self) -> Bool:
        var a = self._c()
        return a != 0 and _conn(a)[].h2_slot >= 0

    def is_http3(self) -> Bool:
        var a = self._c()
        return a != 0 and _conn(a)[].h3 != 0

    def body_complete(self) -> Bool:
        """Whether the whole body is already here (or there is none), so
        `read_body` finishes without waiting for the network. Async
        handlers; a synchronous one always has its body."""
        var a = self._c()
        return a == 0 or _conn(a)[].body_done or not _conn(a)[].body_streamed

    def peer_ip(self) -> UInt32:
        """The IPv4 address (host order) of the client's end of the TCP
        connection, which may be a proxy's (`ProxyHeaders` reads what a
        trusted proxy forwarded); 0 if unknown or IPv6 (`peer_ipv6`).
        `format_ipv4` makes text; `peer_host` is the text of either."""
        return UInt32(self._peer() >> 16)

    def peer_ipv6(self) -> Ipv6:
        """The IPv6 address of the client's end of the TCP connection, when
        it is one (an IPv4-mapped one is IPv4: `peer_ip`); else zero."""
        var a = self._c()
        return _conn(a)[].peer6 if a != 0 else Ipv6(0, 0)

    def peer_host(self) -> String:
        """The client's end of the TCP connection as text: a dotted quad, or
        an IPv6 address (RFC 5952, without brackets); empty if unknown."""
        var v6 = self.peer_ipv6()
        if v6.hi != 0 or v6.lo != 0:
            return format_ipv6(v6)
        var ip = self.peer_ip()
        return format_ipv4(ip) if ip != 0 else String()

    def peer_port(self) -> Int:
        """The port of the client's end of the TCP connection; 0 if unknown."""
        return self._peer() & 0xFFFF

    def _peer(self) -> Int:
        var a = self._c()
        return _conn(a)[].peer if a != 0 else 0

    def client_certificate(self) -> ClientCertificate:
        """The certificate the client authenticated with over TLS (mutual
        TLS: `start_tls`'s `client_auth`), verified against the server's
        client roots; empty (`present()` False) without one, without TLS,
        and after the request. A session resumed from a ticket has the
        certificate of the handshake that issued it. HTTP/1.1, HTTP/2 and
        HTTP/3 alike."""
        var a = self._c()
        if a == 0 or _conn(a)[].tls == 0:
            return ClientCertificate()
        return _ctx(_conn(a)[].ctx)[].client_cert(_conn(a)[].tls)

    def is_live(self) -> Bool:
        """Whether the request is still in progress (this handle valid)."""
        return self._c() != 0

    def header_count(self) -> Int:
        var a = self._c()
        return _conn(a)[].head.header_count() if a != 0 else 0

    def header_name(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        var a = self._c()
        if a == 0 or i < 0 or i >= _conn(a)[].head.header_count():
            return _empty()
        var c = _conn(a)
        return _view(c[].inbuf.ptr() + c[].head.headers[4 * i], c[].head.headers[4 * i + 1])

    def header_value(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        """Field `i`'s value as text: empty if it isn't UTF-8
        (`header_value_bytes` has it)."""
        var v = self.header_value_bytes(i)
        return _text(Int(v.unsafe_ptr()), len(v))

    def header_value_bytes(self, i: Int) -> Span[UInt8, ImmUntrackedOrigin]:
        """Field `i`'s value as received (outer whitespace stripped): any
        bytes but controls other than HTAB, and DEL. Valid as the text
        views are."""
        var a = self._c()
        if a == 0 or i < 0 or i >= _conn(a)[].head.header_count():
            return _bytes(Int("".ptr()), 0)
        var c = _conn(a)
        return _bytes(c[].inbuf.ptr() + c[].head.headers[4 * i + 2], c[].head.headers[4 * i + 3])

    def header(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """First field value with this name (case-insensitive) as text; empty
        if there is none, or it isn't UTF-8 (`header_bytes` has it)."""
        var v = self.header_bytes(name)
        return _text(Int(v.unsafe_ptr()), len(v))

    def header_bytes(self, name: StringSpan) -> Span[UInt8, ImmUntrackedOrigin]:
        """First field value with this name (case-insensitive) as received,
        else empty (`has_header` tells the two apart)."""
        var a = self._c()
        if a == 0:
            return _bytes(Int("".ptr()), 0)
        var c = _conn(a)
        var base = c[].inbuf.ptr()
        var i = 0
        while i < c[].head.header_count():
            if eq_ignore_case(base + c[].head.headers[4 * i], c[].head.headers[4 * i + 1], name):
                return _bytes(base + c[].head.headers[4 * i + 2], c[].head.headers[4 * i + 3])
            i += 1
        return _bytes(Int("".ptr()), 0)

    def compress_response(self, level: Int = 1, min_size: Int = 1024):
        """Let the server gzip this request's response, if it's buffered and
        the client and the response allow it (`mojo_http.http.Compress`,
        which calls this, has the rules). `level` 1 (fastest) to 9."""
        var a = self._c()
        if a != 0:
            var c = _conn(a)
            c[].compress_level = max(1, min(level, 9))
            c[].compress_min = max(0, min_size)

    def has_header(self, name: StringSpan) -> Bool:
        var a = self._c()
        if a == 0:
            return False
        var c = _conn(a)
        var base = c[].inbuf.ptr()
        var i = 0
        while i < c[].head.header_count():
            if eq_ignore_case(base + c[].head.headers[4 * i], c[].head.headers[4 * i + 1], name):
                return True
            i += 1
        return False

    def body_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The (de-chunked) body: a synchronous handler's, or what an async
        handler's `read_body` collected. Valid until the request is over."""
        var a = self._c()
        if a == 0:
            return _bytes(Int("".ptr()), 0)
        var c = _conn(a)
        if c[].body_buf != 0 and c[].body_collected:
            var b = _buf(c[].body_buf)
            return _bytes(b[].read_ptr(), b[].readable())
        return _bytes(c[].inbuf.ptr() + c[].head.head_len, c[].body_len)

    def body(self) -> StringSpan[ImmUntrackedOrigin]:
        """`body_bytes()` as text if they are valid UTF-8, else empty."""
        var b = self.body_bytes()
        return _text(Int(b.unsafe_ptr()), len(b))

    def body_len(self) -> Int:
        return len(self.body_bytes())

    def body_ptr(self) -> Int:
        return Int(self.body_bytes().unsafe_ptr())

    def read(self) -> BodyRead:
        """Awaitable: the next piece of the body (async handlers). Returns
        how many bytes `chunk_bytes()` now holds, 0 at the end of the body,
        or a negative error, each distinct from the end: ERR_CLOSED (the
        client went away, reset the stream, or closed before the body
        ended), ERR_TIMED_OUT (`body_idle_timeout_ms` without body bytes, or
        `body_deadline_ms`), ERR_CANCELLED, ERR_MALFORMED (bad chunked
        framing), ERR_BUSY (another task is reading this request). Each call
        replaces the previous chunk. A buffered body (a synchronous
        endpoint's) comes back whole, as one chunk.

            while True:
                var n = __await req.read()
                if n <= 0:
                    break
                ...  # req.chunk_bytes()
        """
        return BodyRead(self._h, self._g, False)

    def read_body(self) -> BodyRead:
        """Awaitable: collect the rest of the body (what `read` hasn't handed
        out) into `body_bytes()` (async handlers). Returns 0, ERR_TOO_LARGE
        if that rest is longer than `max_body` (answer 413; the connection
        then closes, or the stream is reset), or an error as for `read`. A
        buffered body is already there: 0."""
        return BodyRead(self._h, self._g, True)

    def chunk_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The bytes of the last `read`: valid until the next `read` or
        `read_body`, or the end of the request."""
        var a = self._c()
        if a == 0:
            return _bytes(Int("".ptr()), 0)
        var c = _conn(a)
        return _bytes(c[].inbuf.ptr() + c[].head.head_len, c[].chunk_len)

    def chunk(self) -> StringSpan[ImmUntrackedOrigin]:
        """`chunk_bytes()` as text if they are valid UTF-8, else empty (a
        chunk can end inside a character)."""
        var b = self.chunk_bytes()
        return _text(Int(b.unsafe_ptr()), len(b))

    def param(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """A path parameter the application recorded (`add_param`; the
        router's `:name` segments), else empty."""
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        var k = 0
        while k < len(c[].params):
            if c[].params[k + 1] == name.byte_length() and _same_bytes(c[].params[k], Int(name.unsafe_ptr()), c[].params[k + 1]):
                var n = c[].params[k + 3]
                if n < 0:
                    return _view(c[].inbuf.ptr() + c[].params[k + 2], -n - 1)
                return _view(c[].params[k + 2], n)
            k += 4
        return _empty()

    def ring_reap(self) -> Int:
        """If this request's bytes came through its worker's io_uring ring, how
        many times that ring's completions have been applied; else -1. Whatever
        a task reads from the ring arrived by the latest of these, so anything
        that happened before a request with this count was sent had happened by
        then too."""
        var a = self._c()
        if a == 0 or _conn(a)[].src == 0:
            return -1
        var s = src_at(_conn(a)[].src)
        return exec_at(s[].executor)[].io.reaps if s[].uring else -1

    def add_param(self, name: StringSpan, value: StringSpan):
        """Record a path parameter for `param` (at most 32). `name` must stay
        valid as long as the application does (its own strings); `value` is
        usually a view of `path()`."""
        var a = self._c()
        if a == 0 or len(_conn(a)[].params) >= 4 * 32:
            return
        var c = _conn(a)
        var v = Int(value.unsafe_ptr())
        var n = value.byte_length()
        c[].params.append(Int(name.unsafe_ptr()))
        c[].params.append(name.byte_length())
        var base = c[].inbuf.ptr()
        # Inside the buffer only if it starts there: an empty value at its
        # very end may be the start of whatever follows it (the ASGI
        # bridge's queue address, say), not a view that moves with it.
        if v >= base and v < base + c[].inbuf.cap and v + n <= base + c[].inbuf.cap:
            c[].params.append(v - base)
            c[].params.append(-n - 1)
        else:
            c[].params.append(v)
            c[].params.append(n)

    def context(self) -> Context:
        """Runtime services for this request, from its own worker."""
        return Context(self._h, self._g)

    def is_websocket(self) -> Bool:
        """The request asks for a WebSocket: a GET with `Upgrade: websocket`
        over HTTP/1.1, an extended CONNECT with `:protocol websocket` over
        HTTP/2 or HTTP/3 (shown as the GET it stands for); see
        `Response.websocket`."""
        return is_upgrade(self)


def _same_bytes(a: Int, b: Int, n: Int) -> Bool:
    var pa = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=a)
    var pb = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b)
    var i = 0
    while i < n:
        if pa[unsafe_offset=i] != pb[unsafe_offset=i]:
            return False
        i += 1
    return True


@fieldwise_init
struct Context(TrivialRegisterPassable):
    """What a handler may ask of the runtime, without reaching for a worker
    or executor: time, sleeping and cancellation, on the request's own
    worker (`req.context()`)."""

    var _h: Int
    var _g: Int

    def now_ns(self) -> Int:
        """The worker's clock (monotonic, cached per scheduler tick)."""
        return exec_at(_ctl(self._h)[].ex)[].now()

    def sleep_ms(self, ms: Int) -> CtxSleep:
        """Awaitable: `Status.OK` after `ms`, or `Status.CANCELLED` if the
        task is cancelled or the request is (or gets) over: a stale context
        doesn't wait at all."""
        return CtxSleep(self._h, self._g, self.now_ns() + ms * 1_000_000)

    def sleep_until(self, deadline_ns: Int) -> CtxSleep:
        return CtxSleep(self._h, self._g, deadline_ns)

    def cancelled(self) -> Bool:
        """The task was asked to stop (the server is shutting down past its
        grace period, the stream was reset), or the request is over. For a
        cleanup call's context (`CleanupContext.context()`): also once its
        phase deadline has passed, or the call has ended."""
        var k = _ctl(self._h)
        var ex = exec_at(k[].ex)
        if _live(self._h, self._g) == 0:
            return True
        if k[].deadline != 0 and k[].deadline <= ex[].now():
            return True
        return ex[].current != 0 and rec_at(ex[].current)[].cancel_requested

    def deadline_ns(self) -> Int:
        """A cleanup call's phase deadline (monotonic ns), or 0 for none (a
        request's context has none). Metadata: an outbound call through
        this context is capped by it already."""
        if _live(self._h, self._g) == 0:
            return 0
        return _ctl(self._h)[].deadline


struct CtxSleep:
    var h: Int
    var g: Int
    var deadline: Int

    def __init__(out self, h: Int, g: Int, deadline: Int):
        self.h = h
        self.g = g
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Status:
        var code = _sleep_step(self.h, self.g, self.deadline, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _sleep_step(self.h, self.g, self.deadline, True)
        return Status.OK if code == 0 else Status.CANCELLED


@no_inline
def _sleep_step(h: Int, g: Int, deadline: Int, resumed: Bool) -> Int:
    var ex = _ctl(h)[].ex
    var e = exec_at(ex)
    if _live(h, g) == 0:
        return ERR_CANCELLED  # the request is over
    var cap = _ctl(h)[].deadline
    if resumed:
        var w = io_wake_check(ex)
        if w == ERR_CANCELLED:
            return w
        if w == ERR_TIMED_OUT:
            if cap != 0 and cap <= e[].now() and cap < deadline:
                return ERR_CANCELLED  # a cleanup call's phase ended first
            return 0
    if rec_at(e[].current)[].cancel_requested:
        return ERR_CANCELLED
    if cap != 0 and cap <= e[].now():
        return ERR_CANCELLED
    if deadline <= e[].now():
        return 0
    return io_begin_sleep(ex, min(deadline, cap) if cap != 0 else deadline)


struct BodyRead:
    var h: Int
    var g: Int
    var all: Bool

    def __init__(out self, h: Int, g: Int, all: Bool):
        self.h = h
        self.g = g
        self.all = all

    @always_inline
    def __await__(self) -> Int:
        var code = _body_step(self.h, self.g, self.all, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _body_step(self.h, self.g, self.all, True)
        return code


def _server_field(p: Int, n: Int) -> Bool:
    """A response field only the server sets (framing and connection), as
    in mojo-native-http."""
    if n != 2 and n != 7 and n != 10 and n != 14 and n != 16 and n != 17:
        return False
    return (
        eq_ignore_case(p, n, "te")
        or eq_ignore_case(p, n, "trailer")
        or eq_ignore_case(p, n, "content-length")
        or eq_ignore_case(p, n, "transfer-encoding")
        or eq_ignore_case(p, n, "connection")
        or eq_ignore_case(p, n, "keep-alive")
        or eq_ignore_case(p, n, "upgrade")
        or eq_ignore_case(p, n, "proxy-connection")
    )


@always_inline
def _safe_field_bytes(s: StringSpan, name: Bool) -> Bool:
    """Names are tokens; values are `sendable_value`s: visible ASCII, SP,
    HTAB and obs-text inside (RFC 9110 5.5; no CR, LF or NUL for response
    splitting), with no space or tab at either end."""
    var p = Int(s.unsafe_ptr())
    return is_token(p, s.byte_length()) if name else sendable_value(p, s.byte_length())


@fieldwise_init
struct Response(TrivialRegisterPassable):
    """The response being built (a handle, like `Request`). Content-Length,
    Date and Connection are added by the server.

    Until the response is committed, status, fields and a buffered body
    (bounded: a larger one becomes a 500) may change. The first `send`
    commits it: the head and the buffered body go out, and from then on
    `status`, `header`, `text` and `write` have no effect (`committed()`
    tells); only `send` adds to the body. When the request is over every
    call has no effect."""

    var _h: Int
    var _g: Int

    @always_inline
    def _open(self) -> Int:
        """The context, if the response can still change; else 0."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].head_out:
            return 0
        return a

    def committed(self) -> Bool:
        """Whether the head has been sent (or the request is over)."""
        return self._open() == 0

    def reset(self):
        """Forget the status (200 again), fields and buffered body, while
        the response isn't committed: for an error that replaces it (a
        dependency's cleanup failing, mojo_http.api)."""
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        c[].status = 200
        c[].resp_headers.clear()
        c[].resp_trailers.clear()
        c[].resp_body.clear()
        c[].resp_overflow = False
        c[].declared_len = -1

    def abort(self):
        """Abandon the response while it isn't committed: an async handler
        that then returns sends nothing, and the connection closes (an
        HTTP/2 stream is reset). The request ends incomplete. For a
        failure with no response to give (mojo_http.api: a dependency's
        cleanup raising after its phase's deadline)."""
        var a = self._open()
        if a == 0:
            return
        _conn(a)[].aborted = True

    def status(self, code: Int):
        var a = self._open()
        if a != 0 and code >= 200 and code <= 999:
            _conn(a)[].status = code

    def header(self, name: StringSpan, value: StringSpan):
        """Add a response field (`header_bytes` takes the value as bytes).
        Refused: a name that isn't a token; a value with a control byte
        other than HTAB (CR, LF and NUL would allow response splitting), or
        DEL, or a space or tab at either end; and the fields the server owns:
        Content-Length, Trailer, TE and the connection-specific ones
        (Connection, Transfer-Encoding, Keep-Alive, Upgrade, Proxy-Connection;
        use `close_connection`)."""
        self.header_bytes(name, value.as_bytes())

    def header_bytes(self, name: StringSpan, value: Span[UInt8, _]):
        """Add a response field whose value is bytes, obs-text (0x80-0xFF)
        included; refused as `header` says."""
        var a = self._open()
        if a == 0:
            return
        var vp = Int(value.unsafe_ptr())
        var vn = len(value)
        if not _safe_field_bytes(name, True) or not sendable_value(vp, vn):
            return
        if _server_field(Int(name.unsafe_ptr()), name.byte_length()):
            return
        var c = _conn(a)
        if c[].resp_headers.readable() + name.byte_length() + vn + 4 > _MAX_RESPONSE_FIELDS:
            c[].resp_overflow = True
            return
        c[].resp_headers.append_str(name)
        c[].resp_headers.append_str(": ")
        c[].resp_headers.append(vp, vn)
        c[].resp_headers.append_str("\r\n")

    def trailer(self, name: StringSpan, value: StringSpan):
        """Add a field to send after the body: HTTP/2's and HTTP/3's
        trailing HEADERS, HTTP/1.1's last chunk (a buffered body is sent
        chunked for it; HTTP/1.0 and HEAD drop them). What gRPC's
        `grpc-status` rides in. Refused as `header` refuses, and the fields
        that describe or route the content (Content-Type, Content-Encoding,
        Content-Range, Host), which RFC 9110 keeps out of trailers. Taken
        until the response ends, after a streamed body's `send`s too."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].resp_done:
            return
        var p = Int(name.unsafe_ptr())
        var n = name.byte_length()
        if not _safe_field_bytes(name, True) or not _safe_field_bytes(value, False):
            return
        if _server_field(p, n) or eq_ignore_case(p, n, "content-type") or eq_ignore_case(p, n, "content-encoding"):
            return
        if eq_ignore_case(p, n, "content-range") or eq_ignore_case(p, n, "host"):
            return
        var c = _conn(a)
        if c[].resp_trailers.readable() + n + value.byte_length() + 4 > _MAX_RESPONSE_FIELDS:
            c[].resp_overflow = True
            return
        c[].resp_trailers.append_str(name)
        c[].resp_trailers.append_str(": ")
        c[].resp_trailers.append_str(value)
        c[].resp_trailers.append_str("\r\n")

    def text(self, s: StringSpan):
        """Replace the buffered body."""
        var a = self._open()
        if a != 0:
            _conn(a)[].resp_body.clear()
            self.write_bytes(Int(s.unsafe_ptr()), s.byte_length())

    def write(self, s: StringSpan):
        """Append to the buffered body."""
        self.write_bytes(Int(s.unsafe_ptr()), s.byte_length())

    def _body_buffer(self) -> Int:
        """The buffered body (its ByteBuf's address), for a writer that
        fills it in place (mojo_http.api.json's `send_json`); 0 once the
        response can't change. Then `_body_written`."""
        var a = self._open()
        if a == 0:
            return 0
        return Int(Pointer(to=_conn(a)[].resp_body))

    def _body_written(self):
        """After `_body_buffer`'s writer: the body limit, as `write` keeps
        it."""
        var a = self._open()
        if a != 0 and _conn(a)[].resp_body.readable() > _MAX_RESPONSE_BODY:
            _conn(a)[].resp_overflow = True

    def write_byte(self, b: UInt8):
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        if c[].resp_body.readable() + 1 > _MAX_RESPONSE_BODY:
            c[].resp_overflow = True
            return
        c[].resp_body.append_byte(b)

    def write_bytes(self, b: Span[UInt8, _]):
        self.write_bytes(Int(b.unsafe_ptr()), len(b))

    def write_bytes(self, addr: Int, n: Int):
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        if c[].resp_body.readable() + n > _MAX_RESPONSE_BODY:
            c[].resp_overflow = True
            return
        c[].resp_body.append(addr, n)

    def content_length(self, n: Int):
        """Declare the length of a body sent with `send` (async handlers):
        HTTP/1.1 then sends it with a Content-Length instead of chunked
        coding, and HTTP/2 with a content-length field. Sends past `n` are
        refused (ERR_TOO_LARGE); returning before `n` bytes were sent
        aborts the response. A HEAD response carries it without a body.
        Before commitment only."""
        var a = self._open()
        if a != 0 and n >= 0:
            _conn(a)[].declared_len = n

    def close_connection(self):
        """Close the connection after this response (HTTP/2: GOAWAY, and
        the connection closes once its other streams have finished)."""
        var a = _live(self._h, self._g)
        if a != 0:
            _conn(a)[].keep_alive = False

    def stream[producer: Streamer](self):
        """Send the body incrementally: after this handler returns, the head
        is sent and `producer(Stream)` runs as a task on this worker (with
        HTTP/2, one per stream, sending as DATA frames within the stream's
        flow-control window). Any body set with `text`/`write` is sent
        first:

            res.stream[ticker]()

        For synchronous handlers; an async handler sends itself (`send`).
        """
        var a = self._open()
        if a == 0 or _conn(a)[].endpoint.is_task():
            return
        _conn(a)[].streaming = True
        _conn(a)[].streamer = _spawn_stream[producer]

    def send(self, text: StringSpan) -> StreamSend:
        """Awaitable (async handlers): send `text` as the next piece of the
        body. The first call commits the response: the status and fields
        set so far go out, with chunked transfer coding on HTTP/1.1
        (HTTP/1.0: the body ends when the connection closes), then any
        buffered body, then `text`; `send("")` commits without adding
        anything. The bytes are copied before the call can wait, so they
        needn't outlive it. Returns 0, or a negative error: ERR_CLOSED (the
        client went away, the stream was reset), ERR_TIMED_OUT
        (`write_timeout_ms`), ERR_CANCELLED, ERR_BUSY (another task is
        sending on this request). Stop then and return nonzero. Await it
        before anything else: the bytes are taken when it's called."""
        return StreamSend(self._h, self._g, Int(text.unsafe_ptr()), text.byte_length())

    def send_bytes(self, b: Span[UInt8, _]) -> StreamSend:
        return StreamSend(self._h, self._g, Int(b.unsafe_ptr()), len(b))

    def send_bytes(self, addr: Int, n: Int) -> StreamSend:
        return StreamSend(self._h, self._g, addr, n)

    def send_file(self, fd: Int, offset: Int, n: Int) -> FileSend:
        """Awaitable (async handlers): send up to `n` bytes of the open file
        `fd`, from `offset`, as the next piece of the body, as `send` does,
        but read straight into the connection's (an HTTP/2 stream's)
        buffer, and only once there's room for them: a response holds at
        most one buffer of the file, never a copy as well. Returns how many
        bytes went (fewer than `n` is usual: call again from there), or a
        negative error as `send`'s, or ERR_FILE (the file couldn't be read,
        or ended early)."""
        return FileSend(self._h, self._g, fd, offset, n)

    def send_shared(self, block: Int, offset: Int, n: Int) -> SharedSend:
        """Awaitable (async handlers): send `n` bytes of a shared block
        (`mojo_http/http/shared.mojo`), from `offset`, as the next piece of
        the body: on HTTP/2 the stream takes a reference and its DATA is
        copied from the block as it goes (no buffer per stream); on
        HTTP/1.1 at most 64 KiB is copied into the connection at a time.
        The caller keeps its own reference until this returns. Returns how
        many bytes went, or a negative error as `send`'s. Like a file, it
        doesn't start compression."""
        return SharedSend(self._h, self._g, block, offset, n)

    def websocket(self) -> WebSocket:
        """This request as a WebSocket (async handlers; HTTP/1.1, HTTP/2 and
        HTTP/3): accept it with `__await ws.accept()`, which checks the
        handshake and sends the 101 (over HTTP/2 and HTTP/3 the 200) (see
        `mojo_http/http/websocket.mojo`)."""
        return WebSocket(self._h, self._g)


@fieldwise_init
struct Stream(TrivialRegisterPassable):
    """Handle given to a streaming producer (see `Response.stream`)."""

    var _h: Int
    var _g: Int

    def send(self, text: StringSpan) -> StreamSend:
        """Awaitable: send `text` as the next piece of the body (copied
        before the call can wait). Returns 0, or a negative error (e.g. the
        client went away): stop producing then."""
        return StreamSend(self._h, self._g, Int(text.unsafe_ptr()), text.byte_length())

    def send_bytes(self, b: Span[UInt8, _]) -> StreamSend:
        return StreamSend(self._h, self._g, Int(b.unsafe_ptr()), len(b))

    def send_bytes(self, addr: Int, n: Int) -> StreamSend:
        return StreamSend(self._h, self._g, addr, n)

    def request(self) -> Request:
        """The request being answered (valid until the producer returns)."""
        return Request(self._h, self._g)


struct StreamSend:
    var h: Int
    var g: Int
    var data: Int
    var n: Int
    var first: Int
    """The first step's result: it copies the bytes into the connection.
    It runs here, when `send` is called, while the caller's bytes surely
    live: a temporary passed to `send` is destroyed before the await
    (runtime finding R3), so the copy can't wait for it."""

    def __init__(out self, h: Int, g: Int, data: Int, n: Int):
        self.h = h
        self.g = g
        self.data = data
        self.n = n
        self.first = _send_step(h, g, data, n, False)

    @always_inline
    def __await__(self) -> Int:
        var code = self.first
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _send_step(self.h, self.g, self.data, self.n, True)
        return code


struct SharedSend:
    """Awaitable for `Response.send_shared`: the bytes sent, or an error."""

    var h: Int
    var g: Int
    var block: Int
    var offset: Int
    var n: Int

    def __init__(out self, h: Int, g: Int, block: Int, offset: Int, n: Int):
        self.h = h
        self.g = g
        self.block = block
        self.offset = offset
        self.n = n

    @always_inline
    def __await__(self) -> Int:
        var code = _shared_send_step(self.h, self.g, self.block, self.offset, self.n, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _shared_send_step(self.h, self.g, self.block, self.offset, self.n, True)
        return code


struct FileSend:
    """Awaitable for `Response.send_file`: the bytes sent, or an error."""

    var h: Int
    var g: Int
    var fd: Int
    var offset: Int
    var n: Int

    def __init__(out self, h: Int, g: Int, fd: Int, offset: Int, n: Int):
        self.h = h
        self.g = g
        self.fd = fd
        self.offset = offset
        self.n = n

    @always_inline
    def __await__(self) -> Int:
        var code = _file_send_step(self.h, self.g, self.fd, self.offset, self.n, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _file_send_step(self.h, self.g, self.fd, self.offset, self.n, True)
        return code


comptime _BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


@always_inline
def _buf(addr: Int) -> _BufPtr:
    return _BufPtr(unsafe_from_address=addr)


# --------------------------------------------------------------------------
# Socket helpers (synchronous; used only inside the step function)
# --------------------------------------------------------------------------


def conn_borrow_buffers(c: ConnPtr):
    """The buffers a request needs, from the worker's pool (`http/buffer.mojo`).
    `resp_trailers` and `stream_out`, which most requests never touch, grow
    from nothing if used."""
    ref pool = exec_at(_ctx(c[].ctx)[].executor)[].io.bufs
    pool.take(c[].inbuf, 4096)
    pool.take(c[].out, 4096)
    pool.take(c[].resp_headers, 256)
    pool.take(c[].resp_body, 256)


def stream_borrow_buffers(c: ConnPtr):
    """A stream context's (HTTP/2, HTTP/3): its connection has the output."""
    ref pool = exec_at(_ctx(c[].ctx)[].executor)[].io.bufs
    pool.take(c[].inbuf, 4096)
    pool.take(c[].resp_headers, 256)
    pool.take(c[].resp_body, 256)


def conn_return_buffers(c: ConnPtr):
    """Every buffer back to the worker's pool, what's in them dropped: the
    connection is idle, or done."""
    ref pool = exec_at(_ctx(c[].ctx)[].executor)[].io.bufs
    pool.give(c[].inbuf)
    pool.give(c[].out)
    pool.give(c[].resp_headers)
    pool.give(c[].resp_trailers)
    pool.give(c[].resp_body)
    pool.give(c[].stream_out)


def _recv(c: ConnPtr, want: Int) -> Int:
    """Read into the input buffer: bytes read, 0 at EOF, IO_PENDING, or an
    error code. Waits (with the connection's deadline) when the transport
    needs the socket ready, except that it returns _NEED_FLUSH instead of
    waiting for input while responses to pipelined requests are still
    pending: those go out before any read wait."""
    if c[].inbuf.cap == 0:
        conn_borrow_buffers(c)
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


@always_inline
def conn_send(c: ConnPtr, mut b: ByteBuf) -> Int:
    """Send what `b` holds, taking out what went: how many bytes,
    WANT_READ/WANT_WRITE, or an error code. On io_uring over plain TCP, `b`
    itself becomes the send queue when that's empty (no copy), and gets the
    queue's old storage."""
    if c[].tls == 0:
        return TcpTransport.send_buf(c[].src, c[].gen, b)
    var n = c[].tx.send(c[].src, c[].gen, c[].tx_state, b.read_ptr(), b.readable())
    if n > 0:
        b.consume(n)
    return n


def _send_buf(c: ConnPtr, b: Pointer[ByteBuf, MutUntrackedOrigin]) -> Int:
    """Send a buffer's pending bytes: 1 when everything is sent, IO_PENDING,
    or an error code."""
    while True:
        var left = b[].readable()
        if left == 0:
            return 1
        var n = conn_send(c, b[])
        if n >= 0:
            pass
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


comptime _FILE_STEP = 64 * 1024
"""The most `Response.send_file` reads at a time on HTTP/1.1."""


@no_inline
def _stream_send_step(ca: Int, data: Int, n: Int, resumed: Bool) -> Int:
    """One step of `Stream.send`: 0 when sent, IO_PENDING, or an error."""
    var c = _conn(ca)
    if c[].h2_slot >= 0:
        return h2_stream_send(ca, data, n, resumed)
    if c[].h3 != 0:
        return h3_stream_send(ca, data, n, resumed)
    return _h1_send_step(ca, data, n, -1, 0, resumed)


@no_inline
def _h1_send_step(ca: Int, data: Int, n: Int, fd: Int, offset: Int, resumed: Bool) -> Int:
    """HTTP/1.1's send step: the `n` bytes at `data`, or with `fd` >= 0 up to
    `n` (at most _FILE_STEP) read from the file at `offset` into the
    output; 0 (a file: the count, kept in `file_got` while the write
    waits) when written, IO_PENDING, or an error."""
    var c = _conn(ca)
    if resumed:
        var w = io_wake_check(_ctx(c[].ctx)[].executor)
        if w != 0:
            return w
    else:
        var m = n if fd < 0 else min(n, _FILE_STEP)
        if not c[].head_out and c[].declared_len >= 0:
            # Check the whole first send (buffered prefix + these bytes)
            # against the declared length before committing anything: a
            # refused send leaves the response as it was.
            var code = c[].status
            var quiet = c[].is_head or code == 204 or code == 304 or code < 200
            if not quiet and c[].resp_body.readable() + max(m, 0) > c[].declared_len:
                return ERR_TOO_LARGE
        c[].stream_out.clear()
        c[].ext_left = 0
        if not c[].head_out:
            # An async handler's first send: the head goes first. A file
            # starting the body isn't compressed (`compress.mojo`).
            if fd >= 0:
                c[].compress_level = 0
            _begin_streamed_response(c)
            c[].stream_out.append(c[].out.read_ptr(), c[].out.readable())
            c[].out.clear()
        elif m <= 0 or c[].stream_quiet:
            # An empty chunk would terminate the body. A quiet response
            # (HEAD, 204, 304) takes a file's bytes without sending them.
            return 0 if fd < 0 else max(m, 0)
        c[].file_got = max(m, 0) if c[].stream_quiet else 0
        if m > 0 and not c[].stream_quiet and c[].zstream:
            # Coded as it goes: the piece's coded bytes framed as one chunk.
            var size = 0
            var got = m
            var coded: Int
            if fd < 0:
                coded = compress_piece(c, data, m, size)
            else:
                coded = compress_file_piece(c, fd, offset, m, got, size)
                if got <= 0:
                    c[].stream_out.clear()
                    return ERR_FILE
                c[].file_got = got
            if c[].stream_chunked:
                c[].stream_out.append_hex(size)
                c[].stream_out.append_str("\r\n")
            c[].stream_out.append(coded, size)
            if c[].stream_chunked:
                c[].stream_out.append_str("\r\n")
            c[].resp_bytes += size
        elif m > 0 and not c[].stream_quiet:
            if c[].declared_len >= 0 and c[].resp_bytes + m > c[].declared_len:
                c[].stream_out.clear()
                return ERR_TOO_LARGE
            if fd < 0 and m >= _DIRECT_MIN and not c[].stream_chunked:
                # Sent from where it is, after what's in stream_out: the
                # caller's memory stays put until the send returns (it
                # awaits it), so a large piece isn't copied first (over TLS
                # and io_uring its records are sealed straight from it).
                c[].ext_data = data
                c[].ext_left = m
                c[].resp_bytes += m
                c[].deadline = _now_ns(c) + _ctx(c[].ctx)[].config.write_timeout_ms * 1_000_000
                return _send_ext(c)
            if c[].stream_chunked:
                c[].stream_out.append_hex(m)
                c[].stream_out.append_str("\r\n")
            if fd < 0:
                c[].stream_out.append(data, m)
            else:
                c[].stream_out.reserve(m)
                var got = pread(fd, c[].stream_out.write_ptr(), m, offset)
                # A chunk's size went out first, so a chunked body takes
                # only the whole read.
                if got <= 0 or (got < m and c[].stream_chunked):
                    c[].stream_out.clear()
                    return ERR_FILE
                c[].stream_out.commit(got)
                m = got
                c[].file_got = got
            if c[].stream_chunked:
                c[].stream_out.append_str("\r\n")
            c[].resp_bytes += m
        c[].deadline = _now_ns(c) + _ctx(c[].ctx)[].config.write_timeout_ms * 1_000_000
    if c[].ext_left > 0:
        return _send_ext(c)  # resumed: stream_out, then the caller's bytes
    var r = _send_buf(c, Pointer(to=c[].stream_out).unsafe_origin_cast[MutUntrackedOrigin]())
    if r == 1:
        return 0 if fd < 0 else c[].file_got
    return r


comptime _DIRECT_MIN = 2048
"""A send of at least this much (unchunked) goes from the caller's memory
rather than through `stream_out`: below it, one write (one TLS record) for
the head and the bytes is worth the copy."""


def _send_ext(c: ConnPtr) -> Int:
    """`stream_out`, then the caller's bytes (`ext_data`): 0 when all are
    sent, IO_PENDING, or an error code. Over TLS the records are sealed
    from both together (`send_pieces`), the head and the start of the
    body in one record as when they were copied together: a record of its
    own for the head costs the client a record more a response."""
    if c[].tls != 0:
        while c[].stream_out.readable() > 0 or c[].ext_left > 0:
            var room = c[].tx.record_room(c[].tx_state)
            var a = min(c[].stream_out.readable(), room)
            var b = min(c[].ext_left, room - a)
            c[].ext_pieces[0] = c[].stream_out.read_ptr()
            c[].ext_pieces[1] = a
            c[].ext_pieces[2] = c[].ext_data
            c[].ext_pieces[3] = b
            var n = c[].tx.send_pieces(c[].src, c[].gen, c[].tx_state, Int(c[].ext_pieces.unsafe_ptr()), 2, a + b)
            if n >= 0:
                c[].stream_out.consume(a)
                c[].ext_data += b
                c[].ext_left -= b
            elif n == WANT_WRITE:
                return io_begin_wait[True](c[].src, c[].deadline)
            elif n == WANT_READ:
                return io_begin_wait[False](c[].src, c[].deadline)
            else:
                c[].ext_left = 0
                return n
        return 0
    var r = _send_buf(c, Pointer(to=c[].stream_out).unsafe_origin_cast[MutUntrackedOrigin]())
    if r != 1:
        if r < 0 and r != IO_PENDING:
            c[].ext_left = 0
        return r
    while c[].ext_left > 0:
        var n = c[].tx.send(c[].src, c[].gen, c[].tx_state, c[].ext_data, c[].ext_left)
        if n >= 0:
            c[].ext_data += n
            c[].ext_left -= n
        elif n == WANT_WRITE:
            return io_begin_wait[True](c[].src, c[].deadline)
        elif n == WANT_READ:
            return io_begin_wait[False](c[].src, c[].deadline)
        else:
            c[].ext_left = 0
            return n
    return 0


comptime _NO_LIMIT = 1 << 62


@no_inline
def _send_step(h: Int, g: Int, data: Int, n: Int, resumed: Bool) -> Int:
    """`Response.send` / `Stream.send` through a handle: ERR_CLOSED once the
    request is over, ERR_BUSY if another task is sending on it."""
    var ca = _live(h, g)
    if ca == 0:
        return ERR_CLOSED
    var c = _conn(ca)
    if c[].ws != 0:
        return ERR_CLOSED  # the response became a WebSocket
    if not resumed and c[].send_busy:
        return ERR_BUSY
    var r = _stream_send_step(ca, data, n, resumed)
    c[].send_busy = r == IO_PENDING
    return r


@no_inline
def _shared_send_step(h: Int, g: Int, block: Int, offset: Int, n: Int, resumed: Bool) -> Int:
    """`Response.send_shared` through a handle, as `_send_step`."""
    var ca = _live(h, g)
    if ca == 0:
        return ERR_CLOSED
    var c = _conn(ca)
    if c[].ws != 0:
        return ERR_CLOSED
    if not resumed and c[].send_busy:
        return ERR_BUSY
    var r: Int
    if c[].h2_slot >= 0:
        r = h2_shared_send(ca, block, offset, n, resumed)
    elif c[].h3 != 0:
        r = h3_shared_send(ca, block, offset, n, resumed)
    elif not resumed:
        if not c[].head_out:
            c[].compress_level = 0  # a file's bytes: not compressed
        var m = min(n, _FILE_STEP)
        r = _h1_send_step(ca, shared_bytes(block) + offset, m, -1, 0, False)
        if r == 0:
            r = m
        elif r == IO_PENDING:
            c[].file_got = m  # what the resumed step reports
    else:
        r = _h1_send_step(ca, 0, 0, -1, 0, True)
        if r == 0:
            r = c[].file_got
    c[].send_busy = r == IO_PENDING
    return r


@no_inline
def _file_send_step(h: Int, g: Int, fd: Int, offset: Int, n: Int, resumed: Bool) -> Int:
    """`Response.send_file` through a handle, as `_send_step`."""
    var ca = _live(h, g)
    if ca == 0:
        return ERR_CLOSED
    var c = _conn(ca)
    if c[].ws != 0:
        return ERR_CLOSED
    if not resumed and c[].send_busy:
        return ERR_BUSY
    var r: Int
    if c[].h2_slot >= 0:
        r = h2_file_send(ca, fd, offset, n, resumed)
    elif c[].h3 != 0:
        r = h3_file_send(ca, fd, offset, n, resumed)
    else:
        r = _h1_send_step(ca, 0, n, fd, offset, resumed)
    c[].send_busy = r == IO_PENDING
    return r


@no_inline
def _body_step(h: Int, g: Int, all: Bool, resumed: Bool) -> Int:
    """`Request.read` (`all`: `read_body`) through a handle: see there for
    the results; IO_PENDING to wait."""
    var ca = _live(h, g)
    if ca == 0:
        return ERR_CLOSED
    var c = _conn(ca)
    if c[].ws != 0:
        return ERR_CLOSED  # the request became a WebSocket: its input is frames
    if not resumed and c[].read_busy:
        return ERR_BUSY
    var r: Int
    if not c[].body_streamed:
        # Buffered before the handler ran: the whole body is one chunk.
        if all or c[].body_done:
            c[].chunk_len = 0
            r = 0
        else:
            c[].body_done = True
            c[].chunk_len = c[].body_len
            r = c[].body_len
    elif c[].h2_slot >= 0:
        r = h2_body_step(ca, all, resumed)
    elif c[].h3 != 0:
        r = h3_body_step(ca, all, resumed)
    else:
        var before = c[].body_done
        r = _h1_body_step(c, all, resumed)
        if c[].body_done and not before:
            _nudge_joiner(c)
    c[].read_busy = r == IO_PENDING
    return r


def _nudge_joiner(c: ConnPtr):
    """The async handler (the running task) has read its whole body: wake
    its connection, which waits for it to return, so that it starts
    watching for the client leaving (S_TASK_WAIT)."""
    var ex = exec_at(_ctx(c[].ctx)[].executor)
    var r = rec_at(ex[].current)
    if r[].joiner != 0:
        _ = ex[].wake(WaitToken(r[].joiner, r[].joiner_gen, r[].joiner_seq), WAKE_NOTIFY)


def _watching(c: ConnPtr) -> Bool:
    """Whether the connection watches its socket while the async handler
    runs: once the request's body is all read, for HTTP/1.1, unless it's an
    upgrade or the client already sent more (pipelined requests are
    answered in turn, then a FIN still closes)."""
    return (
        c[].h2_slot < 0
        and c[].h3 == 0
        and c[].body_done
        and not c[].read_busy
        and not c[].watch_off
        and not c[].peer_eof
        and c[].ws == 0
        and c[].inbuf.readable() <= c[].req_end
    )


def _client_left(c: ConnPtr) -> Bool:
    """Whether the client left while its request's handler runs: it closed
    its side or reset the connection. In cleartext a peek tells a FIN or a
    reset from a further request's bytes, which stop the watch and wait for
    their turn. Over TLS the bytes are records: the transport reads them,
    so a close_notify is the end of input too (with or without a FIN), and
    plaintext is a further request's, kept in the input buffer (in the room
    reserved before the handler started, so its views stay put)."""
    var s = src_at(c[].src)
    if s[].uring and c[].tx_state == 0:
        # io_uring (runtime/io.mojo): what's been received is queued on the
        # source, and a receive stays armed to wake the watch.
        var q = current_executor()[].io.uring_peek(c[].src)
        if q == 1:
            c[].watch_off = True
        return q == 0
    if not s[].readable and not s[].hup and not s[].uring:
        return False
    if c[].tx_state != 0:
        var room = c[].inbuf.writable()
        if room <= 0:
            c[].watch_off = True
            return False
        var n = c[].tx.recv(c[].src, c[].gen, c[].tx_state, c[].inbuf.write_ptr(), room)
        if n > 0:
            c[].inbuf.commit(n)
            c[].watch_off = True
            return False
        return not (n == WANT_READ or n == WANT_WRITE)  # 0: end of input
    var p = sys_peek(Int32(s[].fd))
    if p == PEEK_DATA:
        c[].watch_off = True
        return False
    if p == PEEK_NONE:
        s[].readable = False
        return False
    return True


def _collect_begin(c: ConnPtr):
    """`read_body` starts: the rest of the body goes into `body_buf`."""
    if c[].body_buf == 0:
        var mem = alloc(Layout[ByteBuf].single())
        mem.unsafe_ptr().unsafe_write(ByteBuf(4096))
        c[].body_buf = Int(mem^.unsafe_leak())
    _buf(c[].body_buf)[].clear()
    c[].body_collected = True
    c[].body_len = 0


def _collect(c: ConnPtr, n: Int, max_body: Int) -> Bool:
    """Move the chunk just decoded into `body_buf`; False past max_body."""
    var hl = c[].head.head_len
    if c[].body_len + n > max_body:
        return False
    _buf(c[].body_buf)[].append(c[].inbuf.ptr() + hl, n)
    c[].body_len += n
    c[].chunk_len = n
    _drop_chunk(c)
    return True


def _decode_available(c: ConnPtr) -> Int:
    """Decode what is buffered into a chunk at the end of the head: its
    length (0 if nothing), or ERR_MALFORMED. Sets `body_done` at the end."""
    var hl = c[].head.head_len
    var p = c[].inbuf.read_ptr()
    var end = c[].inbuf.readable()
    if c[].head.chunked:
        var before = c[].dec.body_len
        var r = c[].dec.feed(p, hl - before, c[].raw_pos, end, _NO_LIMIT)
        if r < 0:
            return ERR_MALFORMED
        c[].raw_pos = r
        if c[].dec.done():
            c[].body_done = True
            c[].req_end = r
        return c[].dec.body_len - before
    var n = min(end - c[].raw_pos, c[].cl_left)
    c[].cl_left -= n
    c[].raw_pos += n
    if c[].cl_left == 0:
        c[].body_done = True
        c[].req_end = c[].raw_pos
    return n


def _h1_body_step(c: ConnPtr, all: Bool, resumed: Bool) -> Int:
    var cfg = _ctx(c[].ctx)[].config
    if resumed:
        var w = io_wake_check(_ctx(c[].ctx)[].executor)
        if w != 0:
            return w
    else:
        _drop_chunk(c)
        if all:
            _collect_begin(c)
            if not c[].head.chunked and c[].cl_left > cfg.max_body:
                return ERR_TOO_LARGE
    while True:
        if c[].out.readable() > 0:
            # The 100 Continue owed to the client before it sends the body.
            var sent = _send_out(c)
            if sent != 1:
                return sent
            c[].out.clear()
        var n = _decode_available(c)
        if n < 0:
            return n
        if n > 0:
            c[].wait_since = -1  # progress
            if not all:
                c[].chunk_len = n
                return n
            if not _collect(c, n, cfg.max_body):
                return ERR_TOO_LARGE
            continue
        if c[].body_done:
            return 0
        if c[].continue_due:
            c[].continue_due = False
            c[].out.append_str("HTTP/1.1 100 Continue\r\n\r\n")
            continue
        # Wait for body bytes: the idle limit runs from when this wait began
        # (framing alone doesn't renew it), within the optional deadline.
        var now = _now_ns(c)
        if c[].wait_since < 0:
            c[].wait_since = now
        var deadline = c[].wait_since + cfg.body_idle_timeout_ms * 1_000_000
        if cfg.body_deadline_ms > 0:
            deadline = min(deadline, c[].body_start + cfg.body_deadline_ms * 1_000_000)
        if deadline <= now:
            return ERR_TIMED_OUT
        c[].deadline = deadline
        var got = _recv(c, 1)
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
    c[].head_made = True
    var ctx = _ctx(c[].ctx)
    ctx[].date.update(exec_at(ctx[].executor)[].now())
    if code == 200:
        c[].out.append(ctx[].date.ok_head.read_ptr(), ctx[].date.ok_head.readable())
    else:
        c[].out.append_str("HTTP/1.1 ")
        c[].out.append_int(code)
        c[].out.append_byte(byte[" "]())
        c[].out.append_str(reason_phrase(code))
        c[].out.append_str("\r\n")
        c[].out.append(ctx[].date.line.read_ptr(), ctx[].date.line.readable())
    if not c[].alt_svc_sent and code >= 200:
        c[].alt_svc_sent = True
        if alt_svc_due(ctx[].alt_svc, c[].resp_headers):
            c[].out.append(ctx[].alt_svc.read_ptr(), ctx[].alt_svc.readable())


def alt_svc_due(line: ByteBuf, fields: ByteBuf) -> Bool:
    """Whether to add the worker's Alt-Svc `line` to a connection's first
    response: there is one (HTTP/3 is on), and the application's `fields`
    ("name: value" CRLF lines) have none of their own (behind a port
    mapping it knows the public port; the listener doesn't)."""
    if line.readable() == 0:
        return False
    var p = fields.read_ptr()
    var e = p + fields.readable()
    while p < e:
        if e - p >= 8 and eq_ignore_case(p, 8, "alt-svc:"):
            return False
        while p < e and _byte_at(p) != 10:
            p += 1
        p += 1
    return True


@always_inline
def _byte_at(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _assemble(c: ConnPtr):
    compress_buffered(c)
    var code = c[].status
    _begin_response(c, code)
    var bodyless = code == 204 or code == 304 or code < 200
    if not bodyless:
        c[].out.append_str("Content-Length: ")
        if c[].declared_len >= 0 and (c[].is_head or c[].head_out):
            # Declared: a HEAD (what a GET would send) or a sent body.
            c[].out.append_int(c[].declared_len)
        else:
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
        c[].resp_bytes = c[].resp_body.readable()
    c[].resp_done = not c[].streaming


@no_inline
def _stream_result(t: RawTask) -> Bool:
    """Whether the finished producer returned 0."""
    from mojo_http.runtime.task import rec_at

    var r = rec_at(t.rec)
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=r[].cell)[] == 0


def _assemble_stream_head(c: ConnPtr):
    """Head for a streamed body; any body already set becomes the first
    piece. HTTP/1.1 uses chunked coding, 1.0 a close-delimited body."""
    compress_buffered(c)  # `Compress`: gzip as it goes, if allowed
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
    if not c[].is_head:
        c[].resp_bytes = first
    if first > 0 and not c[].is_head:
        if c[].stream_chunked:
            c[].out.append_hex(first)
            c[].out.append_str("\r\n")
            c[].out.append(c[].resp_body.read_ptr(), first)
            c[].out.append_str("\r\n")
        else:
            c[].out.append(c[].resp_body.read_ptr(), first)


def _append_last_chunk(c: ConnPtr):
    """A chunked body's end: the last chunk, then the trailers."""
    c[].out.append_str("0\r\n")
    c[].out.append(c[].resp_trailers.read_ptr(), c[].resp_trailers.readable())
    c[].out.append_str("\r\n")


def _assemble_buffered(c: ConnPtr):
    """A buffered response's bytes: `_assemble`'s, or, when it has trailers
    and HTTP/1.1 can carry them, the body as one chunk and the trailers
    after it."""
    var code = c[].status
    var bodyless = code == 204 or code == 304 or code < 200
    if c[].resp_trailers.readable() == 0 or bodyless or c[].is_head or c[].declared_len >= 0 or c[].head.version_minor != 1:
        _assemble(c)
        return
    _assemble_stream_head(c)
    _append_last_chunk(c)
    c[].stream_chunked = False
    c[].resp_done = True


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
    if c[].declared_len >= 0:
        # A declared length: Content-Length framing, no chunks.
        _assemble(c)
        c[].stream_chunked = False
        return
    _assemble_stream_head(c)


def _append_stream_end(c: ConnPtr):
    """A gzip-coded stream's last block and trailer, as a chunk (or as is,
    for a close-delimited body)."""
    var size = 0
    var end = stream_end(c, size)
    if c[].stream_chunked:
        c[].out.append_hex(size)
        c[].out.append_str("\r\n")
    c[].out.append(end, size)
    if c[].stream_chunked:
        c[].out.append_str("\r\n")
    c[].resp_bytes += size
    c[].zstream = False


def _head_error(c: ConnPtr, code: Int):
    """An error answer to a head that didn't parse: its views are empty
    (to `App.on_response` too), not a partial or earlier request's."""
    c[].head.reset()
    _error_response(c, code)
    if c[].request_started:
        c[].req_start = c[].head_since  # from the head's first byte (5a)


def _error_response(c: ConnPtr, code: Int):
    """Queue a minimal error response and close afterwards."""
    if c[].ctl == 0:
        _req_begin(Int(c))  # counted and reported like any request
    c[].keep_alive = False
    c[].unread = True
    c[].status = code
    c[].is_head = False
    c[].resp_headers.clear()
    c[].resp_trailers.clear()
    c[].resp_headers.append_str("Content-Type: text/plain\r\n")
    c[].resp_body.clear()
    c[].resp_body.append_int(code)
    c[].resp_body.append_byte(byte[" "]())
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
    c[].resp_trailers.clear()
    c[].resp_body.clear()
    c[].endpoint._call(_req(ca), _res(ca))
    _count_request(c)
    if c[].resp_overflow or (not c[].streaming and _declared_mismatch(c)):
        _error_response(c, 500)
        return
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
        _assemble_buffered(c)
        c[].state = S_WRITE


def _declared_mismatch(c: ConnPtr) -> Bool:
    """A buffered response whose body contradicts `content_length` (HEAD,
    204 and 304 carry no body, so they can't)."""
    var code = c[].status
    if c[].declared_len < 0 or c[].is_head or code == 204 or code == 304 or code < 200:
        return False
    return c[].resp_body.readable() != c[].declared_len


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
    _req_begin(ca)
    c[].params.clear()
    c[].resp_overflow = False
    c[].endpoint = ctx[].resolve(ctx[].app, _req(ca))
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
    c[].body_collected = False
    c[].wait_since = -1
    c[].body_start = _now_ns(c)
    if not c[].body_done or c[].watch_off:
        # Room for body reads (or a WebSocket's), so they never move the
        # head views point into. Not for a request that reads nothing
        # more: an idle connection's buffer stays small, which matters at
        # tens of thousands held.
        c[].inbuf.reserve(32 * 1024)
    if c[].body_done:
        c[].req_end = end
    else:
        if not h[].chunked:
            c[].cl_left = h[].content_length
        c[].continue_due = h[].expect_continue and avail <= end
    c[].status = 200
    c[].resp_headers.clear()
    c[].resp_trailers.clear()
    c[].resp_body.clear()
    c[].head_out = False
    c[].stream_quiet = False
    c[].streaming = False
    c[].state = S_SPAWN
    if c[].out.readable() > 0:
        _begin_flush(c)  # earlier pipelined responses go out first


def _task_done(c: ConnPtr, returned_ok: Bool):
    """An async handler returned: finish its response. A failure before the
    head went out is a 500, unless the connection itself is going away (the
    client left, or the connection was cancelled: shutdown's deadline,
    `stop`): then it just closes."""
    var ok = returned_ok
    _count_request(c)
    if c[].ws != 0:
        ws_finish(c, ok)
        return
    if not ok and not c[].head_out:
        var ex = exec_at(_ctx(c[].ctx)[].executor)
        if c[].aborted or c[].peer_eof or rec_at(ex[].current)[].cancel_requested:
            c[].keep_alive = False
            c[].state = S_CLOSE
            return
    if ok and not c[].head_out and (c[].resp_overflow or _declared_mismatch(c)):
        ok = False
    if _ctx(c[].ctx)[].draining:
        c[].keep_alive = False
    if not _finish_body(c):
        c[].keep_alive = False
        c[].unread = True
    c[].deadline = _now_ns(c) + _ctx(c[].ctx)[].config.write_timeout_ms * 1_000_000
    if c[].head_out:
        c[].streaming = False
        var declared = c[].declared_len >= 0
        var complete = ok and (not declared or c[].stream_quiet or c[].resp_bytes == c[].declared_len)
        if not complete or not (c[].stream_chunked or c[].stream_quiet or declared):
            c[].keep_alive = False  # failed, short, or a close-delimited body
        if complete and c[].zstream and not c[].stream_quiet:
            _append_stream_end(c)
        if complete and c[].stream_chunked and not c[].stream_quiet:
            _append_last_chunk(c)
        c[].resp_done = complete
        c[].state = S_WRITE
    elif not ok:
        _error_response(c, 500)
    else:
        c[].streaming = False
        _assemble_buffered(c)
        c[].state = S_WRITE


def _start_next_request(c: ConnPtr):
    """Drop the finished request's bytes; pipelined bytes move to the front
    so every request head starts at offset 0."""
    _req_end(Int(c))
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
    c[].body_collected = False
    c[].resp_overflow = False
    c[].read_busy = False
    c[].send_busy = False
    c[].watch_off = False
    c[].wait_since = -1
    c[].request_started = c[].inbuf.readable() > 0
    c[].head_since = _now_ns(c)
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
    _req_end(Int(c))  # its views are in the buffer the lingering reuses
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
        _head_error(c, 408)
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
                    _head_error(c, 431)
                    continue
                c[].scan = 0 if undecided else (avail - 3 if avail > 3 else 0)
                var r = _recv(c, 4096)
                if r == IO_PENDING:
                    if _ctx(c[].ctx)[].draining and not c[].request_started and avail == 0:
                        c[].state = S_CLOSE  # shutting down: no request here
                        continue
                    if avail == 0 and c[].out.readable() == 0:
                        conn_return_buffers(c)  # nothing to hold while waiting
                    return IO_PENDING
                if r == _NEED_FLUSH:
                    _begin_flush(c)
                    continue
                if r > 0 and not c[].request_started:
                    c[].request_started = True
                    c[].head_since = _now_ns(c)
                    c[].deadline = c[].head_since + cfg.request_timeout_ms * 1_000_000
                if r == 0:
                    _on_eof(c)  # clean between requests
                elif r < 0:
                    _on_wait_failure(c, r)
                continue
            if end > cfg.max_head:
                _head_error(c, 431)  # whole head arrived in one read
                continue
            var code = parse_complete_head(p, end, c[].head)
            if code < 0:
                _head_error(c, -code)
                continue
            var h = Pointer(to=c[].head)
            c[].keep_alive = h[].keep_alive
            c[].is_head = eq_ignore_case(p + h[].method_off, h[].method_len, "HEAD")
            c[].req_end = end
            _resolve_endpoint(ca)
            if c[].endpoint.is_task():
                c[].watch_off = is_upgrade(_req(ca))  # its handler reads the socket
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
            c[].stream_task = c[].streamer(Stream(c[].ctl, c[].ctl_gen))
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
            if ok and c[].zstream and not c[].stream_quiet:
                _append_stream_end(c)
            if c[].stream_chunked and ok:
                _append_last_chunk(c)
            else:
                c[].keep_alive = False  # close-delimited (HTTP/1.0) or failed
            c[].resp_done = ok
            c[].deadline = _now_ns(c) + cfg.write_timeout_ms * 1_000_000
            c[].state = S_WRITE
        elif st == S_WRITE:
            if (
                c[].keep_alive
                and c[].inbuf.readable() > c[].req_end
                and c[].out.readable() < _COALESCE_MAX
                and not c[].after_write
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
                    c[].resp_done = False  # known to have failed before the hook runs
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
            c[].stream_task = c[].endpoint._spawn(_req(ca), _res(ca))
            c[].state = S_TASK_WAIT
        elif st == S_TASK_WAIT:
            if not raw_done(c[].stream_task):
                # Wait for the handler, and for the client: one that leaves
                # cancels it (its Context, and the ASGI bridge, see that).
                if _watching(c) and _client_left(c):
                    c[].peer_eof = True
                    c[].keep_alive = False
                    raw_cancel(c[].stream_task)
                var tok = exec_at(ex)[].begin_wait()
                raw_set_joiner(c[].stream_task, tok)
                if _watching(c):
                    src_at(c[].src)[].set_reader(tok)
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
        elif st == S_WS_CLOSE:
            if ws_closing_step(c) == IO_PENDING:
                return IO_PENDING
            c[].state = S_CLOSE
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
    _bump(_StatsPtr(unsafe_from_address=cx[].stats)[].accepted, 1)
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
    _req_end(addr)
    _bump(_StatsPtr(unsafe_from_address=cx[].stats)[].closed, 1)
    if cx[].slot_wait.rec != 0 and cx[].connections < cx[].conn_cap:
        _ = exec_at(cx[].executor)[].wake(cx[].slot_wait, WAKE_NOTIFY)
        cx[].slot_wait = WaitToken(0, 0, 0)
    var last = cx[].conns.pop()
    if last != addr:
        cx[].conns[c[].reg] = last
        _conn(last)[].reg = c[].reg
    conn_return_buffers(c)
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[Conn].single()))
    if cx[].watch.rec != 0 and cx[].connections == 0 and cx[].pending == 0:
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
    """The application as passed to `start`; each worker serves a copy."""
    var apps: List[Int]
    """Each worker's copy, made here one after another before the workers
    start; the worker starts, uses and destroys it."""
    var app_start: def(Int, Int) thin -> None
    var app_drop: def(Int) thin -> None
    var resolve: Resolver
    var workers: Int
    var pools: Int
    """`workers` _CtlPools, one per worker, freed after the workers stop."""
    var stats: Int
    """`workers` _Stats, one per worker."""
    var response_hook: ResponseHook
    var config: ServerConfig
    var tx: TransportOps
    var tx_config: Int
    """The transport's configuration (a TlsConfig's address, or 0)."""
    var accepting: Atomic[Int]
    """Workers still accepting. The last one to stop closes the listening
    socket, so new clients are refused rather than left in the backlog."""
    var fd_closed: Bool
    var own_fds: List[Int]
    """On Linux with several workers, each worker's own listening socket
    (`fd` is the first), bound with SO_REUSEPORT: the kernel spreads new
    connections between them by their addresses, where a shared socket
    goes to whichever worker wakes first. A worker closes its own when it
    stops accepting (-1 then). Empty: every worker shares `fd`."""
    var drain_deadline: Atomic[Int]
    """When a graceful shutdown's grace period ends (monotonic ns), fixed
    when `shutdown` is called; a later call can only bring it forward."""
    var unix_path: String
    """The socket file this server bound (a `unix:` host, not inherited),
    removed when it stops listening; else empty."""
    var h3_tls: Int
    """HTTP/3's TlsConfig (ALPN h3), or 0."""
    var h3_host: String
    var h3_port: Int
    var h3_start: def(Int, Int) thin -> None
    """Starts a worker's HTTP/3 endpoint (only `start_tls` sets a real one,
    so a plain server doesn't link QUIC's TLS)."""
    var h3_token_key: List[UInt8]
    """The key of every worker's QUIC address tokens (mojo_http/quic/token.mojo):
    one per server, so a token one worker gave works on another's."""
    var client_cert: def(Int) thin -> ClientCertificate
    """For each worker's `ServerCtx.client_cert`."""

    def __init__(
        out self,
        fd: Int,
        app: Int,
        var apps: List[Int],
        app_start: def(Int, Int) thin -> None,
        app_drop: def(Int) thin -> None,
        resolve: Resolver,
        config: ServerConfig,
        tx: TransportOps,
        tx_config: Int,
        workers: Int,
    ):
        self.fd = fd
        self.app = app
        self.apps = apps^
        self.app_start = app_start
        self.app_drop = app_drop
        self.resolve = resolve
        self.workers = workers
        var m = alloc(Layout[_CtlPool](count=workers))
        for i in range(workers):
            m.unsafe_ptr().unsafe_offset(i).unsafe_write(_CtlPool())
        self.pools = Int(m^.unsafe_leak())
        var st = alloc(Layout[_Stats](count=workers))
        for i in range(workers):
            st.unsafe_ptr().unsafe_offset(i).unsafe_write(_Stats())
        self.stats = Int(st^.unsafe_leak())
        self.response_hook = _no_hook
        self.config = config
        self.tx = tx
        self.tx_config = tx_config
        self.accepting = Atomic[Int](workers)
        self.fd_closed = False
        self.own_fds = List[Int]()
        self.drain_deadline = Atomic[Int](_NO_LIMIT)
        self.unix_path = String()
        self.h3_tls = 0
        self.h3_host = String()
        self.h3_port = 0
        self.h3_start = _no_h3_start
        self.h3_token_key = List[UInt8]()
        self.client_cert = no_client_certificate


comptime _ArgsPtr = Pointer[_ServeArgs, MutUntrackedOrigin]


@no_inline
def _listen_fd(args: Int, worker: Int) -> Int:
    var a = _ArgsPtr(unsafe_from_address=args)
    return a[].own_fds[worker] if len(a[].own_fds) > 0 else a[].fd


@no_inline
def _stop_accepting(args: Int, worker: Int):
    var a = _ArgsPtr(unsafe_from_address=args)
    if len(a[].own_fds) > 0:
        # Its own socket: closed now, so the kernel sends the others its
        # share (connections already in its backlog are refused).
        SharedListener(a[].own_fds[worker]).close()
        a[].own_fds[worker] = -1
        _ = a[].accepting.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1)
        return
    if a[].accepting.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        SharedListener(a[].fd).close()
        a[].fd_closed = True
        if a[].unix_path.byte_length() > 0:
            unbind_unix(a[].unix_path)


@no_inline
def _ctx_new(args: Int, worker: Int) -> Int:
    """The worker's context, with its own copy of the application."""
    var a = _ArgsPtr(unsafe_from_address=args)
    var app = a[].apps[worker]
    a[].app_start(app, worker)
    var mem = alloc(Layout[ServerCtx].single())
    mem.unsafe_ptr().unsafe_write(
        ServerCtx(app, a[].resolve, a[].config, Int(current_executor()), a[].tx, a[].tx_config, args)
    )
    var cx = _ctx(Int(mem.unsafe_ptr()))
    cx[].app_drop = a[].app_drop
    cx[].ctl_pool = a[].pools + worker * size_of[_CtlPool]()
    cx[].stats = a[].stats + worker * size_of[_Stats]()
    cx[].response_hook = a[].response_hook
    cx[].client_cert = a[].client_cert
    var cap = a[].config.max_connections
    if cap > 0:
        cx[].conn_cap = max(1, (cap + a[].workers - 1) // a[].workers)
    # io_uring for this worker's connections (Linux; runtime/io.mojo).
    var uring = a[].config.io_uring
    var env = getenv("MOJO_HTTP_IO_URING")
    if env == "0":
        uring = False
    elif env == "1":
        uring = True
    current_executor()[].io.uring_wanted = uring
    return Int(mem^.unsafe_leak())


@no_inline
def _ctx_free(addr: Int):
    var p = _ctx(addr)
    if p[].h2_tables != 0:
        h2_tables_free(p[].h2_tables)
    h2_pool_free(p[].h2_pool)
    h3_tables_free(p[].h3_tables)
    compressor_free(p[].gzip)
    p[].app_drop(p[].app)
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
def _admit(ctx: Int):
    """A connection was accepted: it counts (and holds the context) from
    now, before its task first runs, so the next cap check sees it."""
    var cx = _ctx(ctx)
    cx[].connections += 1
    cx[].holders += 1


# ------------------------------------------- the application's own work


@no_inline
def app_work_begin(req: Request) -> Int:
    """For work an application runs after a request is over, on its worker
    (mojo_http.api's request-scope dependency cleanup): from `on_response`,
    while `req` is still live. The worker's context is held until
    `app_work_end`; a graceful shutdown waits for it, and its grace period's
    end cancels the task (`app_work_track`). The token to pass on, or 0 if
    `req` is over."""
    var a = _live(req._h, req._g)
    if a == 0 or a == _CLEANUP_CALL:
        return 0
    var ctx = _conn(a)[].ctx
    var cx = _ctx(ctx)
    cx[].holders += 1
    cx[].pending += 1
    return ctx


@no_inline
def app_work_track(ctx: Int) -> Bool:
    """From the work's task, once it runs: it is cancelled with the
    connections when the grace period ends. False if that has happened
    already (the work should take itself as cancelled)."""
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    cx[].background.append(RawTask(ex[].current, rec_at(ex[].current)[].gen))
    return not cx[].background_cancelled


@no_inline
def app_work_untrack(ctx: Int):
    """The work's task is done with it, but the work isn't (from that task):
    a later `app_work_track` and `app_work_end`, from another, finish it."""
    var cx = _ctx(ctx)
    var me = exec_at(cx[].executor)[].current
    var k = 0
    while k < len(cx[].background):
        if cx[].background[k].rec == me:
            cx[].background[k] = cx[].background[len(cx[].background) - 1]
            _ = cx[].background.pop()
            break
        k += 1


@no_inline
def app_work_end(ctx: Int):
    """The work is done (from its task): the shutdown stops waiting for it,
    and the context's hold goes."""
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    app_work_untrack(ctx)
    cx[].pending -= 1
    if cx[].watch.rec != 0 and cx[].connections == 0 and cx[].pending == 0:
        _ = ex[].wake(cx[].watch, WAKE_NOTIFY)
        cx[].watch = WaitToken(0, 0, 0)
    _ctx_release(ctx)


@no_inline
def cleanup_context(ctx: Int, deadline: Int) -> Context:
    """A context for one dependency cleanup's call (mojo_http.api's
    `CleanupContext`), on the worker of `ctx` (an `app_work_begin` token):
    live until `close_cleanup_context`, its waits ending cancelled at
    `deadline` (0: none). A control record from the worker's pool, like a
    request's: a stale copy is told by its generation."""
    var cx = _ctx(ctx)
    var pool = Pointer[_CtlPool, MutUntrackedOrigin](unsafe_from_address=cx[].ctl_pool)
    var k = pool[].free
    if k != 0:
        pool[].free = _ctl(k)[].next
    else:
        var mem = alloc(Layout[_Ctl].single())
        mem.unsafe_ptr().unsafe_write(_Ctl(cx[].executor))
        k = Int(mem^.unsafe_leak())
        pool[].all.append(k)
    _ctl(k)[].conn = _CLEANUP_CALL
    _ctl(k)[].deadline = deadline
    return Context(k, _ctl(k)[].gen)


@no_inline
def worker_drain_deadline(ctx: Int) -> Int:
    """The end of a graceful shutdown's grace period on this worker (monotonic
    ns), or 0 when it isn't draining."""
    if ctx == 0:
        return 0
    var cx = _ctx(ctx)
    if not cx[].draining:
        return 0
    return _ArgsPtr(unsafe_from_address=cx[].args)[].drain_deadline.load[ordering=Ordering.ACQUIRE]()


@no_inline
def request_ends_after_write(req: Request):
    """Make `req` end (`App.on_response`) only once its response is written
    to the transport, as it does unless HTTP/1.1 pipelining coalesces it
    with the next response (mojo_http.api's request-scope dependency
    cleanup, which runs then). HTTP/2 requests always end so."""
    var a = _live(req._h, req._g)
    if a == 0 or a == _CLEANUP_CALL:
        return
    _conn(a)[].after_write = True


@no_inline
def request_worker(req: Request) -> Int:
    """The worker context (a token for `cleanup_context`) of a live
    request, or 0."""
    var a = _live(req._h, req._g)
    if a == 0 or a == _CLEANUP_CALL:
        return 0
    return _conn(a)[].ctx


@no_inline
def close_cleanup_context(ctx: Int, c: Context):
    """The cleanup call is over: its contexts, and every copy, go stale."""
    var k = _ctl(c._h)
    if k[].gen != c._g:
        return
    k[].gen += 1
    k[].conn = 0
    k[].deadline = 0
    var pool = Pointer[_CtlPool, MutUntrackedOrigin](unsafe_from_address=_ctx(ctx)[].ctl_pool)
    k[].next = pool[].free
    pool[].free = c._h


@no_inline
def _slot_step(ctx: Int, resumed: Bool) -> Int:
    """0 when this worker may accept another connection (under its share of
    max_connections), ERR_CANCELLED, or IO_PENDING (woken when one closes)."""
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    if resumed:
        cx[].slot_wait = WaitToken(0, 0, 0)
        var w = io_wake_check(cx[].executor)
        if w == ERR_CANCELLED:
            return w
    if cx[].conn_cap == 0 or cx[].connections < cx[].conn_cap:
        return 0
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    cx[].slot_wait = ex[].begin_wait()
    return IO_PENDING


struct _ConnSlot:
    var ctx: Int

    def __init__(out self, ctx: Int):
        self.ctx = ctx

    @always_inline
    def __await__(self) -> Int:
        var code = _slot_step(self.ctx, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctx(self.ctx)[].executor))
            code = _slot_step(self.ctx, True)
        return code


@no_inline
def _begin_drain(ctx: Int):
    """Start a graceful shutdown on this worker."""
    var cx = _ctx(ctx)
    cx[].draining = True
    raw_cancel(cx[].accept_task)
    if cx[].h3_task.rec != 0 and cx[].h3_env != 0:
        # HTTP/3 drains as HTTP/2 does (GOAWAY, then each connection closes
        # once its requests are over: h3_drain), waited for as pending work.
        cx[].h3_draining = True
        cx[].pending += 1
        h3_drain(cx[].h3_env)
    var k = 0
    while k < len(cx[].conns):
        _drain_conn(cx[].conns[k])
        k += 1


def _drain_conn(addr: Int):
    """An HTTP/1.1 connection waiting for its next request is woken: it
    reads once more and serves a request whose bytes are already there
    (closing afterwards), or closes. One with a request in progress closes
    after its response (`draining` is checked then). HTTP/2 sends a GOAWAY
    and finishes its streams."""
    var c = _conn(addr)
    if c[].state == S_H2:
        if c[].h2 != 0:
            h2_drain(c[].h2)
        return
    if c[].ws != 0:
        ws_drain(c)  # a WebSocket closes with 1001
        return
    if c[].state == S_HEAD and not c[].request_started:
        var src = src_at(c[].src)
        if src[].r_rec != 0:
            _ = exec_at(_ctx(c[].ctx)[].executor)[].wake(WaitToken(src[].r_rec, src[].r_gen, src[].r_seq), WAKE_NOTIFY)


@no_inline
def _cancel_conns(ctx: Int):
    var cx = _ctx(ctx)
    if cx[].h3_task.rec != 0:
        raw_cancel(cx[].h3_task)  # its connections close at once (H3_NO_ERROR)
    var k = 0
    while k < len(cx[].conns):
        raw_cancel(_conn(cx[].conns[k])[].task)
        k += 1
    cx[].background_cancelled = True
    k = 0
    while k < len(cx[].background):
        raw_cancel(cx[].background[k])
        k += 1


@no_inline
def _conns_closed_step(ctx: Int, resumed: Bool) -> Int:
    """0 once every connection has closed, ERR_TIMED_OUT at the grace
    deadline, ERR_CANCELLED, or IO_PENDING. The deadline is read again at
    every wake: a later `shutdown` may have brought it forward (it also
    wakes this wait)."""
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    if resumed:
        var w = io_wake_check(cx[].executor)
        cx[].watch = WaitToken(0, 0, 0)
        if w == ERR_CANCELLED:
            return w
    if cx[].connections == 0 and cx[].pending == 0:
        return 0
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    var deadline = _ArgsPtr(unsafe_from_address=cx[].args)[].drain_deadline.load[ordering=Ordering.ACQUIRE]()
    if deadline <= ex[].now():
        return ERR_TIMED_OUT
    cx[].watch = ex[].begin_wait()
    ex[].arm_timer(deadline, cx[].watch)
    ex[].drain_waiters.append(cx[].watch)
    return IO_PENDING


struct _ConnsClosed:
    var ctx: Int

    def __init__(out self, ctx: Int):
        self.ctx = ctx

    @always_inline
    def __await__(self) -> Int:
        var code = _conns_closed_step(self.ctx, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctx(self.ctx)[].executor))
            code = _conns_closed_step(self.ctx, True)
        return code


__async def _http_supervisor(ctx: Int) -> Int:
    """Waits for `HttpServer.shutdown`, drains this worker's connections,
    and cancels those still open when the grace period ends. Under `stop`
    it is cancelled with everything else."""
    var st = __await wait_drain()
    if st.ok():
        _begin_drain(ctx)
        var code = __await _ConnsClosed(ctx)
        if code == ERR_TIMED_OUT:
            _cancel_conns(ctx)
    _ctx_release(ctx)
    return 0


__async def _http_worker(worker: Int, args: Int) -> Int:
    var ctx = _ctx_new(args, worker)
    var l = SharedListener(_listen_fd(args, worker)).attach()
    if l.src == 0:
        _stop_accepting(args, worker)
        _ctx_release(ctx)
        return 1
    _ctx_start(ctx)
    _h3_begin(ctx, args)
    spawn(_http_supervisor(ctx)).detach()
    while True:
        if __await _ConnSlot(ctx) != 0:
            l.close()  # cancelled while at the connection cap
            _stop_accepting(args, worker)
            _ctx_release(ctx)
            return 0
        var a = __await l.accept()
        if a.ok():
            _admit(ctx)
            spawn(_serve_conn(a.stream.src, a.stream.gen, ctx)).detach()
        elif a.err == ERR_CANCELLED:
            # `stop` (everything is cancelled) or `shutdown` (the
            # supervisor drains the connections). The context lives until
            # its last holder is done.
            l.close()
            _stop_accepting(args, worker)
            _ctx_release(ctx)
            return 0
        else:
            _ = __await sleep_ms(10)  # EMFILE etc.: back off


def _free_app[A: App](addr: Int):
    var p = Pointer[A, MutUntrackedOrigin](unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[A].single()))


def _app_copy[A: App](template: Int) -> Int:
    """A worker's own instance (made on the starting thread)."""
    var t = Pointer[A, MutUntrackedOrigin](unsafe_from_address=template)
    var mem = alloc(Layout[A].single())
    mem.unsafe_ptr().unsafe_write(t[].copy())
    return Int(mem^.unsafe_leak())


def _app_start[A: App](addr: Int, worker: Int):
    """Start a worker's instance, on that worker."""
    Pointer[A, MutUntrackedOrigin](unsafe_from_address=addr)[].start(worker)


def _app_drop[A: App](addr: Int):
    """Stop and free a worker's instance (on its worker, once its last
    connection is done)."""
    Pointer[A, MutUntrackedOrigin](unsafe_from_address=addr)[].stop()
    _free_app[A](addr)


def _no_app_drop(addr: Int):
    pass


def _no_h3_start(ctx: Int, args: Int):
    pass


@no_inline
def _h3_begin(ctx: Int, args: Int):
    var a = _ArgsPtr(unsafe_from_address=args)
    a[].h3_start(ctx, args)


def _h3_start(ctx: Int, args: Int):
    """A worker's HTTP/3 endpoint: its UDP socket and task (`start_tls`
    sets this with `config.h3`)."""
    var a = _ArgsPtr(unsafe_from_address=args)
    var env = h3_endpoint(
        ctx, a[].h3_tls, a[].h3_host, a[].h3_port, a[].config.h3_retry, Int(a[].h3_token_key.unsafe_ptr())
    )
    if env == 0:
        return  # no UDP socket: HTTP/1.1 and HTTP/2 go on
    _ctx(ctx)[].holders += 1
    _ctx(ctx)[].h3_env = env
    var alt = Pointer(to=_ctx(ctx)[].alt_svc)
    alt[].append_str('Alt-Svc: h3=":')
    alt[].append_int(a[].h3_port)
    alt[].append_str('"; ma=86400\r\n')
    spawn(_h3_task(env, ctx)).detach()


@no_inline
def _h3_task_begin(ctx: Int):
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    cx[].h3_task = RawTask(ex[].current, rec_at(ex[].current)[].gen)


@no_inline
def _h3_task_end(env: Int, ctx: Int):
    h3_endpoint_free(env)
    var cx = _ctx(ctx)
    cx[].h3_task = RawTask(0, 0)
    cx[].h3_env = 0
    if cx[].h3_draining:
        # Drained (or stopped at the grace period's end): the shutdown
        # stops waiting for it.
        cx[].h3_draining = False
        cx[].pending -= 1
        if cx[].watch.rec != 0 and cx[].connections == 0 and cx[].pending == 0:
            _ = exec_at(cx[].executor)[].wake(cx[].watch, WAKE_NOTIFY)
            cx[].watch = WaitToken(0, 0, 0)
    _ctx_release(ctx)


__async def _h3_task(env: Int, ctx: Int) -> Int:
    _h3_task_begin(ctx)
    var code = __await serve_quic(h3_server_of(env))
    _h3_task_end(env, ctx)
    return code


def _no_hook(app: Int, req: Request, info: ResponseInfo):
    pass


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
    var _h3_tls: Int
    """HTTP/3's TlsConfig (`config.h3`), or 0; freed as `_tls` is."""
    var _tls_reload: def(Int, Int, StringSpan, StringSpan) raises thin -> None
    """`reload_tls`'s work (set by `start_tls`, as `_tls_free` is)."""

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
        self._h3_tls = 0
        self._tls_reload = _no_tls_reload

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
    def start_driven[A: App](
        var app: A,
        host: StringSpan,
        port: Int,
        config: ServerConfig = ServerConfig.default(),
    ) raises -> HttpServer:
        """Serve with one worker on the calling thread, driven by that
        thread's own event loop instead of a thread of its own: the host
        calls `drive` whenever `poll_fd` is readable, when the delay `drive`
        returned has passed, and after waking one of its tasks
        (`post_notice_here`). The ASGI bridge's inline mode runs the HTTP
        side this way, on Python's thread."""
        return HttpServer._start(app^, host, port, 1, config, transport_ops[TcpTransport](), 0, driven=True)

    def drive(self) -> Int:
        """A driven server's turn (`start_driven`): the nanoseconds until
        its next timer, -1 (none) or -2 (its worker has finished)."""
        return self.group.drive()

    def poll_fd(self) -> Int:
        """A driven server's poller fd: readable when `drive` has work."""
        return self.group.poll_fd()

    @staticmethod
    def start_tls(
        handler: Handler,
        host: StringSpan,
        port: Int,
        cert_pem: StringSpan,
        key_pem: StringSpan,
        workers: Int = 1,
        config: ServerConfig = ServerConfig.default(),
        client_auth: ClientAuth = ClientAuth(),
    ) raises -> HttpServer:
        return HttpServer.start_tls(FnApp(handler), host, port, cert_pem, key_pem, workers, config, client_auth)

    @staticmethod
    def start_tls[A: App](
        var app: A,
        host: StringSpan,
        port: Int,
        cert_pem: StringSpan,
        key_pem: StringSpan,
        workers: Int = 1,
        config: ServerConfig = ServerConfig.default(),
        client_auth: ClientAuth = ClientAuth(),
    ) raises -> HttpServer:
        """Like `start`, over TLS 1.3 (mojo_http/tls): `cert_pem` holds the
        certificate chain (leaf first), `key_pem` its unencrypted private
        key (ECDSA P-256 or RSA). ALPN offers h2 (with `config.h2`) and
        http/1.1. `client_auth` asks clients for certificates (mutual TLS:
        `ClientAuth.required(ca_pem)` or `.optional(ca_pem)`), over every
        protocol; handlers see them with `Request.client_certificate`.
        `reload_tls` replaces the certificate while the server runs."""
        var tls = _tls_config_new(cert_pem, key_pem, H2_ALPN if config.h2 else HTTP11_ALPN, client_auth)
        var h3_tls = 0
        if config.h3:
            # QUIC's own: ALPN h3 only (its TLS runs without records).
            try:
                h3_tls = _tls_config_new(cert_pem, key_pem, H3_ALPN, client_auth)
            except e:
                _free_tls_config(tls)
                raise e^
        # One key for every worker's QUIC address tokens.
        var token_key = List[UInt8](length=TOKEN_KEY_LEN, fill=0)
        if config.h3 and not random_bytes(Int(token_key.unsafe_ptr()), TOKEN_KEY_LEN):
            _free_tls_config(tls)
            _free_tls_config(h3_tls)
            raise Error("HTTP/3: no random bytes for the token key")
        var server = HttpServer._start(
            app^,
            host,
            port,
            workers,
            config,
            transport_ops[TlsTransport](),
            tls,
            h3_tls=h3_tls,
            h3_start=_h3_start,
            h3_token_key=token_key,
            client_cert=tls_client_certificate,
        )
        server._tls_free = _free_tls_config
        server._h3_tls = h3_tls
        server._tls_reload = _reload_tls_configs
        return server^

    @staticmethod
    def start_driven_tls[A: App](
        var app: A,
        host: StringSpan,
        port: Int,
        cert_pem: StringSpan,
        key_pem: StringSpan,
        config: ServerConfig = ServerConfig.default(),
        client_auth: ClientAuth = ClientAuth(),
    ) raises -> HttpServer:
        """`start_driven` over TLS 1.3, with `start_tls`'s certificate, key
        and client certificates."""
        var tls = _tls_config_new(cert_pem, key_pem, H2_ALPN if config.h2 else HTTP11_ALPN, client_auth)
        var server = HttpServer._start(
            app^, host, port, 1, config, transport_ops[TlsTransport](), tls, driven=True, client_cert=tls_client_certificate
        )
        server._tls_free = _free_tls_config
        server._tls_reload = _reload_tls_configs
        return server^

    def reload_tls(self, cert_pem: StringSpan, key_pem: StringSpan) raises:
        """Replace the certificate chain and key (as `start_tls` takes
        them) while the server runs, HTTP/3's included: handshakes from now
        on present the new ones; connections already open, and handshakes
        already under way, keep theirs. Raises, changing nothing, if the
        pair is unusable (a key that doesn't match, an unsupported kind),
        or if the server isn't serving TLS. Safe from any thread."""
        if self._tls == 0:
            raise Error("reload_tls: this server isn't serving TLS")
        self._tls_reload(self._tls, self._h3_tls, cert_pem, key_pem)

    @staticmethod
    def _start[A: App](
        var app: A,
        host: StringSpan,
        port: Int,
        workers: Int,
        config: ServerConfig,
        tx: TransportOps,
        tls: Int,
        driven: Bool = False,
        h3_tls: Int = 0,
        h3_start: def(Int, Int) thin -> None = _no_h3_start,
        h3_token_key: List[UInt8] = List[UInt8](),
        client_cert: def(Int) thin -> ClientCertificate = no_client_certificate,
    ) raises -> HttpServer:
        # Several threaded workers on Linux: a listening socket each, with
        # SO_REUSEPORT, the first deciding the port (`_ServeArgs.own_fds`).
        # A Unix-domain socket is one, shared.
        var unix = unix_path(host)
        var own = CompilationTarget.is_linux() and workers > 1 and not driven and unix.byte_length() == 0
        var listener = SharedListener.bind(host, port, backlog=4096, reuse_port=config.reuse_port or own)
        var own_fds = List[Int]()
        if own:
            own_fds.append(listener.fd)
            for _ in range(1, workers):
                own_fds.append(SharedListener.bind(host, listener.local_port(), backlog=4096, reuse_port=True).fd)
        var m = alloc(Layout[A].single())
        m.unsafe_ptr().unsafe_write(app^)
        var app_addr = Int(m^.unsafe_leak())
        var a = alloc(Layout[_ServeArgs].single())
        var apps = List[Int](capacity=workers)
        for _ in range(workers):
            apps.append(_app_copy[A](app_addr))
        a.unsafe_ptr().unsafe_write(
            _ServeArgs(listener.fd, app_addr, apps^, _app_start[A], _app_drop[A], _resolve[A], config, tx, tls, workers)
        )
        a.unsafe_ptr()[].response_hook = _on_response[A]
        a.unsafe_ptr()[].client_cert = client_cert
        a.unsafe_ptr()[].own_fds = own_fds^
        if unix.byte_length() > 0 and getenv(LISTEN_FD_ENV).byte_length() == 0:
            a.unsafe_ptr()[].unix_path = String(unix)
        if h3_tls != 0:
            a.unsafe_ptr()[].h3_tls = h3_tls
            a.unsafe_ptr()[].h3_host = String(host)
            a.unsafe_ptr()[].h3_port = listener.local_port()
            a.unsafe_ptr()[].h3_start = h3_start
            a.unsafe_ptr()[].h3_token_key = h3_token_key.copy()
        var args = Int(a^.unsafe_leak())
        var group = WorkerGroup.start_driven[_http_worker](args) if driven else WorkerGroup.start[_http_worker](workers, args)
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
        cancel whatever is still open `grace_ms` after this call. Calling
        it again can bring that deadline forward, never push it back;
        `stop` cancels at once. Returns at once; `join` waits. Safe from any
        thread."""
        var a = _ArgsPtr(unsafe_from_address=self._args)
        var deadline = monotonic_ns() + grace_ms * 1_000_000
        var current = a[].drain_deadline.load[ordering=Ordering.ACQUIRE]()
        while deadline < current:
            if a[].drain_deadline.compare_exchange(current, deadline):
                break
        self.group.drain()

    def stats(self) -> ServerStats:
        """Totals over every worker so far (safe from any thread while the
        server is alive; each counter is read on its own, so a snapshot
        taken under load may be off by the requests in flight)."""
        var p = _ArgsPtr(unsafe_from_address=self._args)
        var t = ServerStats(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var closed = 0
        for i in range(p[].workers):
            var st = _StatsPtr(unsafe_from_address=p[].stats).unsafe_offset(i)
            t.accepted += st[].accepted.load[ordering=Ordering.RELAXED]()
            closed += st[].closed.load[ordering=Ordering.RELAXED]()
            t.requests += st[].requests.load[ordering=Ordering.RELAXED]()
            t.aborted += st[].aborted.load[ordering=Ordering.RELAXED]()
            t.body_bytes += st[].body_bytes.load[ordering=Ordering.RELAXED]()
            t.s1xx += st[].s1xx.load[ordering=Ordering.RELAXED]()
            t.s2xx += st[].s2xx.load[ordering=Ordering.RELAXED]()
            t.s3xx += st[].s3xx.load[ordering=Ordering.RELAXED]()
            t.s4xx += st[].s4xx.load[ordering=Ordering.RELAXED]()
            t.s5xx += st[].s5xx.load[ordering=Ordering.RELAXED]()
        t.connections = t.accepted - closed
        return t

    def wait_for_signal(self) -> Int:
        """Block the calling thread, normally the main one, until SIGTERM or
        SIGINT arrives, and return its number. A container or service
        manager stops a server with SIGTERM: call `shutdown` then, for a
        graceful stop. A second signal after this returns ends the process
        at once (`mojo_http/platform/signal.mojo`)."""
        var sig = wait_stop_signal()
        unblock_stop_signals()
        return sig

    def join(mut self) -> Int:
        var failures = self.group.join()
        return failures

    def __deinit__(deinit self):
        _ = self.group.join()
        var p = _ArgsPtr(unsafe_from_address=self._args)
        if len(p[].own_fds) > 0:
            for fd in p[].own_fds:
                if fd >= 0:
                    SharedListener(fd).close()
        elif not p[].fd_closed:
            self.listener.close()
            if p[].unix_path.byte_length() > 0:
                unbind_unix(p[].unix_path)
        # The workers are done: no handle can reach the control records now.
        var pools = Pointer[_CtlPool, MutUntrackedOrigin](unsafe_from_address=p[].pools)
        for i in range(p[].workers):
            pools.unsafe_offset(i).unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=pools).unsafe_with_layout(Layout[_CtlPool](count=p[].workers)))
        var stats = _StatsPtr(unsafe_from_address=p[].stats)
        for i in range(p[].workers):
            stats.unsafe_offset(i).unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=stats).unsafe_with_layout(Layout[_Stats](count=p[].workers)))
        p.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_ServeArgs].single()))
        self._app_free(self._app)
        if self._tls != 0:
            self._tls_free(self._tls)
        if self._h3_tls != 0:
            self._tls_free(self._h3_tls)


def _no_tls_free(addr: Int):
    pass


def _tls_config_new(cert_pem: StringSpan, key_pem: StringSpan, alpn: StringSpan, client_auth: ClientAuth) raises -> Int:
    """A TlsConfig on the heap (its address), asking for client
    certificates as `client_auth` says."""
    var mem = alloc(Layout[TlsConfig].single())
    try:
        mem.unsafe_ptr().unsafe_write(TlsConfig(cert_pem, key_pem, alpn))
    except e:
        dealloc(mem^)
        raise e^
    var addr = Int(mem^.unsafe_leak())
    if client_auth.mode != CLIENT_AUTH_NONE:
        try:
            Pointer[TlsConfig, MutUntrackedOrigin](unsafe_from_address=addr)[].set_client_auth(
                client_auth.mode, client_auth.ca_pem
            )
        except e:
            _free_tls_config(addr)
            raise e^
    return addr


def _reload_tls_configs(tls: Int, h3_tls: Int, cert_pem: StringSpan, key_pem: StringSpan) raises:
    var configs = List[Int]()
    configs.append(tls)
    configs.append(h3_tls)
    tls_reload(configs, cert_pem, key_pem)


def _no_tls_reload(tls: Int, h3_tls: Int, cert_pem: StringSpan, key_pem: StringSpan) raises:
    raise Error("reload_tls: this server isn't serving TLS")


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
    """Serve an application until SIGTERM or SIGINT, then shut down
    gracefully: requests in progress get up to 10 s to finish (see
    `HttpServer.start`, `HttpServer.shutdown`). A second signal stops it at
    once."""
    var server = HttpServer.start(app^, host, port, workers, config)
    print("mojo_http listening on", host, "port", server.port(), "with", workers, "worker(s)", flush=True)
    _stop_on_signal(server)


def serve_tls(
    handler: Handler,
    host: StringSpan,
    port: Int,
    cert_pem: StringSpan,
    key_pem: StringSpan,
    workers: Int = 1,
    config: ServerConfig = ServerConfig.default(),
    client_auth: ClientAuth = ClientAuth(),
) raises:
    serve_tls(FnApp(handler), host, port, cert_pem, key_pem, workers, config, client_auth)


def serve_tls[A: App](
    var app: A,
    host: StringSpan,
    port: Int,
    cert_pem: StringSpan,
    key_pem: StringSpan,
    workers: Int = 1,
    config: ServerConfig = ServerConfig.default(),
    client_auth: ClientAuth = ClientAuth(),
) raises:
    """Serve HTTPS (TLS 1.3) until SIGTERM or SIGINT, then shut down
    gracefully, as `serve` does; see `HttpServer.start_tls`."""
    var server = HttpServer.start_tls(app^, host, port, cert_pem, key_pem, workers, config, client_auth)
    print("mojo_http (TLS 1.3) listening on", host, "port", server.port(), "with", workers, "worker(s)", flush=True)
    _stop_on_signal(server)


def _stop_on_signal(mut server: HttpServer):
    """`serve`'s ending: wait for a stop signal, drain, join."""
    var sig = server.wait_for_signal()
    print("mojo_http: signal", sig, "- finishing requests in progress (10 s at most)", flush=True)
    server.shutdown(grace_ms=10_000)
    _ = server.join()
    print("mojo_http: stopped", flush=True)
