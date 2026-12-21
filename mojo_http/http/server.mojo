"""HTTP/1.1 connections: their state, how they send, how a response is assembled,
and the state machine (`_conn_step`). What a handler holds is in `handles.mojo`, and a
server's start and stop in `lifecycle.mojo`.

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
  stream). With `ServerConfig.h1` off no other connection is served.
- Shutdown: `stop` cancels everything at once. `shutdown(grace_ms)` drains
  instead: each worker's supervisor task stops accepting, closes idle
  connections, lets requests in progress finish (their responses close
  the connection; HTTP/2 gets a GOAWAY) and cancels what is left when the
  grace period ends. The per-worker context is freed by whichever of its
  holders (accept loop, supervisor, connections) finishes last.
"""

from std.atomic import Atomic, Ordering
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memmove
from std.sys import CompilationTarget, size_of

from mojo_http.h2.frame import PREFACE, PREFACE_LEN
from mojo_http.h2.server import h2_body_step, h2_file_send, h2_shared_send, h2_step, h2_stream_send
from mojo_http.h3.server import h3_body_step, h3_file_send, h3_shared_send, h3_stream_send
from .shared import shared_bytes
from .compress import compress_buffered, compress_file_piece, compress_piece, stream_end
from mojo_http.net.tcp import adopt_connection
from mojo_http.net.transport import (
    LINGER_BYTES,
    LINGER_NS,
    PROTO_H2,
    PROTO_HTTP11,
    WANT_READ,
    WANT_WRITE,
    TcpTransport,
    TransportOps,
)
from mojo_http.platform.clock import deadline_after, ms_to_ns
from mojo_http.platform.fs import pread
from mojo_http.platform.socket import IPPROTO_TCP, TCP_QUICKACK, sys_setsockopt_int
from mojo_http.platform.socket import PEEK_DATA, PEEK_NONE, Ipv6, sys_peek
from mojo_http.runtime import spawn
from mojo_http.runtime._coro import suspend_into
from mojo_http.tls.identity import ClientCertificate, no_client_certificate
from mojo_http.runtime.executor import (
    RawTask,
    current_executor,
    exec_at,
    raw_cancel,
    raw_cancel_first,
    raw_done,
    raw_join_step,
    raw_release,
    raw_set_joiner,
    task_hint,
)
from mojo_http.runtime.io import (
    ERR_CLOSED,
    ERR_TIMED_OUT,
    GUARD_KEEP,
    GUARD_LEFT,
    GUARD_OFF,
    IO_PENDING,
    guard_on_hangup,
    guard_with_check,
    src_at,
)
from mojo_http.runtime.io_wait import io_begin_wait, io_begin_wait_room, io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at
from .app import AsyncHandler, Endpoint, HeadHook, ResponseHook, Resolver, _no_head_hook
from .balance import (
    BALANCE_ABOVE,
    BALANCE_GAP,
    BALANCE_HIGH,
    balance_give_place,
    balance_post,
    balance_survey,
    moved_at,
    moved_drop,
    moved_free,
    moved_new,
)
from .buffer import ByteBuf
from .parser import (
    ChunkedDecoder,
    RequestHead,
    eq_ignore_case,
    is_head_method,
    find_head_end,
    load4,
    parse_head_at,
)
from .response import DateCache, reason_phrase
from .settings import load_settings
from .websocket import WS_LINGER, WebSocket, is_upgrade, ws_closing_step, ws_finish, ws_held
from .handles import (
    Context,
    ERR_BUSY,
    ERR_FILE,
    ERR_MALFORMED,
    ERR_TOO_LARGE,
    Request,
    Response,
    Stream,
    _CLEANUP_CALL,
    _Ctl,
    _CtlPool,
    _buf,
    _ctl,
    _live,
    _req,
    _req_begin,
    app_head,
    _req_end,
    _res,
)
from .lifecycle import (
    _ArgsPtr,
    _ctx_release,
    _no_app_drop,
    _no_hook,
)

comptime Handler = def(Request, Response) thin -> None
comptime Streamer = __async def(Stream) thin -> Int
"""A streaming body producer, run after the handler opts in with
`Response.stream[producer]()`: as a task of its own, or awaited by the
handler's task when that is a middleware's (`produce_registered`). Return
0 normally; any other value closes the connection after the stream ends."""


@no_inline
def start_producer(c: ConnPtr) -> RawTask:
    """The producer a synchronous handler registered (`Response.stream`),
    started as a task of its own once the response's head is out."""
    return spawn(c[].streamer(Stream(c[].ctl, c[].ctl_gen))).into_raw()


def _no_handler(req: Request, res: Response):
    pass


__async def _no_stream(s: Stream) -> Int:
    return 0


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
    clients wait in the listen backlog). It can't be fewer than the workers:
    each has its own listening socket on Linux, and the kernel would go on
    sending clients to a worker with no share."""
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
    var pin_workers: Bool
    """With a worker for each CPU the process may use, keep each on its own (Linux):
    what's in its caches stays there, and at a high rate the tail latency is much lower.
    Turn it off to share the CPUs with other busy work, which a pinned worker can't
    move away from. With fewer workers or more, they aren't pinned."""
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
    (NEW_TOKEN) skips it. Off by default, as in nginx's `quic_retry`; a
    worker with 100 QUIC connections whose handshake is neither complete nor
    failed asks for one all the same, until there are fewer."""
    var io_uring: Bool
    """Linux: accepted connections' reads and writes go through each
    worker's io_uring (runtime/io.mojo), batched into one system call per
    turn of its loop rather than two per request. On by default; a kernel
    before 5.19 (provided-buffer rings) or a container that refuses
    io_uring (Docker's default seccomp profile) gets epoll as before. The
    environment's MOJO_HTTP_IO_URING (0 or 1) overrides it. Elsewhere it
    does nothing."""
    var date_header: Bool
    """Send a `Date` header (on by default; RFC 9110 asks it of a server with a clock).
    Turn it off behind a proxy that adds its own (nginx and Caddy do), where it's bytes the
    proxy replaces: with many pipelined requests, fewer packets a batch."""
    var share_idle_core: Bool
    """Workers kept each on its own CPU (`pin_workers`) all run on the first two of those
    CPUs while the server uses under two fifths of one, and go back the moment there's more
    to do (runtime/share.mojo). A nearly idle server then answers from warm cores, where
    each worker's own had gone cold since its last request: a seventh less CPU a request at
    10,000 requests a second over 16 workers, and a far shorter tail. On by default; turn it
    off if those two CPUs have other work the server shouldn't crowd, or if a sudden flood
    after quiet matters more than the quiet (the workers spread as it arrives, and that
    moment shows in the flood's first latencies)."""
    var max_upload: Int
    """Largest multipart body (a form with files) a route of `mojo_http.api` takes, bytes:
    256 MiB. Beyond: 413. Such a body is streamed, so `max_body` doesn't bound it; this
    does, and `max_upload_memory` bounds how much of it is in memory. An `Api` whose own
    `max_upload` is set uses that instead."""
    var max_upload_memory: Int
    """How much of one multipart body is kept in memory, bytes: 8 MiB of its files, and as
    much again of its other fields. A file part that would take the files past it goes to a
    temporary file at once, however small; fields past it are refused (413). The body is
    received before the route's dependencies run, so this is what any client can make the
    server hold for a request, whoever it is."""
    var shutdown_grace_ms: Int
    """How long a graceful stop lets requests in progress finish before it cancels them:
    10 s. It is what `serve`, `serve_tls` and the ASGI server give a SIGTERM or SIGINT, and
    what `HttpServer.shutdown()` uses when it isn't given a figure. A service whose responses
    take longer (a long computation, a stream) raises it, and its supervisor's own stop
    timeout with it. 0 is no grace: what is in progress is cancelled at once (less than 0,
    which only a program can write, is 0). There is no most: a figure longer than the clock
    counts, 146 years, is a stop that waits for every request however long it takes."""
    var h1: Bool
    """Serve HTTP/1.1 (the default). Off, the listener speaks HTTP/2 alone, and `h2` must
    be on: in cleartext a connection opens with HTTP/2's preface (prior knowledge, as a gRPC
    service or a backend behind a proxy that speaks h2c is reached) or is closed with no
    answer, since what doesn't is not using HTTP/2 (RFC 9113 3.4) and HTTP/1.1 isn't spoken
    here; over TLS `h2` is the one protocol offered. WebSockets are then HTTP/2's (RFC
    8441). HTTP/3 is `h3`'s business either way."""
    var memory_budget: Int
    """How much memory the server's container may hold before the server sheds
    connections, in bytes. 0, the default, works it out as the server takes its first
    connection, from what the application holds by then: the container's memory limit
    (a cgroup's `memory.max`) less a quarter of what the application leaves of it (less
    256 MiB where that is little), or, with no limit, the machine's memory less half of
    what this process leaves of it. Less than 0 is no budget.

    Every other limit here is one connection's. This one is for their sum: twenty
    thousand connections each within its limits hold more than most machines have, and
    the kernel's own buffers for their sockets are charged to the same container. While
    what is held stays under the budget nothing changes. Past it, each worker closes the
    connections holding the most, heaviest first (its share of what is held over the
    budget less an eighth of what it leaves the connections, the application's own memory
    being what was held before the first of them), and again when more is held than that
    left; a connection holding less than 16 KiB is never one of them, so ordinary
    requests go on being answered (`mojo_http/http/budget.mojo` has the rules,
    docs/DEPLOYING.md the account). What is compared is the kernel's own count
    (`mojo_http/platform/memory.mojo`), so a budget given in bytes is for everything in
    the container: other processes, and this one's memory that is nobody's buffer. So is
    the automatic one for what an application comes to hold after the first connection:
    one that grows far past what it started with is given a budget in bytes."""
    var balance_workers: Bool
    """A worker that is busy nearly all the time while others are not hands some of its
    connections on to them (the default; `http/balance.mojo`): plain HTTP/1.1
    connections, each as a request of its begins, with nothing of an earlier one left
    to send. The kernel spreads connections evenly between the workers; this is for
    when what they ask for is not even. Off, a connection stays with the worker that
    accepted it, as one over TLS or HTTP/2 does either way."""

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
            True,
            False,
            False,
            False,
            True,
            True,
            True,
            256 * 1024 * 1024,
            8 * 1024 * 1024,
            10_000,
            True,
            0,
            True,
        )

    @staticmethod
    def load(path: StringSpan) raises -> Self:
        """The defaults with a settings file's on top of them: see `http/settings.mojo`."""
        return load_settings(path)


# --------------------------------------------------------------------------
# Per-worker context and per-connection state
# --------------------------------------------------------------------------


def no_h3_shed(env: Int, need: Int, sums: Int) -> Int:
    return 0


def no_tls_held(state: Int) -> Int:
    return 0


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
    var shed: Atomic[Int]
    var moved: Atomic[Int]
    var _pad: Array[Int, 4]

    def __init__(out self):
        comptime assert size_of[Self]() == 128, "_Stats is padded to 128 bytes"
        self._pad = Array[Int, 4](fill=0)
        self.shed = Atomic[Int](0)
        self.moved = Atomic[Int](0)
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
    a.store[ordering=Ordering.relaxed](a.load[ordering=Ordering.relaxed]() + n)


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
    var shed: Int
    """Connections closed to keep within the memory budget (`ServerConfig.memory_budget`)."""
    var moved: Int
    """Connections a busy worker handed to one with time for them (`ServerConfig.balance_workers`)."""

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "connections=", self.connections, " accepted=", self.accepted, " requests=", self.requests,
            " 2xx=", self.s2xx, " 3xx=", self.s3xx, " 4xx=", self.s4xx, " 5xx=", self.s5xx,
            " aborted=", self.aborted, " body_bytes=", self.body_bytes, " shed=", self.shed,
            " moved=", self.moved,
        )


comptime FIELD_SLOTS = 4
"""Literal response fields a worker remembers having checked (`ServerCtx.fields_checked`)."""


struct ServerCtx(Movable):
    var app: Int
    """The application (shared by every worker; see `app.mojo`)."""
    var resolve: Resolver
    var config: ServerConfig
    var idle_ns: Int
    var request_ns: Int
    var write_ns: Int
    var body_idle_ns: Int
    var body_deadline_ns: Int
    var ws_message_ns: Int
    """`config`'s timeouts in nanoseconds (`ms_to_ns`: one too long for the
    clock is `NEVER_NS`), worked out here once: a request's deadlines are each
    the worker's clock and one of these (`deadline_after`)."""
    var date: DateCache
    var body_hint: Int
    """The size of the last buffered body a handler wrote on this worker: the next
    response's buffer starts with room for one like it (`conn_borrow_response`),
    where starting small had it doubled and copied up to that size every time."""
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
    var head_hook: HeadHook
    var delay_ack: Bool
    """On Linux, start plain TCP in request/reply mode (MOJO_HTTP_DELAY_ACK)."""
    var head_hooks: Bool
    """The application's `on_head`, and whether this worker's instance asked
    for it (`App.head_hook`): then every request it is asked about has
    `Conn.head_hook` set."""
    var stats: Int
    """This worker's `_Stats` (owned by `_ServeArgs`)."""
    var conn_cap: Int
    """This worker's share of max_connections, while `capped`. A connection handed to
    another worker takes its place with it, and when it closes the place goes back to
    the worker that accepted it (`Conn.home`): the shares add up to the limit always,
    and are what they were once the connections that moved are gone."""
    var capped: Bool
    """`max_connections` is set."""
    var balance: Int
    """The server's `Balance` (`balance.mojo`) while this worker hands connections on
    and takes them, else 0: one worker, TLS, or `balance_workers` off."""
    var worker: Int
    var shedding: Bool
    """The last window found this worker busy and others not (`balance_look`):
    connections that begin a request are counted, and handed on while `shed_left`."""
    var shed_left: Int
    """How many more to hand on before the next look."""
    var counted: Bool
    """The window in progress is one of counting only: the look that ends it works
    out how many go during the next (`balance_look`)."""
    var shed_to: List[Int]
    """To which workers, in turn (`shed_next`)."""
    var shed_next: Int
    var active: Int
    """Connections that began a request since the last look (`Conn.window`)."""
    var window: Int
    var adopt_task: RawTask
    """The task that takes connections other workers hand this one (rec 0 if none)."""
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
    var fields_checked: Array[Int, 3 * FIELD_SLOTS]
    """Response fields written out in the program that this worker has checked
    and may send (`Response.header`): where each one's name is, where its value
    is, and their lengths."""
    var budget: Int
    """This worker's hold on the memory budget (`_Budget` in lifecycle.mojo), or 0."""
    var h3_shed: def(Int, Int, Int) thin -> Int
    """The memory budget's shed among this worker's HTTP/3 connections (the endpoint,
    what is asked, and where two Ints are kept: how many were found at the floor and
    what those not closed hold). Set when the endpoint starts, which only `start_tls`
    does: a plain server links none of QUIC, nor of the TLS under it."""
    var tls_held: def(Int) thin -> Int
    """What a connection's TLS session holds in its buffers, for the same budget.
    `start_tls` sets a real one; a plain server's connections have no session."""

    def __init__(
        out self, app: Int, resolve: Resolver, config: ServerConfig, executor: Int, tx: TransportOps, tx_config: Int, args: Int
    ):
        self.app = app
        self.resolve = resolve
        self.config = config
        self.idle_ns = ms_to_ns(config.idle_timeout_ms)
        self.request_ns = ms_to_ns(config.request_timeout_ms)
        self.write_ns = ms_to_ns(config.write_timeout_ms)
        self.body_idle_ns = ms_to_ns(config.body_idle_timeout_ms)
        self.body_deadline_ns = ms_to_ns(config.body_deadline_ms)
        self.ws_message_ns = ms_to_ns(config.ws_message_timeout_ms)
        self.date = DateCache(config.date_header)
        self.body_hint = 256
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
        self.head_hook = _no_head_hook
        self.delay_ack = False
        self.head_hooks = False
        self.client_cert = no_client_certificate
        self.stats = 0
        self.conn_cap = 0
        self.capped = False
        self.balance = 0
        self.worker = 0
        self.shedding = False
        self.shed_left = 0
        self.counted = False
        self.shed_to = List[Int]()
        self.shed_next = 0
        self.active = 0
        self.window = 1
        self.adopt_task = RawTask(0, 0)
        self.slot_wait = WaitToken(0, 0, 0)
        self.pending = 0
        self.background = List[RawTask]()
        self.background_cancelled = False
        self.fields_checked = Array[Int, 3 * FIELD_SLOTS](fill=0)
        self.budget = 0
        self.h3_shed = no_h3_shed
        self.tls_held = no_tls_held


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
comptime S_HANDLER = 14
"""An async handler runs in the connection's own task: `_serve_conn`
awaits it."""
comptime S_LEAVE = 15
"""The connection is being handed to another worker (`_shed_step`): its receive in
flight has been cancelled, and it waits here for that to end (`_in_leave`)."""
comptime S_MOVED = 16
"""It has gone (`Conn.moved`): this task has only to finish."""

comptime EXT_WEBSOCKET = 1
"""`Conn.ext_connect`: an extended CONNECT with `:protocol websocket`."""
comptime EXT_OTHER = 2
"""`Conn.ext_connect`: an extended CONNECT for another protocol."""

comptime UPGRADE_READ = 4096
"""Room to reserve for frames behind the handshake. Reads stay in this
buffer so the handler can keep its views of the request head."""
comptime _NEED_FLUSH = -(1 << 59)
"""`_recv` result: it would wait for input while responses are pending."""
comptime _COALESCE_MAX = 64 * 1024
"""Pending pipelined responses are sent once they reach this many bytes."""


struct Conn(Movable):
    # Laid out by use, not by subject: what every request touches comes first and
    # together, since a connection that has been waiting is cold when its turn comes
    # and each cache line of this costs a miss (bench/README.md, "The connection's
    # record"). First, the connection and its socket.
    var state: Int
    var src: Int
    var gen: Int
    var ctx: Int
    var tx_state: Int
    var deadline: Int
    var requests: Int
    var tls: Int
    """The TLS session the request came over (its address: the
    connection's `tx_state` over TCP, the QUIC connection's over HTTP/3),
    or 0 without TLS."""
    var reg: Int
    """Index in its context's `conns`, or -1 (HTTP/2 stream contexts)."""
    var task: RawTask
    """This connection's own task (cancelled to close it while draining)."""

    # Its input and output, and the request being read.
    var inbuf: ByteBuf
    var out: ByteBuf
    var scan: Int
    """find_head_end resume position (bytes are scanned once)."""
    var req_end: Int
    """Bytes of the current request (head + encoded body) at the buffer start."""
    var body_len: Int
    var body_pos: Int
    """Chunked: next undecoded byte (offset from the buffer start)."""
    var head_since: Int
    """When the current head's first byte was seen: `ResponseInfo.duration_ns`
    starts there for a head the core rejects (400, 408, 431)."""
    var head: RequestHead

    # The request's handler, and what it reads.
    var endpoint: Endpoint
    """What runs the current request (resolved once its head is here)."""
    var params: List[Int]
    """Path parameters (`Request.add_param`): name address, name length,
    value address, value length; a value inside the input buffer is kept
    as an offset (flagged by a negative length) as the buffer can move."""
    var ctl: Int
    """The current request's control record (see "Request / Response
    handles"), or 0 between requests."""
    var ctl_gen: Int
    var req_start: Int
    """When the request's head was parsed (`ResponseInfo.duration_ns`)."""
    var stream_task: RawTask
    var streamer: Streamer
    var wait_since: Int
    """When the current body read started waiting for bytes (-1: not
    waiting)."""
    var cl_left: Int
    """Streamed Content-Length body: bytes not yet received."""
    var chunk_len: Int
    """The last `Request.read` chunk: bytes at the end of the head."""
    var body_buf: Int
    """A heap ByteBuf for `read_body` (0 until first needed), so collecting
    a body never moves the head that views point into."""
    var raw_pos: Int
    """Streamed body: offset of the first byte not yet decoded."""
    var body_start: Int
    """When an async handler's request head arrived (for body_deadline_ms)."""
    var ext_connect: Int
    """An HTTP/2 or HTTP/3 request's extended CONNECT (RFC 8441, RFC 9220):
    EXT_WEBSOCKET for `:protocol websocket` (presented as the GET it stands
    for), EXT_OTHER for another protocol (answered 501), else 0."""
    var h2_slot: Int
    """For an HTTP/2 stream's context, its slot; -1 otherwise."""
    var h3: Int
    """For an HTTP/3 request's context, its stream's state (mojo_http/h3);
    0 otherwise."""
    var ws: Int
    """The request's WebSocket state once its handler accepted one, else 0
    (`websocket.mojo`)."""
    var h2: Int
    """The HTTP/2 connection state; for a stream's context, its
    connection's."""

    # The response.
    var status: Int
    var declared_len: Int
    """`Response.content_length` (-1: not declared)."""
    var resp_bytes: Int
    """Response body bytes handed to the connection so far."""
    var compress_level: Int
    """`Request.compress_response`'s level for this response (0: none)."""
    var compress_min: Int
    var resp_headers: ByteBuf
    var resp_body: ByteBuf
    var resp_trailers: ByteBuf
    """Fields to send after the body (`Response.trailer`), as "name: value\r\n"."""

    # Flags, in one place (a Bool between two Ints takes eight bytes).
    var keep_alive: Bool
    var is_head: Bool
    var request_started: Bool
    var alt_svc_sent: Bool
    """This connection's first response went out (with Alt-Svc, if any)."""
    var h2_probe: Bool
    """Still deciding whether the connection is HTTP/2 (before its first
    request)."""
    var peer_eof: Bool
    """The peer ended its sending side."""
    var body_streamed: Bool
    """The body is read by the handler (`Request.read`), not buffered
    before it runs."""
    var body_done: Bool
    """Every body byte was received (streamed) or handed out (buffered)."""
    var continue_due: Bool
    """`Expect: 100-continue` to answer when the handler first reads."""
    var body_collected: Bool
    """`body_bytes()` is in `body_buf`."""
    var watch_off: Bool
    """Don't watch the socket for the client leaving while this request's
    async handler runs: an upgrade (the handler reads the socket), or a
    further request was already sent (it's answered in turn)."""
    var read_busy: Bool
    var send_busy: Bool
    """A task is waiting in a read (send) on this request."""
    var resp_overflow: Bool
    """The buffered response outgrew its bounds: it becomes a 500."""
    var resp_done: Bool
    """The response was produced completely (`ResponseInfo.complete`)."""
    var head_made: Bool
    """A response head was produced (else `ResponseInfo.status` is 0)."""
    var streaming: Bool
    var head_out: Bool
    """The response head was sent by a `send` (streaming)."""
    var zstream: Bool
    """This streamed response is gzip-coded as it goes (`compress.mojo`)."""
    var stream_quiet: Bool
    """A streamed response that may not have a body (HEAD, 204, 304):
    `send` sends the head and drops the rest."""
    var stream_chunked: Bool
    var aborted: Bool
    """The response is abandoned (`Response.abort`): when the handler
    returns, nothing is sent and the connection (an HTTP/2 stream) is
    reset."""
    var after_write: Bool
    """The request ends only once its response is written
    (`request_ends_after_write`): it isn't coalesced with a pipelined
    successor's, whose request would end it first."""
    var unread: Bool
    """An error was answered before the request was read completely."""
    var shut: Bool
    """Our sending side is ended (lingering close)."""

    # A chunked body's decoder: reset for every request, read by few.
    var dec: ChunkedDecoder

    # What few requests use: the peer's address, a lingering close, a streamed or
    # file-backed response's progress, a compressed stream's state.
    var peer: Int
    """The peer's IPv4 address << 16 | port, from accept (0: unknown); kept
    here because the socket's record is recycled when it closes, which can
    be before the request is over (`App.on_response`). An IPv6 peer: its
    port, and its address in `peer6`."""
    var peer6: Ipv6
    var flush_return: Int
    """State to resume after S_FLUSH."""
    var linger_left: Int
    var dec_base: Int
    """`Request.read_body` of a chunked body: the decoder's output base."""
    var stream_out: ByteBuf
    var file_got: Int
    """The bytes `Response.send_file` read for the write in progress."""
    var ext_data: Int
    var ext_left: Int
    """A send's bytes still to go straight from the caller's memory, after
    `stream_out` (`_h1_send_step`): a large piece isn't copied there."""
    var zlevel: Int
    var zcrc: UInt32
    var zsize: Int
    var settled: Bool
    """The response stands as it is (`Response.settle`), whatever its
    async handler returns. (Last on purpose: among the flags above,
    baseline-h2c at 4,096 connections ran 3% lower: bench/README.md,
    2026-11-19. New fields go here, at the end; a test holds the offsets
    of the parts before: tests/http/test_server.mojo.)"""
    var head_hook: Bool
    """The application's `on_head` is still to be called for this request's
    response (`app_head`). (At the record's end: its layout is measured,
    tests/http/test_server.mojo.)"""
    var produce: Bool
    """A synchronous handler called from one that runs as a task (a
    middleware that waits, around it) registered a producer
    (`Response.stream`): that task is to await it (`produce_registered`)."""
    var window: Int
    """The worker's `window` when this connection was last counted as active."""
    var moved: Int
    """The connection's `Moved` record once it has left for another worker (S_MOVED),
    which its task hands on as it ends (`_conn_free`); else 0."""
    var home: Int
    """The worker that accepted it, whose place under `max_connections` it holds."""

    def __init__(out self, src: Int, gen: Int, ctx: Int, tx_state: Int):
        self.src = src
        self.gen = gen
        self.ctx = ctx
        self.tx_state = tx_state
        self.task = RawTask(0, 0)
        self.reg = -1
        self.peer = src_at(src)[].peer if src != 0 else 0
        self.peer6 = src_at(src)[].peer6 if src != 0 else Ipv6(0, 0)
        self.tls = tx_state
        self.requests = 0
        self.alt_svc_sent = False
        self.h2_probe = False
        self.h2 = 0
        self.h2_slot = -1
        self.h3 = 0
        self.state = S_HEAD
        self.flush_return = S_HEAD
        self.deadline = -1
        self.peer_eof = False
        self.shut = False
        self.linger_left = 0
        self.inbuf = ByteBuf(0)
        self.out = ByteBuf(0)
        self.scan = 0
        self.head = RequestHead()
        self.dec = ChunkedDecoder()
        self.body_len = 0
        self.body_pos = 0
        self.req_end = 0
        self.keep_alive = True
        self.is_head = False
        self.request_started = False
        self.head_since = 0
        self.endpoint = Endpoint.call(_no_handler)
        self.params = List[Int]()
        self.ext_connect = 0
        self.unread = False
        self.ctl = 0
        self.ctl_gen = 0
        self.req_start = 0
        self.body_streamed = False
        self.body_done = False
        self.cl_left = 0
        self.raw_pos = 0
        self.chunk_len = 0
        self.dec_base = 0
        self.continue_due = False
        self.body_buf = 0
        self.body_collected = False
        self.watch_off = False
        self.read_busy = False
        self.send_busy = False
        self.wait_since = -1
        self.body_start = 0
        self.status = 200
        self.resp_headers = ByteBuf(0)
        self.resp_trailers = ByteBuf(0)
        self.resp_body = ByteBuf(0)
        self.resp_overflow = False
        self.resp_bytes = 0
        self.resp_done = False
        self.aborted = False
        self.settled = False
        self.after_write = False
        self.declared_len = -1
        self.head_made = False
        self.head_hook = False
        self.produce = False
        self.compress_level = 0
        self.compress_min = 0
        self.streaming = False
        self.streamer = _no_stream
        self.stream_chunked = True
        self.stream_task = RawTask(0, 0)
        self.stream_out = ByteBuf(0)
        self.head_out = False
        self.stream_quiet = False
        self.file_got = 0
        self.ext_data = 0
        self.ext_left = 0
        self.zstream = False
        self.zlevel = 0
        self.zcrc = 0
        self.zsize = 0
        self.ws = 0
        self.window = 0
        self.moved = 0
        self.home = 0

    def __deinit__(deinit self):
        if self.body_buf != 0:
            var b = _buf(self.body_buf)
            b.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=b).unsafe_with_layout(Layout[ByteBuf].single()))


comptime ConnPtr = Pointer[Conn, MutUntrackedOrigin]


@always_inline
def _conn(addr: Int) -> ConnPtr:
    return ConnPtr(unsafe_from_address=addr)


def reset_request(c: ConnPtr):
    """Forget the last request and how its response went: for the next on this
    connection, or a stream context from the pool."""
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


def stream_context_ready(c: ConnPtr):
    """A stream context, new or from the pool, ready for its request."""
    c[].inbuf.clear()
    reset_request(c)
    fresh_response(c)
    c[].keep_alive = True
    c[].params.clear()


@always_inline
def fresh_response(c: ConnPtr):
    """A response not begun: a 200 with nothing in it."""
    c[].status = 200
    c[].resp_headers.clear()
    c[].resp_trailers.clear()
    c[].resp_body.clear()


@always_inline
def _ctx(addr: Int) -> CtxPtr:
    return CtxPtr(unsafe_from_address=addr)


@always_inline
def conn_tx(c: ConnPtr) -> Pointer[TransportOps, MutUntrackedOrigin]:
    """The connection's transport, which is its context's: a listener has one, so
    a connection's record needn't carry the ten functions of it."""
    return Pointer(to=_ctx(c[].ctx)[].tx).unsafe_origin_cast[MutUntrackedOrigin]()


comptime _MIN_INPUT = 512
"""The smallest input buffer `_recv` borrows: a request's head with a few fields fits."""


def conn_borrow_input(c: ConnPtr, n: Int):
    """Make room for incoming bytes. When a head is followed by a
    larger body, the pool lends a larger buffer and gets the first one
    back for the next head. Response buffers come when needed."""
    exec_at(_ctx(c[].ctx)[].executor)[].io.bufs.reserve(c[].inbuf, n)


def conn_borrow_response(c: ConnPtr):
    """A handler has started on its response: its buffers, as the set a connection
    gone quiet left (`conn_idle_buffers`) if there is one."""
    var cx = _ctx(c[].ctx)
    ref pool = exec_at(cx[].executor)[].io.bufs
    if c[].resp_headers.cap == 0 and c[].resp_body.cap == 0 and c[].out.cap == 0:
        if pool.take_set(c[].resp_headers, c[].resp_body, c[].out):
            return
    pool.take(c[].resp_headers, 256)
    pool.take(c[].resp_body, cx[].body_hint)


def stream_borrow_buffers(c: ConnPtr):
    """A stream context's (HTTP/2, HTTP/3): its connection has the output."""
    ref pool = exec_at(_ctx(c[].ctx)[].executor)[].io.bufs
    pool.take(c[].inbuf, 4096)
    pool.take(c[].resp_headers, 256)
    pool.take(c[].resp_body, 256)


def conn_idle_buffers(c: ConnPtr):
    """The connection waits for its next request, with nothing to hold: its
    buffers go back to the worker's pool, so thousands of waiting connections
    hold none between them. The three its response used go as a set
    (`BufPool.give_set`), which the next response, this connection's or
    another's, takes whole (`conn_borrow_response`). The input goes singly: a
    request waiting in its handler holds that and nothing else. The list of
    the last head's fields goes too, for the next head parsed (`_head_arrived`)."""
    ref pool = exec_at(_ctx(c[].ctx)[].executor)[].io.bufs
    pool.give_fields(c[].head.headers)
    if c[].resp_trailers.cap == 0 and c[].stream_out.cap == 0 and c[].body_buf == 0:
        if pool.give_set(c[].resp_headers, c[].resp_body, c[].out):
            pool.give(c[].inbuf)
            return
    conn_return_buffers(c)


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
    if c[].body_buf != 0:
        pool.give(_buf(c[].body_buf)[])


def _ack_partial(c: ConnPtr):
    """A peer using Nagle may hold back the tail until we ACK the prefix.
    Ask Linux to send that ACK now if there is one pending."""
    comptime if CompilationTarget.is_linux():
        if _ctx(c[].ctx)[].delay_ack:
            _ = sys_setsockopt_int(Int32(src_at(c[].src)[].fd), IPPROTO_TCP, TCP_QUICKACK, 1)


def _recv(c: ConnPtr, want: Int) -> Int:
    """Read into the input buffer: bytes read, 0 at EOF, IO_PENDING, or an
    error code. Waits (with the connection's deadline) when the transport
    needs the socket ready, except that it returns _NEED_FLUSH instead of
    waiting for input while responses to pipelined requests are still
    pending: those go out before any read wait."""
    var room = want
    if c[].inbuf.readable() == 0:
        # With nothing unread, the room asked for is what the transport has in hand, when
        # it can say (io_uring): a request held in its handler keeps a buffer its size, and
        # the read that finds the next request not there yet grows nothing.
        var queued = conn_tx(c)[].queued(c[].src, c[].gen, c[].tx_state)
        if queued >= 0:
            room = min(want, max(queued, _MIN_INPUT))  # never 0: a read of 0 is the end
    if c[].inbuf.writable() < room:
        conn_borrow_input(c, room)
    var n = conn_tx(c)[].recv(c[].src, c[].gen, c[].tx_state, c[].inbuf.write_ptr(), c[].inbuf.writable())
    if n > 0:
        c[].inbuf.commit(n)
        return n
    if n == WANT_READ:
        # A WebSocket keeps the head even between messages. Its decoder
        # decides when a frame is incomplete.
        if c[].ws == 0 and c[].inbuf.readable() > 0:
            _ack_partial(c)
        if c[].out.readable() > 0:
            return _NEED_FLUSH
        return io_begin_wait[False](c[].src, c[].deadline)
    if n == WANT_WRITE:
        # A record to write before it reads (TLS): room, but not in the
        # sender's place: another task may be sending on this connection.
        return io_begin_wait_room(c[].src, c[].deadline)
    return n  # 0 (end of input) or an error code


comptime _ONE_RECORD = 16384
"""More than this over TLS goes as several records: the transport is told how
much is coming (`Transport.expect`)."""


@always_inline
def conn_send(c: ConnPtr, mut b: ByteBuf) -> Int:
    """Send what `b` holds, taking out what went: how many bytes,
    WANT_READ/WANT_WRITE, or an error code. On io_uring over plain TCP, `b`
    itself becomes the send queue when that's empty (no copy), and gets the
    queue's old storage."""
    if c[].tls == 0:
        return TcpTransport.send_buf(c[].src, c[].gen, b)
    var n = conn_tx(c)[].send(c[].src, c[].gen, c[].tx_state, b.read_ptr(), b.readable())
    if n > 0:
        b.consume(n)
    return n


def _send_buf(c: ConnPtr, b: Pointer[ByteBuf, MutUntrackedOrigin]) -> Int:
    """Send a buffer's pending bytes: 1 when everything is sent, IO_PENDING,
    or an error code."""
    if c[].tls != 0 and b[].readable() > _ONE_RECORD:
        conn_tx(c)[].expect(c[].src, c[].gen, c[].tx_state, b[].readable())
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
def _h1_send_step(ca: Int, data: Int, n: Int, fd: Int, offset: Int, resumed: Bool, stable: Bool = False) -> Int:
    """HTTP/1.1's send step: the `n` bytes at `data`, or with `fd` >= 0 up to
    `n` (at most _FILE_STEP) read from the file at `offset` into the
    output; 0 (a file: the count, kept in `file_got` while the write
    waits) when written, IO_PENDING, or an error. `stable`: the bytes at
    `data` stay where they are until the send is over (a shared block the
    request holds), so a send that has to wait may go on from them."""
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
                # Sent from where it is, after what's in stream_out, so a
                # large piece isn't copied first (over TLS and io_uring its
                # records are sealed straight from it). Within this call
                # only: the caller's bytes may be a temporary, gone by the
                # time a send that has to wait goes on (`StreamSend`), so
                # what such a send has left is copied now, as `send` says.
                c[].ext_data = data
                c[].ext_left = m
                c[].resp_bytes += m
                c[].deadline = deadline_after(_now_ns(c), _ctx(c[].ctx)[].write_ns)
                var direct = _send_ext(c)
                if direct == IO_PENDING and c[].ext_left > 0 and not stable:
                    c[].stream_out.append(c[].ext_data, c[].ext_left)
                    c[].ext_left = 0
                return direct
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
        c[].deadline = deadline_after(_now_ns(c), _ctx(c[].ctx)[].write_ns)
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
        conn_tx(c)[].expect(c[].src, c[].gen, c[].tx_state, c[].stream_out.readable() + c[].ext_left)
        while c[].stream_out.readable() > 0 or c[].ext_left > 0:
            var room = conn_tx(c)[].record_room(c[].tx_state)
            var a = min(c[].stream_out.readable(), room)
            var b = min(c[].ext_left, room - a)
            var pieces = Array[Int, 4](fill=0)  # (address, length) of each
            pieces[0] = c[].stream_out.read_ptr()
            pieces[1] = a
            pieces[2] = c[].ext_data
            pieces[3] = b
            var n = conn_tx(c)[].send_pieces(c[].src, c[].gen, c[].tx_state, Int(pieces.unsafe_ptr()), 2, a + b)
            _ = pieces^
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
        var n = conn_tx(c)[].send(c[].src, c[].gen, c[].tx_state, c[].ext_data, c[].ext_left)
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
        r = _h1_send_step(ca, shared_bytes(block) + offset, m, -1, 0, False, stable=True)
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
            _nudge_joiner(ca)
    c[].read_busy = r == IO_PENDING
    return r


def _nudge_joiner(ca: Int):
    """The request's body is all read: wake its connection, which waits
    for the async handler to return, so that it starts watching for the
    client leaving (S_TASK_WAIT). The handler's task is usually the one
    that read it (the running task), but another task may read a request's
    body for it (the reverse proxy's, relay_h2.mojo). A handler running in
    the connection's own task (S_HANDLER) has the socket's guard set now
    instead."""
    var c = _conn(ca)
    if c[].state == S_HANDLER:
        _guard_arm(ca)
        return
    var ex = exec_at(_ctx(c[].ctx)[].executor)
    var rec = ex[].current
    if c[].stream_task.rec != 0 and rec_at(c[].stream_task.rec)[].gen == c[].stream_task.gen:
        rec = c[].stream_task.rec
    var r = rec_at(rec)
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
        var n = conn_tx(c)[].recv(c[].src, c[].gen, c[].tx_state, c[].inbuf.write_ptr(), room)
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


def conn_buffers(c: ConnPtr) -> Int:
    """The bytes a connection (or an HTTP/2 stream's context) holds in its own buffers:
    what is in them, not their capacity. A buffer from the worker's pool can be several
    sizes larger than what was asked for, and a small request that drew a large one is
    no heavier for it: the buffer goes back to the pool when the request is done."""
    var n = (
        c[].inbuf.readable() + c[].out.readable() + c[].resp_headers.readable() + c[].resp_body.readable()
        + c[].resp_trailers.readable() + c[].stream_out.readable()
    )
    if c[].body_buf != 0:
        n += _buf(c[].body_buf)[].readable()
    # A WebSocket's message, on whichever context the WebSocket is: the connection's
    # own over HTTP/1.1, a stream's over HTTP/2 and HTTP/3 (extended CONNECT).
    return n + ws_held(c)


def _collect_begin(c: ConnPtr):
    """`read_body` starts: the rest of the body goes into `body_buf`."""
    if c[].body_buf == 0:
        var mem = alloc(Layout[ByteBuf].single())
        mem.unsafe_ptr().unsafe_write(ByteBuf(0))
        c[].body_buf = Int(mem^.unsafe_leak())
    exec_at(_ctx(c[].ctx)[].executor)[].io.bufs.take(_buf(c[].body_buf)[], 4096)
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
        # Nothing was decoded, so what was read was framing (chunk sizes and
        # extensions, trailers). It goes now, not at the handler's next read:
        # left where it was it would fill the room `_begin_task` kept behind
        # the head, and the read below would then grow the buffer, which
        # moves the head from under the handler's views of it.
        _drop_chunk(c)
        # Wait for body bytes: the idle limit runs from when this wait began
        # (framing alone doesn't renew it), within the optional deadline.
        var now = _now_ns(c)
        if c[].wait_since < 0:
            c[].wait_since = now
        var deadline = deadline_after(c[].wait_since, _ctx(c[].ctx)[].body_idle_ns)
        if cfg.body_deadline_ms > 0:
            deadline = min(deadline, deadline_after(c[].body_start, _ctx(c[].ctx)[].body_deadline_ns))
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


def _begin_response(c: ConnPtr, code: Int, room: Int = 4096):
    """Start a response in `out`, after any pipelined responses still
    pending there; `room` is what the response will take, when that's known."""
    c[].head_made = True
    var ctx = _ctx(c[].ctx)
    if c[].out.cap == 0:
        exec_at(ctx[].executor)[].io.bufs.take(c[].out, max(room, 4096))
    ctx[].date.update(exec_at(ctx[].executor)[].now())
    if code == 200:
        c[].out.append(ctx[].date.ok_head.read_ptr(), ctx[].date.ok_head.readable())
    else:
        c[].out.append_str("HTTP/1.1 ")
        c[].out.append_int(code)
        c[].out.append_byte(UInt8(ord(" ")))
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


comptime _BODY_HINT_MAX = 64 * 1024
comptime _HEAD_ROOM = 256
"""More than a response's status line, Date and Content-Length take."""


def _assemble(c: ConnPtr):
    if c[].head_hook:
        app_head(c)
    _ctx(c[].ctx)[].body_hint = max(256, min(c[].resp_body.readable(), _BODY_HINT_MAX))
    compress_buffered(c)
    var code = c[].status
    _begin_response(c, code, _HEAD_ROOM + c[].resp_headers.readable() + c[].resp_body.readable())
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
    if c[].head_hook:
        app_head(c)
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
    if c[].head_hook:
        app_head(c)  # (while the fields can still change)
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
    c[].resp_body.append_byte(UInt8(ord(" ")))
    c[].resp_body.append_str(reason_phrase(code))
    c[].resp_body.append_str("\n")
    _assemble(c)
    c[].deadline = deadline_after(_now_ns(c), _ctx(c[].ctx)[].write_ns)
    c[].state = S_WRITE


def _dispatch(ca: Int):
    var c = _conn(ca)
    var ctx = _ctx(c[].ctx)
    fresh_response(c)
    c[].endpoint._call(_req(ca), _res(ca))
    _count_request(c)
    if c[].resp_overflow or (not c[].streaming and _declared_mismatch(c)):
        _error_response(c, 500)
        return
    c[].deadline = deadline_after(_now_ns(c), ctx[].write_ns)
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


def _declared_mismatch(c: ConnPtr, shared: Int = 0) -> Bool:
    """A buffered response whose body contradicts `content_length` (HEAD,
    204 and 304 carry no body, so they can't)."""
    var code = c[].status
    if c[].declared_len < 0 or c[].is_head or code == 204 or code == 304 or code < 200:
        return False
    return c[].resp_body.readable() + shared != c[].declared_len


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
    c[].head_hook = ctx[].head_hooks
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
    if not c[].body_done:
        # Room for body reads, so they never move the head views point
        # into. Not for a request that reads nothing more: an idle
        # connection's buffer stays small, which matters at tens of
        # thousands held.
        conn_borrow_input(c, 32 * 1024)
    elif c[].watch_off:
        # A WebSocket's handshake (`_head_arrived`): the same, for its frames.
        # _take consumes the payload as it arrives, keeping at most a
        # partial frame header behind the request before the next read.
        # Match the size we give back at close. Growing a small head in
        # place left a full pool of frame buffers that no upgrade took.
        if c[].inbuf.writable() < UPGRADE_READ + 64:
            ref pool = exec_at(_ctx(c[].ctx)[].executor)[].io.bufs
            var frames = ByteBuf(0)
            pool.take(frames, c[].inbuf.readable() + UPGRADE_READ + 64, reach=0)
            frames.append(c[].inbuf.read_ptr(), c[].inbuf.readable())
            swap(c[].inbuf, frames)
            pool.give(frames)
    if c[].body_done:
        c[].req_end = end
    else:
        if not h[].chunked:
            c[].cl_left = h[].content_length
        c[].continue_due = h[].expect_continue and avail <= end
    fresh_response(c)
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
    c[].deadline = deadline_after(_now_ns(c), _ctx(c[].ctx)[].write_ns)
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
    reset_request(c)
    # (An empty line a client sent after its body is not the next request's
    # start: on its own it waits out the idle timeout as an empty buffer
    # does, and the connection then closes without a 408 for the client to
    # take as its next request's answer. `_in_head` skips it.)
    var left = c[].inbuf.readable()
    if left == 2:
        var first = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=c[].inbuf.read_ptr())
        if first[] == UInt8(13) and first[unsafe_offset=1] == UInt8(10):
            left = 0
    c[].request_started = left > 0
    c[].head_since = _now_ns(c)
    _set_read_deadline(c)
    c[].state = S_HEAD


def _set_read_deadline(c: ConnPtr):
    """Request timeout once the next request's first byte is here, idle
    timeout before that."""
    var cx = _ctx(c[].ctx)
    var now = _now_ns(c)
    if c[].request_started:
        c[].deadline = deadline_after(now, cx[].request_ns)
    else:
        c[].deadline = deadline_after(now, cx[].idle_ns)


def _begin_flush(c: ConnPtr):
    """Send the pending responses (write timeout), then resume reading."""
    c[].flush_return = c[].state
    c[].deadline = deadline_after(_now_ns(c), _ctx(c[].ctx)[].write_ns)
    c[].state = S_FLUSH


def _on_eof(c: ConnPtr):
    """The peer finished sending: answer what it already sent, then close."""
    c[].peer_eof = True
    if c[].out.readable() > 0:
        c[].keep_alive = False
        c[].deadline = deadline_after(_now_ns(c), _ctx(c[].ctx)[].write_ns)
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
    var proto = conn_tx(c)[].protocol(c[].tx_state)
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
    _linger(c)


def _linger(c: ConnPtr):
    """S_LINGER from here: our side ends, and input is dropped until the
    peer closes, a second passes or a megabyte has come."""
    _req_end(Int(c))  # its views are in the buffer the lingering reuses
    c[].inbuf.clear()
    c[].linger_left = LINGER_BYTES
    c[].deadline = _now_ns(c) + LINGER_NS
    c[].state = S_LINGER


# --------------------------------------------------------------------------
# Handing a connection to another worker (`balance.mojo`)
# --------------------------------------------------------------------------


def balance_look(ctx: Int, busy: Int):
    """The executor's hook at the end of each of its windows (`measure_load`), `busy`
    the parts in a thousand of the window this worker was at work for. Busy for
    nearly all of it, with other workers well below: the connections that begin a
    request during the next window are counted, and during the one after that as
    many of them as put this worker above the mean of all are handed on, as their
    next requests begin. Then a window of counting again, and so on by turns, for as
    long as a look finds it so. Whenever one finds it otherwise, nothing more goes."""
    var cx = _ctx(ctx)
    if busy >= BALANCE_HIGH and not cx[].draining:
        # A worker is sent connections only if that leaves both the better for it: it
        # must be below this one by twice what one connection here accounts for.
        var gap = BALANCE_GAP
        if cx[].counted and cx[].active > 0:
            gap = max(gap, 2 * busy // cx[].active)
        var mean = balance_survey(
            cx[].balance, cx[].worker, busy, gap, exec_at(cx[].executor)[].now(), cx[].shed_to
        )
        if len(cx[].shed_to) > 0 and busy - mean >= BALANCE_ABOVE:
            if cx[].counted:
                # (To the nearest, and one at least: a worker with a few connections,
                # each of them much work, hands one on.)
                cx[].shed_left = max((cx[].active * (busy - mean) + busy // 2) // busy, 1)
            else:
                cx[].shed_left = 0
            cx[].counted = not cx[].counted
            cx[].shedding = True
            cx[].active = 0
            cx[].window += 1
            return
    cx[].shedding = False
    cx[].counted = False
    cx[].shed_left = 0
    cx[].shed_to.clear()


@no_inline
def _shed_step(c: ConnPtr):
    """S_HEAD, the first bytes of a request just read, on a worker that is handing
    connections on (`ServerCtx.shedding`): the connection is counted, and if some are
    still to go and this one can, it starts to.

    One can when its socket is all there is to it: plain HTTP/1.1 (no TLS session,
    no HTTP/2 preface still possible, no WebSocket), nothing of an earlier response
    unsent here or in the worker's ring, its input not ended. Then the descriptor,
    the bytes received and not yet parsed, and a few facts about the connection
    (`Moved`) are everything its next worker needs; this worker frees the rest."""
    var cx = _ctx(c[].ctx)
    if c[].window != cx[].window:
        c[].window = cx[].window
        cx[].active += 1
    if cx[].shed_left <= 0:
        return
    if (
        c[].tx_state != 0 or c[].tls != 0 or cx[].tx_config != 0 or c[].h2_probe or c[].ws != 0 or c[].h2 != 0
        or c[].out.readable() > 0 or c[].peer_eof or c[].shut
    ):
        return
    var ex = exec_at(cx[].executor)
    if not ex[].io.can_release(c[].src) or not ex[].io.release_begin(c[].src):
        return
    cx[].shed_left -= 1
    c[].state = S_LEAVE


def _stay(c: ConnPtr):
    """S_LEAVE, and the connection is not to go after all: it waits for the rest of
    its request's head here, as it did."""
    exec_at(_ctx(c[].ctx)[].executor)[].io.release_cancel(c[].src)
    c[].state = S_HEAD


@no_inline
def _in_leave(c: ConnPtr) -> Int:
    """S_LEAVE: wait until the kernel delivers nothing more of this connection to this
    worker (its receive in the ring has ended; an epoll source has none), then take
    its descriptor out and make its record. It stays instead if the worker is
    shutting down or has no one left to send it to, or if its input ended while it
    waited: what is left of it is then this worker's to answer and close."""
    var cx = _ctx(c[].ctx)
    var ex = exec_at(cx[].executor)
    var s = src_at(c[].src)
    if cx[].draining or len(cx[].shed_to) == 0 or s[].rx_end != 1 or s[].hup or s[].err:
        _stay(c)
        return _RUN_ON
    if not ex[].io.released(c[].src):
        var r = io_begin_wait[False](c[].src, c[].deadline)
        if r != IO_PENDING:
            _on_wait_failure(c, r)
            return _RUN_ON
        return IO_PENDING
    var left = c[].inbuf.readable()
    var queued = ex[].io.uring_queued(c[].src) if s[].uring else 0
    var m = moved_new(-1, s[].peer, s[].peer6, left + queued)
    var mv = moved_at(m)
    if left > 0:
        mv[].input.append(c[].inbuf.read_ptr(), left)
        c[].inbuf.consume(left)
    mv[].fd = ex[].io.release(c[].src, mv[].input)
    mv[].requests = c[].requests
    mv[].waited = max(_now_ns(c) - c[].head_since, 0)
    mv[].alt_svc_sent = c[].alt_svc_sent
    c[].moved = m
    c[].state = S_MOVED
    return _RUN_ON


def _send_on(ctx: Int, moved: Int):
    """A connection that has left its task here goes to the next of the workers this
    one is handing on to; if that one takes none (it is stopping), it is this
    worker's again."""
    var cx = _ctx(ctx)
    var n = len(cx[].shed_to)
    if n > 0:
        var to = cx[].shed_to[cx[].shed_next % n]
        cx[].shed_next += 1
        if balance_post(cx[].balance, to, moved):
            _bump(_StatsPtr(unsafe_from_address=cx[].stats)[].moved, 1)
            return
    conn_adopt(ctx, moved)


def conn_adopt(ctx: Int, moved: Int):
    """The connection `moved` becomes this worker's: registered with it, counted, and
    served by a task of its own from the bytes that came with it. While the worker
    shuts down one with no request begun is closed, as its idle connections are."""
    var cx = _ctx(ctx)
    var m = moved_at(moved)
    if cx[].draining and m[].input.readable() == 0:
        _bump(_StatsPtr(unsafe_from_address=cx[].stats)[].closed, 1)
        moved_drop(moved)
        return
    var ex = exec_at(cx[].executor)
    var stream = adopt_connection(m[].fd, cx[].executor)
    if not stream.is_valid():
        # Its socket is closed, and the place it held is free.
        _bump(_StatsPtr(unsafe_from_address=cx[].stats)[].closed, 1)
        if m[].home != cx[].worker:
            balance_give_place(cx[].balance, m[].home)
        else:
            cx[].conn_cap += 1
            slot_free(ctx)
        moved_free(moved)
        return
    # What came with it was received by another worker: input this one's last reap of
    # its ring does not cover (`Request._input_batch`).
    ex[].io.reaps += 1
    var s = src_at(stream.src)
    s[].peer = m[].peer
    s[].peer6 = m[].peer6
    cx[].connections += 1
    cx[].holders += 1
    cx[].conn_cap += 1
    spawn(_serve_conn(stream.src, stream.gen, ctx, moved)).detach()


@no_inline
def _conn_arrive(c: ConnPtr, moved: Int):
    """A connection another worker handed on begins here where it left off there: an
    HTTP/1.1 connection past its first request, with what was received of the next."""
    var cx = _ctx(c[].ctx)
    var m = moved_at(moved)
    c[].h2_probe = False
    c[].requests = m[].requests
    c[].alt_svc_sent = m[].alt_svc_sent
    c[].home = m[].home
    var n = m[].input.readable()
    if n > 0:
        conn_borrow_input(c, n)
        c[].inbuf.append(m[].input.read_ptr(), n)
        c[].request_started = True
        c[].head_since = _now_ns(c) - m[].waited
        c[].deadline = deadline_after(c[].head_since, cx[].request_ns)
    moved_free(moved)


def _on_wait_failure(c: ConnPtr, code: Int):
    """A wait ended by timeout, cancellation or an I/O error."""
    if c[].state == S_LEAVE:
        _stay(c)  # it ends here, as the connection it was: one waiting for a request's head
    if c[].state == S_STREAM_WAIT or c[].state == S_TASK_WAIT:
        # The producer (or handler) task still uses this connection: never
        # abandon it. Cancel it and keep waiting for it to return. (At the front
        # of the queue, if this connection was told to go at the front of it: it
        # is being shed, and what it holds is freed when the handler has returned.)
        if rec_at(exec_at(_ctx(c[].ctx)[].executor)[].current)[].urgent:
            raw_cancel_first(c[].stream_task)
        else:
            raw_cancel(c[].stream_task)
        return
    if code == ERR_TIMED_OUT and c[].state == S_HEAD and c[].request_started:
        _head_error(c, 408)
    elif code == ERR_TIMED_OUT and c[].state == S_BODY:
        _error_response(c, 408)
    else:
        c[].state = S_CLOSE  # idle timeout, cancellation, reset, write timeout


comptime _RUN_ON = 0
"""What a state's function returns to go round again, in the state it left the
connection in. The other answer is IO_PENDING: suspend."""


@always_inline
def _send_failed(c: ConnPtr, r: Int) -> Int:
    """After `_send_out` answered below zero: suspend, or close on a failure."""
    if r == IO_PENDING:
        return IO_PENDING
    c[].state = S_CLOSE
    return _RUN_ON


@always_inline
def _head_wait(c: ConnPtr, cfg: ServerConfig, avail: Int, undecided: Bool) -> Int:
    """S_HEAD without a whole head buffered: read more."""
    if avail >= cfg.max_head:
        _head_error(c, 431)
        return _RUN_ON
    c[].scan = 0 if undecided else (avail - 3 if avail > 3 else 0)
    var r = _recv(c, 4096)
    if r == IO_PENDING:
        if _ctx(c[].ctx)[].draining and not c[].request_started and avail == 0:
            c[].state = S_CLOSE  # shutting down: no request here
            return _RUN_ON
        if avail == 0 and c[].out.readable() == 0:
            conn_idle_buffers(c)  # nothing to hold while waiting
        return IO_PENDING
    if r == _NEED_FLUSH:
        _begin_flush(c)
        return _RUN_ON
    if r > 0 and not c[].request_started:
        c[].request_started = True
        c[].head_since = _now_ns(c)
        c[].deadline = deadline_after(c[].head_since, _ctx(c[].ctx)[].request_ns)
        if _ctx(c[].ctx)[].shedding:
            _shed_step(c)  # this worker is behind and others are not: it may go to one
    if r == 0:
        _on_eof(c)  # clean between requests
    elif r < 0:
        _on_wait_failure(c, r)
    return _RUN_ON


@always_inline
def _head_arrived(ca: Int, c: ConnPtr, cfg: ServerConfig, p: Int, limit: Int, avail: Int):
    """S_HEAD with a whole head buffered (a CRLFCRLF ends at `limit`: the
    head's, or a later one): parse it and pick what comes next."""
    if limit > cfg.max_head:
        _head_error(c, 431)  # whole head arrived in one read
        return
    exec_at(_ctx(c[].ctx)[].executor)[].io.bufs.take_fields(c[].head.headers)
    var end = parse_head_at(p, limit, Pointer(to=c[].head).unsafe_origin_cast[MutUntrackedOrigin]())
    if end < 0:
        _head_error(c, -end)
        return
    var h = Pointer(to=c[].head)
    c[].keep_alive = h[].keep_alive
    c[].is_head = is_head_method(p + h[].method_off, h[].method_len)
    c[].req_end = end
    _resolve_endpoint(ca)
    if c[].endpoint.is_task():
        c[].watch_off = is_upgrade(_req(ca))  # its handler reads the socket
        _begin_task(c, end, avail)
        return
    if h[].content_length > cfg.max_body:
        _error_response(c, 413)
        return
    if not h[].has_body():
        c[].body_len = 0
        c[].state = S_DISPATCH
        return
    c[].body_pos = end
    if h[].expect_continue and avail <= end:
        # Queued behind any pending pipelined responses.
        c[].out.append_str("HTTP/1.1 100 Continue\r\n\r\n")
        c[].state = S_CONTINUE
    else:
        c[].state = S_BODY


comptime _CRLF_CRLF = UInt32(0x0A0D0A0D)
"""CR LF CR LF, as `load4` reads them."""


@always_inline
def _in_head(ca: Int, c: ConnPtr, cfg: ServerConfig) -> Int:
    var p = c[].inbuf.read_ptr()
    var avail = c[].inbuf.readable()
    var undecided = False
    if c[].h2_probe:
        var proto = _h2_probe(c)
        if proto > 0:
            c[].h2_probe = False
            c[].state = S_H2
            return _RUN_ON
        undecided = proto == 0
        c[].h2_probe = undecided
        if proto < 0 and not cfg.h1:
            c[].state = S_CLOSE  # HTTP/2 alone here (`ServerConfig.h1`), and this is not it
            return _RUN_ON
    if c[].scan == 0 and avail >= 3 and not undecided:
        var first = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
        if first[] == UInt8(13) and first[unsafe_offset=1] == UInt8(10) and first[unsafe_offset=2] != UInt8(13):
            # One empty line before a request line is skipped (RFC 9112 2.2:
            # some clients send one after a body), CR LF only, and once the
            # line it precedes has begun to arrive. Until then it is the
            # head's first two bytes, with the head's limits and timeout; a
            # second empty line is no request, as before.
            c[].inbuf.consume(2)
            c[].inbuf.compact()  # the head starts the buffer, for what points into it
            p = c[].inbuf.read_ptr()
            avail = c[].inbuf.readable()
    var end = -1
    if not undecided:
        if c[].scan == 0 and avail >= 16 and avail <= cfg.max_head and load4(p + avail - 4) == _CRLF_CRLF:
            # What has arrived ends with a blank line, as a request with no
            # body does: the parser finds where the head ends as it reads its
            # lines (the first blank one), and no scan is made for it first.
            end = avail
        else:
            end = find_head_end(p, avail, c[].scan)
    if end < 0:
        return _head_wait(c, cfg, avail, undecided)
    _head_arrived(ca, c, cfg, p, end, avail)
    return _RUN_ON


@always_inline
def _body_arrived(c: ConnPtr, cfg: ServerConfig) -> Bool:
    """S_BODY: whether the whole body is buffered, or an error replaced it."""
    var hl = c[].head.head_len
    if not c[].head.chunked:
        var cl = c[].head.content_length
        if c[].inbuf.readable() - hl < cl:
            return False
        c[].body_len = cl
        c[].req_end = hl + cl
        c[].state = S_DISPATCH
        return True
    var total = c[].inbuf.readable()
    var r = c[].dec.feed(c[].inbuf.read_ptr(), hl, c[].body_pos, total, cfg.max_body)
    if r < 0:
        _error_response(c, -r)
        return True
    c[].body_pos = r
    if r - hl > 2 * cfg.max_body + 65536:
        # Framing overhead (tiny chunks, long extensions) also
        # occupies the buffer until the request completes.
        _error_response(c, 413)
        return True
    if not c[].dec.done():
        return False
    c[].body_len = c[].dec.body_len
    c[].req_end = r
    c[].state = S_DISPATCH
    return True


@always_inline
def _in_body(c: ConnPtr, cfg: ServerConfig) -> Int:
    if _body_arrived(c, cfg):
        return _RUN_ON
    # Need more body bytes (the head stays at offset 0: reserve only
    # grows, it never compacts a buffer whose read cursor is 0).
    var want = 16384
    if not c[].head.chunked:
        want = c[].head.content_length - (c[].inbuf.readable() - c[].head.head_len)
    var r = _recv(c, want)
    if r == IO_PENDING:
        return IO_PENDING
    if r == _NEED_FLUSH:
        _begin_flush(c)
    elif r == 0:
        _on_eof(c)  # peer gave up mid-body; earlier answers still go out
    elif r < 0:
        _on_wait_failure(c, r)
    return _RUN_ON


@always_inline
def _in_continue(c: ConnPtr) -> Int:
    var r = _send_out(c)
    if r < 0:
        return _send_failed(c, r)
    c[].out.clear()
    c[].state = S_BODY
    return _RUN_ON


@always_inline
def _in_stream_head(c: ConnPtr) -> Int:
    var r = _send_out(c)
    if r < 0:
        return _send_failed(c, r)
    c[].out.clear()
    c[].head_out = True
    c[].stream_task = start_producer(c)
    c[].state = S_STREAM_WAIT
    return _RUN_ON


@always_inline
def _in_stream_wait(c: ConnPtr, cfg: ServerConfig) -> Int:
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
    c[].deadline = deadline_after(_now_ns(c), _ctx(c[].ctx)[].write_ns)
    c[].state = S_WRITE
    return _RUN_ON


@always_inline
def _in_write(c: ConnPtr, ex: Int) -> Int:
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
        if r < 0:
            if r != IO_PENDING:
                c[].resp_done = False  # known to have failed before the hook runs
            return _send_failed(c, r)
        if not c[].keep_alive or _ctx(c[].ctx)[].draining:
            _begin_linger(c)
            return _RUN_ON
        c[].out.clear()
        _start_next_request(c)
    # Pipelined or back-to-back requests still let others run.
    return IO_PENDING if io_budget_yield(ex) else _RUN_ON


@always_inline
def _in_flush(c: ConnPtr) -> Int:
    var r = _send_out(c)
    if r < 0:
        return _send_failed(c, r)
    c[].out.clear()
    _set_read_deadline(c)
    c[].state = c[].flush_return
    return _RUN_ON


@always_inline
def _in_task_wait(c: ConnPtr, ex: Int) -> Int:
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
    var ok = _stream_result(c[].stream_task) or c[].settled
    raw_release[Int](c[].stream_task)
    c[].stream_task = RawTask(0, 0)
    _task_done(c, ok)
    return _RUN_ON


@always_inline
def _in_linger(c: ConnPtr) -> Int:
    if not c[].shut:
        var r = conn_tx(c)[].shutdown(c[].src, c[].gen, c[].tx_state)
        if r == WANT_READ or r == WANT_WRITE:
            var w: Int
            if r == WANT_READ:
                w = io_begin_wait[False](c[].src, c[].deadline)
            else:
                w = io_begin_wait[True](c[].src, c[].deadline)
            if w == IO_PENDING:
                return IO_PENDING
            c[].state = S_CLOSE
            return _RUN_ON
        if r != 1:
            c[].state = S_CLOSE
            return _RUN_ON
        c[].shut = True
    c[].inbuf.clear()
    var r = _recv(c, 16384)
    if r == IO_PENDING:
        return IO_PENDING
    if r > 0 and r < c[].linger_left:
        c[].linger_left -= r
        return _RUN_ON
    c[].state = S_CLOSE  # the peer closed, the budget ran out, or an error
    return _RUN_ON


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
        var r = _RUN_ON
        if st == S_HEAD:
            r = _in_head(ca, c, cfg)
        elif st == S_CONTINUE:
            r = _in_continue(c)
        elif st == S_BODY:
            r = _in_body(c, cfg)
        elif st == S_DISPATCH:
            _dispatch(ca)
        elif st == S_STREAM_HEAD:
            r = _in_stream_head(c)
        elif st == S_STREAM_WAIT:
            r = _in_stream_wait(c, cfg)
        elif st == S_WRITE:
            r = _in_write(c, ex)
        elif st == S_FLUSH:
            r = _in_flush(c)
        elif st == S_SPAWN:
            if not c[].watch_off:  # (not a WebSocket's: it keeps its task)
                c[].state = S_HANDLER
                return _RUN_HANDLER
            c[].stream_task = c[].endpoint._spawn(_req(ca), _res(ca))
            task_hint(c[].stream_task, ca)
            c[].state = S_TASK_WAIT
        elif st == S_TASK_WAIT:
            r = _in_task_wait(c, ex)
        elif st == S_LINGER:
            r = _in_linger(c)
        elif st == S_WS_CLOSE:
            var step = ws_closing_step(c)
            if step == IO_PENDING:
                return IO_PENDING
            if step == WS_LINGER and not c[].peer_eof:
                _linger(c)  # (the request ends here, and its WebSocket state with it)
            else:
                c[].state = S_CLOSE
        elif st == S_H2:
            return h2_step(ca, False)  # the preface just arrived
        elif st == S_LEAVE:
            r = _in_leave(c)
        elif st == S_MOVED:
            return 0  # its socket is another worker's now: nothing to close
        else:
            conn_tx(c)[].close(c[].src, c[].gen, c[].tx_state)
            return 0
        if r == IO_PENDING:
            return IO_PENDING


# --------------------------------------------------------------------------
# Tasks
# --------------------------------------------------------------------------


@no_inline
def _conn_new(src: Int, gen: Int, ctx: Int, moved: Int) -> Int:
    """A connection's record, as its task starts: one just accepted, or (`moved`) one
    another worker handed on."""
    var cx = _ctx(ctx)
    var tx_state = cx[].tx.open(src, gen, cx[].tx_config)
    var a = alloc(Layout[Conn].single())
    a.unsafe_ptr().unsafe_write(Conn(src, gen, ctx, tx_state if tx_state > 0 else 0))
    var addr = Int(a^.unsafe_leak())
    var c = _conn(addr)
    var ex = exec_at(cx[].executor)
    if moved == 0:
        _bump(_StatsPtr(unsafe_from_address=cx[].stats)[].accepted, 1)
    c[].reg = len(cx[].conns)
    cx[].conns.append(addr)
    c[].task = RawTask(ex[].current, rec_at(ex[].current)[].gen)
    task_hint(c[].task, addr)
    c[].home = cx[].worker
    c[].h2_probe = cx[].config.h2
    c[].deadline = deadline_after(ex[].now(), cx[].idle_ns)
    if tx_state < 0:
        c[].state = S_CLOSE  # the transport refused the connection
    if moved != 0:
        _conn_arrive(c, moved)
    return addr


@always_inline
def slot_free(ctx: Int):
    """Under `max_connections`: a connection has closed or left, or a place has come
    back. The accept loop goes on if it was waiting for one and there is one."""
    var cx = _ctx(ctx)
    if cx[].slot_wait.rec != 0 and cx[].connections < cx[].conn_cap:
        _ = exec_at(cx[].executor)[].wake(cx[].slot_wait, WAKE_NOTIFY)
        cx[].slot_wait = WaitToken(0, 0, 0)


@always_inline
def drain_look(ctx: Int):
    """A connection or a piece of supervised work is over: if it was the last, a
    graceful shutdown waiting for them goes on."""
    var cx = _ctx(ctx)
    if cx[].watch.rec != 0 and cx[].connections == 0 and cx[].pending == 0:
        _ = exec_at(cx[].executor)[].wake(cx[].watch, WAKE_NOTIFY)
        cx[].watch = WaitToken(0, 0, 0)


@no_inline
def _conn_free(addr: Int):
    var c = _conn(addr)
    var ctx = c[].ctx
    var cx = _ctx(ctx)
    var moved = c[].moved
    cx[].connections -= 1
    _req_end(addr)
    if moved == 0:
        _bump(_StatsPtr(unsafe_from_address=cx[].stats)[].closed, 1)
        if cx[].capped and c[].home != cx[].worker:
            cx[].conn_cap -= 1
            balance_give_place(cx[].balance, c[].home)
    else:
        # Handed to another worker (neither closed nor, there, accepted): under
        # `max_connections` its place goes with it.
        moved_at(moved)[].home = c[].home
        cx[].conn_cap -= 1
    slot_free(ctx)
    var last = cx[].conns.pop()
    if last != addr:
        cx[].conns[c[].reg] = last
        _conn(last)[].reg = c[].reg
    conn_return_buffers(c)
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[Conn].single()))
    if moved != 0:
        _send_on(ctx, moved)
    drain_look(ctx)
    _ctx_release(ctx)


comptime _RUN_HANDLER = -77
"""`_conn_step`: the request's async handler is to be awaited now, by the
connection's task."""


@no_inline
def _handler_begin(ca: Int) -> AsyncHandler:
    """The request's async handler starts in the connection's task: the
    connection watches for the client leaving through the socket's guard
    (`_guard_arm`), as it would while waiting for the handler's task."""
    _guard_arm(ca)
    return _conn(ca)[].endpoint._run


@no_inline
def _guard_arm(ca: Int):
    """Once the request's body is all read (now, or when `_nudge_joiner`
    says so): a client that has left cancels the handler now; one that
    leaves later does, through the socket's guard. Bytes first are a
    further request: no guard. Over TLS the socket cannot tell the two
    apart (a client that leaves sends a close_notify, and may keep its
    side open), so the guard asks `_guard_records`, which has the
    transport read what came. The task is the connection's, which runs
    the handler: the running task may be another (`_nudge_joiner`: the
    reverse proxy's, carrying the body upstream)."""
    var c = _conn(ca)
    if not (c[].h2_slot < 0 and c[].h3 == 0 and c[].body_done and not c[].watch_off and not c[].peer_eof and c[].ws == 0):
        return
    if c[].inbuf.readable() > c[].req_end:
        return  # pipelined: answered in turn
    var ex = exec_at(_ctx(c[].ctx)[].executor)
    if _client_left(c):
        c[].peer_eof = True
        c[].keep_alive = False
        ex[].cancel(c[].task.rec, c[].task.gen)
        return
    if c[].watch_off:
        return
    if c[].tx_state != 0:
        guard_with_check(c[].src, c[].task.rec, c[].task.gen, _guard_records, ca)
    else:
        guard_on_hangup(c[].src, c[].task.rec, c[].task.gen)


@no_inline
def _guard_records(ca: Int) -> Int:
    """Bytes came for a TLS connection whose handler runs in its task
    (`guard_with_check`; the handler is waiting, not running): the
    transport reads them. A close_notify, or the end of input, is the
    client leaving; plaintext is a further request's, kept in the input
    buffer for its turn; part of a record is neither yet."""
    var c = _conn(ca)
    if _client_left(c):
        c[].peer_eof = True
        c[].keep_alive = False
        return GUARD_LEFT
    if c[].watch_off:
        return GUARD_OFF
    return GUARD_KEEP


@no_inline
def _handler_end(ca: Int, code: Int) -> Int:
    """The handler returned `code`: its response is finished, and the
    connection goes on (`_conn_step`)."""
    var c = _conn(ca)
    guard_on_hangup(c[].src, 0, 0)
    var s = src_at(c[].src)
    if s[].hup or s[].err:
        # The guard cancelled the handler for the client leaving: as a
        # watching connection marks it.
        c[].peer_eof = True
        c[].keep_alive = False
    _task_done(c, code == 0 or c[].settled)
    return _conn_step(ca, False)


__async def _serve_conn(src: Int, gen: Int, ctx: Int, moved: Int) -> Int:
    var c = _conn_new(src, gen, ctx, moved)
    var code = _conn_step(c, False)
    while code == IO_PENDING or code == _RUN_HANDLER:
        if code == _RUN_HANDLER:
            var handler = _handler_begin(c)
            var r = __await handler(_req(c), _res(c))
            code = _handler_end(c, r)
        else:
            suspend_into(io_slot(_ctx(ctx)[].executor))
            code = _conn_step(c, True)
    _conn_free(c)
    return 0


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
    app_work_untrack(ctx)
    cx[].pending -= 1
    drain_look(ctx)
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
    return _ArgsPtr(unsafe_from_address=cx[].args)[].drain_deadline.load[ordering=Ordering.acquire]()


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

