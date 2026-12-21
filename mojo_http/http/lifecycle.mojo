"""A server from start to stop: `HttpServer`, its supervisor and workers, connection admission, draining, and the TLS and HTTP/3 parts that start with it."""

from std.ffi import c_int
from std.atomic import Atomic, Ordering
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memmove
from std.os import getenv
from std.sys import CompilationTarget, size_of
from mojo_http.h2.frame import PREFACE, PREFACE_LEN
from mojo_http.h2.server import (
    h2_body_step,
    h2_drain,
    h2_file_send,
    h2_held,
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
    h3_active,
    h3_server_of,
    h3_shared_send,
    h3_shed,
    h3_stream_send,
    h3_tables_free,
)
from mojo_http.quic.server import serve_quic
from .shared import shared_bytes
from .compress import compress_buffered, compress_file_piece, compress_piece, compressor_free, stream_end
from mojo_http.net.tcp import LISTEN_FD_ENV, SharedListener, unbind_unix, unix_path
from mojo_http.net.udp import route_by_connection_id, udp_bound_fd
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
from mojo_http.platform.clock import NEVER_NS, deadline_after, monotonic_ns, ms_to_ns
from mojo_http.platform.fs import pread
from mojo_http.platform.memory import MemoryGauge
from mojo_http.platform.socket import IPPROTO_TCP, TCP_QUICKACK, sys_queued, sys_setsockopt_int
from mojo_http.platform.socket import PEEK_DATA, PEEK_NONE, Ipv6, format_ipv4, format_ipv6, reserve_descriptors, sys_close, sys_peek
from mojo_http.runtime import WorkerGroup, sleep_ms, spawn, wait_drain
from mojo_http.runtime._coro import suspend_into
from mojo_http.quic.token import TOKEN_KEY_LEN, TokenLog
from mojo_http.tls.crypto import random_bytes
from mojo_http.tls.identity import CLIENT_AUTH_NONE, ClientAuth, ClientCertificate, no_client_certificate
from mojo_http.tls.session import H2_ALPN, H2_ONLY_ALPN, H3_ALPN, HTTP11_ALPN, TlsConfig, TlsTransport, tls_client_certificate, tls_held, tls_reload
from mojo_http.runtime.executor import (
    RawTask,
    current_executor,
    exec_at,
    measure_load,
    measure_load_end,
    raw_cancel,
    raw_cancel_first,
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
from mojo_http.runtime.notice import rearm_notice, wait_notice
from mojo_http.runtime.task import WAKE_NOTIFY, Status, WaitToken, rec_at
from .app import (
    App,
    Endpoint,
    FnApp,
    HeadHook,
    ResponseHook,
    ResponseInfo,
    Resolver,
    _no_head_hook,
    _no_wants_head,
    _on_head,
    _on_response,
    _resolve,
    _wants_head,
)
from .balance import BALANCE_WINDOW_NS, balance_close, balance_free, balance_new, balance_open, balance_take, moved_drop
from .buffer import ByteBuf
from .budget import SHED_FLOOR, WATCH_MS, WATCH_PACE_MS, BudgetWatch
from .parser import (
    ChunkedDecoder,
    RequestHead,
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
from mojo_http.platform.thread import own_cpus
from mojo_http.runtime.share import core_share_free, core_share_join, core_share_leave, core_share_new, core_share_state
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
    _req_end,
    _res,
)

from .server import (
    ConnPtr,
    Handler,
    no_tls_held,
    S_H2,
    S_HEAD,
    ServerConfig,
    ServerCtx,
    ServerStats,
    _Stats,
    _StatsPtr,
    _conn,
    _ctx,
    _serve_conn,
    balance_look,
    conn_adopt,
    conn_buffers,
)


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
    var head_hook: HeadHook
    var wants_head: def(Int) thin -> Bool
    """The application's `on_head`, and whether a worker's instance wants it
    called (`App.head_hook`)."""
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
    var h3_fds: List[Int]
    """The server owns these UDP sockets in SO_REUSEPORT group order.
    Each worker borrows its socket until its endpoint stops. Empty when
    HTTP/3 is unavailable."""
    var h3_routed: Bool
    var h3_port: Int
    var h3_start: def(Int, Int, Int) thin -> None
    """Starts a worker's HTTP/3 endpoint (only `start_tls` sets a real one,
    so a plain server doesn't link QUIC's TLS)."""
    var h3_token_key: List[UInt8]
    """The key of every worker's QUIC address tokens (mojo_http/quic/token.mojo):
    one per server, so a token one worker gave works on another's."""
    var h3_token_log: TokenLog
    """Which of those tokens have been presented: one per server too, so a
    token works once, whichever workers it is shown to."""
    var client_cert: def(Int) thin -> ClientCertificate
    """For each worker's `ServerCtx.client_cert`."""
    var tls_held: def(Int) thin -> Int
    """For each worker's `ServerCtx.tls_held`."""
    var share: Int
    """The workers' `CoreShare` (runtime/share.mojo) when each has a CPU of its
    own (`ServerConfig.pin_workers`), else 0: where each is kept, and the
    cores they share while the server has next to nothing to do."""
    var budget_base: Atomic[Int]
    """What the container held just before the server's first connection, which an
    automatic memory budget is worked out from (`_budget_base`); -1 until there is
    one. One figure for every worker, so that all hold to the same budget."""
    var balance: Int
    """The workers' `Balance` (`balance.mojo`) when a busy one hands connections to
    the others (`ServerConfig.balance_workers`: several threaded workers, plain TCP),
    else 0. Freed after the workers stop."""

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
        var m = alloc(Layout[_CtlPool](length=workers))
        for i in range(workers):
            m.unsafe_ptr().unsafe_offset(i).unsafe_write(_CtlPool())
        self.pools = Int(m^.unsafe_leak())
        var st = alloc(Layout[_Stats](length=workers))
        for i in range(workers):
            st.unsafe_ptr().unsafe_offset(i).unsafe_write(_Stats())
        self.stats = Int(st^.unsafe_leak())
        self.response_hook = _no_hook
        self.head_hook = _no_head_hook
        self.wants_head = _no_wants_head
        self.config = config
        self.tx = tx
        self.tx_config = tx_config
        self.accepting = Atomic[Int](workers)
        self.fd_closed = False
        self.own_fds = List[Int]()
        self.drain_deadline = Atomic[Int](NEVER_NS)
        self.unix_path = String()
        self.h3_tls = 0
        self.h3_fds = List[Int]()
        self.h3_routed = False
        self.h3_port = 0
        self.h3_start = _no_h3_start
        self.h3_token_key = List[UInt8]()
        self.h3_token_log = TokenLog(64)  # a server with HTTP/3 makes a whole one
        self.client_cert = no_client_certificate
        self.tls_held = no_tls_held
        self.share = 0
        self.budget_base = Atomic[Int](-1)
        self.balance = 0

comptime _ArgsPtr = Pointer[_ServeArgs, MutUntrackedOrigin]

@no_inline
def _listen_fd(args: Int, worker: Int) -> Int:
    var a = _ArgsPtr(unsafe_from_address=args)
    return a[].own_fds[worker] if len(a[].own_fds) > 0 else a[].fd

@no_inline
def _stop_accepting(args: Int, worker: Int):
    var a = _ArgsPtr(unsafe_from_address=args)
    if a[].share != 0:
        core_share_leave(a[].share, worker)  # what it has left to do, on its own CPU
    if len(a[].own_fds) > 0:
        # Its own socket: closed now, so the kernel sends the others its
        # share (connections already in its backlog are refused).
        SharedListener(a[].own_fds[worker]).close()
        a[].own_fds[worker] = -1
        _ = a[].accepting.fetch_sub[ordering=Ordering.acquire_release](1)
        return
    if a[].accepting.fetch_sub[ordering=Ordering.acquire_release](1) == 1:
        SharedListener(a[].fd).close()
        a[].fd_closed = True
        if a[].unix_path.byte_length() > 0:
            unbind_unix(a[].unix_path)


comptime _FD_ROOM = 1 << 16
"""Descriptors a server with no limit on its connections makes room for when it
starts: half a megabyte of the kernel's memory, and no waiting for the table to
grow until there are more than that."""
comptime _FD_SPARE = 1024
"""With a limit, that many and these: listeners, files, upstream connections."""


@no_inline
def connection_share(cap: Int, workers: Int, worker: Int) -> Int:
    """`worker`'s part of `max_connections`: `cap` in all, no two more than one apart."""
    return cap // workers + (1 if worker < cap % workers else 0)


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
    comptime if CompilationTarget.is_linux():
        cx[].delay_ack = (
            a[].tx_config == 0
            and a[].unix_path.byte_length() == 0
            and getenv(LISTEN_FD_ENV).byte_length() == 0
            and getenv("MOJO_HTTP_DELAY_ACK") == "1"
        )
    cx[].app_drop = a[].app_drop
    cx[].ctl_pool = a[].pools + worker * size_of[_CtlPool]()
    cx[].stats = a[].stats + worker * size_of[_Stats]()
    cx[].response_hook = a[].response_hook
    cx[].head_hook = a[].head_hook
    cx[].head_hooks = a[].wants_head(app)
    cx[].client_cert = a[].client_cert
    cx[].tls_held = a[].tls_held
    var cap = a[].config.max_connections
    if cap > 0:
        cx[].capped = True
        cx[].conn_cap = connection_share(cap, a[].workers, worker)
    cx[].worker = worker
    cx[].balance = a[].balance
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
    _budget_end(addr)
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
    if not cx[].capped or cx[].connections < cx[].conn_cap:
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
    if cx[].adopt_task.rec != 0:
        raw_cancel(cx[].adopt_task)  # it takes what is in its place once more, and no more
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
        var t = src_at(c[].src)[].reader_waits()
        if t.rec != 0:
            _ = exec_at(_ctx(c[].ctx)[].executor)[].wake(t, WAKE_NOTIFY)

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
    var deadline = _ArgsPtr(unsafe_from_address=cx[].args)[].drain_deadline.load[ordering=Ordering.acquire]()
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
    _budget_end(ctx)  # nothing is left to hold to it
    _ctx_release(ctx)
    return 0


# --------------------------------------------------------------------------
# The memory budget (`ServerConfig.memory_budget`)
# --------------------------------------------------------------------------

comptime _INDEX_BITS = 24


def conn_held(c: ConnPtr) -> Int:
    """What closing a connection would give back of the worker's own memory, near
    enough: what its buffers hold, what the I/O driver keeps for its socket (input moved
    off the ring, the send queue, the send in flight), and its HTTP/2 streams' and
    WebSockets' share."""
    var ex = exec_at(_ctx(c[].ctx)[].executor)
    var n = conn_buffers(c) + ex[].io.held(c[].src) + _ctx(c[].ctx)[].tls_held(c[].tls)
    if c[].h2 != 0:
        n += h2_held(c[].h2)
    return n


def conn_queued(c: ConnPtr) -> Int:
    """The bytes the kernel has queued for a connection's socket, either way (two
    system calls)."""
    var s = src_at(c[].src)
    if s[].open and s[].gen == c[].gen:
        return sys_queued(Int32(s[].fd))
    return 0


comptime _OWN_BIT = 1 << _INDEX_BITS
"""In a candidate's key, above its index: it is at the floor on the worker's own
memory, without what the kernel holds for it."""


@no_inline
def _shed(ctx: Int, need: Int, kernel: Bool, mut worth: Int, mut left: Int) -> Int:
    """Close this worker's connections that hold the most, heaviest first, until those
    closed held `need` bytes between them or none is left above the floor. A connection
    already told to go and not yet gone counts towards `need`: it is not closed twice,
    and what it will give back is not asked of another. Each goes at once: its socket
    is reset and what the kernel and the driver hold for it is dropped (`IoDriver.abort`),
    then its task is cancelled as a `stop` cancels it, and runs ahead of everything
    waiting to run: under the load that fills memory that is thousands of tasks, and
    what a connection holds is not given back until its own task has let go of it.

    `kernel`: a connection under the floor on the worker's own memory is weighed with
    what the kernel has queued for its socket too (asked, a connection at a time, only
    when the kernel's share of what is held is large). That is for ranking and for
    covering the need.

    Nothing is closed when the connections at the floor or above hold less than an
    eighth of `need` between them: they are then not what fills the memory.

    How many went. `worth` is how many connections were at the floor or above, those
    already going included (none: there is nothing here to close, now or in a moment).
    `left` is what those at the floor on the worker's own memory, neither closed nor
    going, hold of it between them, HTTP/3's with the rest: the same sum whether or not
    the kernel was asked, so that one pass's can be compared with another's. With a
    `need` of 0 nothing is closed, no list is made, and `left` is that sum alone."""
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    var heavy = List[Int]()
    var going = 0
    var total = 0
    var total_ranked = 0
    var seen = 0
    for k in range(len(cx[].conns)):
        var c = _conn(cx[].conns[k])
        var own = conn_held(c)
        var held = own
        if kernel and own < SHED_FLOOR:
            held += conn_queued(c)
        if held < SHED_FLOOR:
            continue
        seen += 1
        if c[].task.rec != 0 and rec_at(c[].task.rec)[].gen == c[].task.gen and rec_at(c[].task.rec)[].cancel_requested:
            going += held
            continue
        if own >= SHED_FLOOR:
            total += own
        total_ranked += held
        if need > 0:
            heavy.append((held << (_INDEX_BITS + 1)) | (_OWN_BIT if own >= SHED_FLOOR else 0) | k)
    worth = seen
    var count = 0
    var taken = 0
    var taken_own = 0
    var quic = 0
    var quic_worth = 0
    var h3 = cx[].h3_env != 0 and not cx[].h3_draining
    var sums = [0, 0]  # how many of HTTP/3's connections are at the floor, and what they hold
    if h3:
        _ = cx[].h3_shed(cx[].h3_env, 0, Int(sums.unsafe_ptr()))  # a sum, nothing closed
        quic_worth = sums[0]
        quic = sums[1]
    if need > 0 and going + total_ranked + quic < need // 8:
        # The connections here hold less than an eighth of what is asked. Then they
        # are not what fills the memory: the application is, or another process, or
        # pages the allocator has kept. Closing them would give back next to nothing
        # and cost each of them its request. Nothing is closed, and the pass counts
        # as one that found nothing worth closing.
        worth = 0
        left = total + quic
        return 0
    if need > going and len(heavy) > 0:
        sort(heavy)
        # Where the selection stops: the heaviest down to `first` cover the need.
        var first = len(heavy)
        while first > 0 and going + taken < need:
            first -= 1
            taken += heavy[first] >> (_INDEX_BITS + 1)
            if (heavy[first] & _OWN_BIT) != 0:
                taken_own += heavy[first] >> (_INDEX_BITS + 1)
        # Cancelled lightest of them first: each goes to the front of the ready queue,
        # so the heaviest, told last, lets go of what it holds first.
        for i in range(first, len(heavy)):
            var c = _conn(cx[].conns[heavy[i] & (_OWN_BIT - 1)])
            ex[].io.abort(c[].src)
            raw_cancel_first(c[].task)
            count += 1
    left = total - taken_own
    worth += quic_worth
    if h3 and need > going + taken:
        # HTTP/3's connections are QUIC's, not in the list above: what the others did
        # not cover is asked of them.
        sums[0] = 0
        sums[1] = 0
        count += cx[].h3_shed(cx[].h3_env, need - going - taken, Int(sums.unsafe_ptr()))
        quic = sums[1]
    left += quic
    if count > 0:
        _ = _StatsPtr(unsafe_from_address=cx[].stats)[].shed.fetch_add[ordering=Ordering.relaxed](count)
    return count


struct _Budget(Movable):
    """One worker's hold on the server's memory budget."""

    var ctx: Int
    var gauge: MemoryGauge
    var watch: BudgetWatch
    var budget: Int
    var given: Bool
    """The budget is a figure the server was given, not one it works out."""
    var idle: Int
    """While the budget waits for the server's first connection (`_budget_base`):
    what this worker's last look without one found held. -1 once it is settled."""
    var due: Int
    """When this worker next looks, by its executor's clock."""
    var said: Int
    var pacer: RawTask
    """The task that wakes the worker while the budget is passed, or none."""
    var near: Bool
    """The last look found the budget close, or passed: the next comes soon."""

    def __init__(out self, ctx: Int, workers: Int, configured: Int):
        self.ctx = ctx
        self.gauge = MemoryGauge()
        self.budget = self.gauge.budget(configured)
        self.watch = BudgetWatch(self.budget, self.gauge.limit, workers)
        self.given = configured > 0
        self.idle = self.gauge.held() if self.budget > 0 else -1
        self.due = 0
        self.said = 0
        self.pacer = RawTask(0, 0)
        self.near = False


comptime _TASKS_NEAR = 4
"""Tasks between two chances to look while the budget is close (`Executor.tick_every`)."""

comptime _BudgetPtr = Pointer[_Budget, MutUntrackedOrigin]


def _budget_begin(ctx: Int):
    """This worker starts holding to the server's memory budget, if there is one and
    there is something to measure memory with: a look between batches of tasks, at most
    every `WATCH_MS`, on turns of the loop the worker is making anyway. No task and no
    timer: a worker with nothing to do is not woken for it."""
    var cx = _ctx(ctx)
    var workers = max(_ArgsPtr(unsafe_from_address=cx[].args)[].workers, 1)
    var mem = alloc(Layout[_Budget].single())
    mem.unsafe_ptr().unsafe_write(_Budget(ctx, workers, cx[].config.memory_budget))
    var addr = Int(mem^.unsafe_leak())
    if _BudgetPtr(unsafe_from_address=addr)[].budget <= 0:
        _budget_drop(addr)
        return
    cx[].budget = addr
    var ex = exec_at(cx[].executor)
    ex[].tick_args.append(addr)
    ex[].tick_fn = _budget_ticks
    ex[].tick_due = ex[].now()


def _budget_drop(addr: Int):
    var b = _BudgetPtr(unsafe_from_address=addr)
    b.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=b).unsafe_with_layout(Layout[_Budget].single()))


def _budget_end(ctx: Int):
    """This worker stops holding to it: its connections are gone (a drain is over), or
    its context is."""
    var cx = _ctx(ctx)
    if cx[].budget == 0:
        return
    var b = _BudgetPtr(unsafe_from_address=cx[].budget)
    var ex = exec_at(cx[].executor)
    var k = 0
    while k < len(ex[].tick_args):
        if ex[].tick_args[k] == cx[].budget:
            ex[].tick_args[k] = ex[].tick_args[len(ex[].tick_args) - 1]
            _ = ex[].tick_args.pop()
            continue
        k += 1
    if len(ex[].tick_args) == 0:
        ex[].tick_due = 0
        ex[].tick_every = 0
    if b[].pacer.rec != 0:
        # The pacer still reads this record: it is told to go, and frees it as it does.
        raw_cancel(b[].pacer)
        b[].due = -1
        cx[].budget = 0
        return
    cx[].budget = 0
    _budget_drop(Int(b))


def _budget_ticks(ex_addr: Int):
    """The executor's hook (`Executor.tick_fn`): every budget on this executor that is
    due looks, and the hook is set for the earliest of their next looks."""
    var ex = exec_at(ex_addr)
    var next = 0
    var near = False
    for k in range(len(ex[].tick_args)):
        var b = _BudgetPtr(unsafe_from_address=ex[].tick_args[k])
        if ex[].now() >= b[].due:
            _budget_look(b)
        if next == 0 or b[].due < next:
            next = b[].due
        near = near or b[].near
    ex[].tick_due = next
    # Close to the budget, the worker comes back here after a few tasks, not after a
    # batch of 256: one HTTP/2 connection's turn can answer a hundred requests, and a
    # batch of those is a second of memory filling with nobody looking.
    ex[].tick_every = _TASKS_NEAR if near else 0


def _budget_base(b: _BudgetPtr, active: Bool):
    """Settles the budget once the server has a connection: what the application
    holds is what the container held just before that connection, and the rest of
    the budget is the connections' share of it, which a shed gives an eighth of back
    (`BudgetWatch.target`). An automatic budget is worked out from it too
    (`automatic_budget`): the reserve it keeps under the limit is taken from what the
    application leaves. Later than at the start of the server, so that what an
    application loads as it starts (an ASGI application's lifespan startup, a model,
    a cache) is the application's.

    Until some worker has had a connection each notes what it finds held, at looks
    made on turns of its loop: the look of the turn a first connection arrives on is
    made before that connection's task has run. The first worker to have had one
    (it may be gone again by the look) gives its last figure for all of them.

    The figure is the container's, so it is one server's guess at what no connection
    holds: a server whose first connection comes while another server in the
    container holds much for its own takes that for the application's too, and keeps
    its reserve out of what is left. Less room than its neighbour keeps, never none.
    (A budget that was given stays what it was given: there the guess decides only
    how far under it a shed goes.)"""
    var cx = _ctx(b[].ctx)
    var a = _ArgsPtr(unsafe_from_address=cx[].args)
    var base = a[].budget_base.load()
    if base < 0:
        if not active and _StatsPtr(unsafe_from_address=cx[].stats)[].accepted.load() == 0:
            b[].idle = b[].gauge.held()
            return
        var none = -1
        _ = a[].budget_base.compare_exchange(none, b[].idle)
        base = a[].budget_base.load()
    if not b[].given:
        b[].budget = b[].gauge.budget(0, base)
    b[].watch = BudgetWatch(b[].budget, b[].gauge.limit, b[].watch.workers, base)
    b[].idle = -1


@no_inline
def _budget_look(b: _BudgetPtr):
    """Holds this worker to the server's memory budget: when what the container holds
    (`MemoryGauge`: the kernel's count, its own socket buffers included) is past the
    budget, this worker's share of the excess over the budget's target
    (`BudgetWatch.target`) is shed, and after that what `BudgetWatch` decides. Every
    worker of every server process in the container reads the same figure and does
    the same, each among its own connections."""
    var cx = _ctx(b[].ctx)
    var ex = exec_at(cx[].executor)
    var now = ex[].now()
    # HTTP/3's connections are QUIC's: `connections` counts the TCP ones alone.
    var active = cx[].connections > 0 or (cx[].h3_env != 0 and not cx[].h3_draining and h3_active(cx[].h3_env))
    if b[].idle >= 0:
        _budget_base(b, active)
    var used = b[].gauge.used() if active else 0
    var held = b[].gauge.held() if used > b[].budget else 0
    if held <= b[].budget:
        b[].watch.under()
        var period = b[].watch.period(used, held)
        b[].near = period < WATCH_MS
        b[].due = now + ms_to_ns(period)
        return
    if b[].pacer.rec == 0:
        # Past the budget some things are decided by time, and a worker with nothing
        # else to do would not come back to them: until it is back under, a task
        # wakes it once a second.
        cx[].holders += 1
        var h = spawn(_budget_pacer(b[].ctx, Int(b)))
        b[].pacer = RawTask(h.rec, h.gen)
        h^.detach()
    b[].watch.seen(held)
    var worth = 0
    var left = 0
    var count = 0
    if b[].watch.walk(held, now):
        # The kernel's buffers are asked about, a connection at a time, when they are
        # a quarter or more of what is held.
        count = _shed(b[].ctx, b[].watch.need(held), b[].gauge.sockets * 4 >= held, worth, left)
        b[].watch.walked(held, worth, count, left, now)
    elif b[].watch.recheck(now):
        # The count gives no reason to walk; what the connections hold is added up
        # here instead, and growth it did not show is shed.
        _ = _shed(b[].ctx, 0, False, worth, left)
        var more = b[].watch.rechecked(left, held, now)
        if more > 0:
            count = _shed(b[].ctx, more, False, worth, left)
            b[].watch.reshed(left, now)
    b[].near = True
    b[].due = now + ms_to_ns(b[].watch.period(used, held))
    if count > 0 and now - b[].said >= 1_000_000_000:
        b[].said = now
        print(
            String(
                "mojo_http: ", held >> 20, " MiB held, past the memory budget of ", b[].budget >> 20,
                " MiB: a worker closed the ", count, " connections holding the most",
            ),
            flush=True,
        )


__async def _budget_pacer(ctx: Int, budget: Int) -> Int:
    """While the budget is passed: wakes this worker once a second to look, so that a
    worker gone quiet still makes the decisions that are made by time. It ends when a
    look finds the container back within the budget, or the worker has no more use for
    the budget (`_budget_end`, which leaves the record for this task to free)."""
    var b = _BudgetPtr(unsafe_from_address=budget)
    while True:
        var st = __await sleep_ms(WATCH_PACE_MS)
        if not st.ok() or b[].due < 0:
            break
        _budget_look(b)
        if b[].watch.mark < 0 and b[].watch.quiet < 0 and b[].watch.live < 0:
            break  # that look found it back within the budget
    b[].pacer = RawTask(0, 0)
    if b[].due < 0:
        _budget_drop(budget)
    _ctx_release(ctx)
    return 0

# --------------------------------------------------------------------------
# Connections from other workers (`balance.mojo`, `ServerConfig.balance_workers`)
# --------------------------------------------------------------------------

@no_inline
def _adopter_begin(ctx: Int) -> Int:
    """This worker starts measuring how busy it is, and taking the connections others
    hand it: its place's notice. 0 if the worker is already shutting down (a shutdown
    asked for before this task's first turn found no task to cancel): it takes none."""
    var cx = _ctx(ctx)
    if cx[].draining:
        return 0
    var ex = exec_at(cx[].executor)
    cx[].adopt_task = RawTask(ex[].current, rec_at(ex[].current)[].gen)
    measure_load(ex, BALANCE_WINDOW_NS, balance_look, ctx)
    return balance_open(cx[].balance, cx[].worker, cx[].executor)

@no_inline
def _adopter_take(ctx: Int, notice: Int):
    var cx = _ctx(ctx)
    rearm_notice(notice)  # (before the place is read: a connection put there from now on posts again)
    var taken = balance_take(cx[].balance, cx[].worker)
    for moved in taken:
        conn_adopt(ctx, moved)

@no_inline
def _adopter_end(ctx: Int):
    """The worker is stopping. Its place closes, so a connection offered from now on
    stays with whoever has it. What the place still held is taken if the stop is a
    graceful one (a request that has begun is answered, as this worker's own are),
    and closed if everything here is being cancelled."""
    var cx = _ctx(ctx)
    var ex = exec_at(cx[].executor)
    measure_load_end(ex)
    cx[].shedding = False
    cx[].counted = False
    cx[].shed_left = 0
    cx[].shed_to.clear()
    cx[].adopt_task = RawTask(0, 0)
    var left = balance_close(cx[].balance, cx[].worker)
    for moved in left:
        if cx[].draining:
            conn_adopt(ctx, moved)
        else:
            moved_drop(moved)
    _ctx_release(ctx)

__async def _adopter(ctx: Int) -> Int:
    var notice = _adopter_begin(ctx)
    while notice != 0:
        var st = __await wait_notice(notice)
        if not st.ok():
            break  # cancelled: the worker is stopping
        _adopter_take(ctx, notice)
    _adopter_end(ctx)
    return 0


__async def _http_worker(worker: Int, args: Int) -> Int:
    var a = _ArgsPtr(unsafe_from_address=args)
    if a[].share != 0:
        core_share_join(a[].share, worker)
        if a[].config.share_idle_core:
            current_executor()[].share = a[].share
    var ctx = _ctx_new(args, worker)
    var l = SharedListener(_listen_fd(args, worker)).attach()
    if l.src == 0:
        _stop_accepting(args, worker)
        _ctx_release(ctx)
        return 1
    _ctx_start(ctx)
    _h3_begin(ctx, args, worker)
    spawn(_http_supervisor(ctx)).detach()
    _budget_begin(ctx)
    if _ctx(ctx)[].balance != 0:
        _ctx(ctx)[].holders += 1
        spawn(_adopter(ctx)).detach()
    while True:
        if __await _ConnSlot(ctx) != 0:
            l.close()  # cancelled while at the connection cap
            _stop_accepting(args, worker)
            _ctx_release(ctx)
            return 0
        var a = __await l.accept()
        if a.ok():
            comptime if CompilationTarget.is_linux():
                # Let the first response acknowledge its request. A split
                # request asks for an immediate ACK before waiting for more.
                if _ctx(ctx)[].delay_ack:
                    _ = sys_setsockopt_int(c_int(a.stream.fd()), IPPROTO_TCP, TCP_QUICKACK, 0)
            _admit(ctx)
            spawn(_serve_conn(a.stream.src, a.stream.gen, ctx, 0)).detach()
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

def _no_h3_start(ctx: Int, args: Int, worker: Int):
    pass


def _h3_sockets(host: StringSpan, port: Int, workers: Int) -> List[Int]:
    """A UDP socket for each worker, in order, or none."""
    var fds = List[Int](capacity=workers)
    try:
        for _ in range(workers):
            fds.append(udp_bound_fd(host, port, reuse_port=True))
    except:
        for fd in fds:
            _ = sys_close(c_int(fd))
        fds.clear()
    return fds^

@no_inline
def _h3_begin(ctx: Int, args: Int, worker: Int):
    var a = _ArgsPtr(unsafe_from_address=args)
    a[].h3_start(ctx, args, worker)

def _h3_shed(env: Int, need: Int, sums: Int) -> Int:
    """`h3_shed`, for `ServerCtx.h3_shed`: reached through a pointer, as the endpoint
    itself is, so that a server without HTTP/3 links none of it."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=sums)
    var worth = p[]
    var left = p[unsafe_offset=1]
    var count = h3_shed(env, need, SHED_FLOOR, worth, left)
    p[] = worth
    p[unsafe_offset=1] = left
    return count


def _h3_start(ctx: Int, args: Int, worker: Int):
    """A worker's HTTP/3 endpoint: its UDP socket and task (`start_tls`
    sets this with `config.h3`)."""
    var a = _ArgsPtr(unsafe_from_address=args)
    if worker >= len(a[].h3_fds):
        return
    _ctx(ctx)[].h3_shed = _h3_shed
    var env = h3_endpoint(
        ctx,
        a[].h3_tls,
        a[].h3_fds[worker],
        a[].config.h3_retry,
        Int(a[].h3_token_key.unsafe_ptr()),
        worker,
        a[].h3_routed,
        Int(Pointer(to=a[].h3_token_log)),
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
        http/1.1 (unless `config.h1` is off). `client_auth` asks clients for certificates (mutual TLS:
        `ClientAuth.required(ca_pem)` or `.optional(ca_pem)`), over every
        protocol; handlers see them with `Request.client_certificate`.
        `reload_tls` replaces the certificate while the server runs."""
        var tls = _tls_config_new(cert_pem, key_pem, _alpn(config), client_auth)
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
        # The configurations are this call's until a server has them: a start
        # that fails (an address in use, a setting refused) frees them.
        try:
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
                tls_held=tls_held,
            )
            server._tls_free = _free_tls_config
            server._h3_tls = h3_tls
            server._tls_reload = _reload_tls_configs
            return server^
        except e:
            _free_tls_config(tls)
            _free_tls_config(h3_tls)
            raise e^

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
        var tls = _tls_config_new(cert_pem, key_pem, _alpn(config), client_auth)
        try:
            var server = HttpServer._start(
                app^, host, port, 1, config, transport_ops[TlsTransport](), tls, driven=True, client_cert=tls_client_certificate, tls_held=tls_held
            )
            server._tls_free = _free_tls_config
            server._tls_reload = _reload_tls_configs
            return server^
        except e:
            _free_tls_config(tls)
            raise e^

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
        h3_start: def(Int, Int, Int) thin -> None = _no_h3_start,
        h3_token_key: List[UInt8] = List[UInt8](),
        client_cert: def(Int) thin -> ClientCertificate = no_client_certificate,
        tls_held: def(Int) thin -> Int = no_tls_held,
    ) raises -> HttpServer:
        if config.max_connections > 0 and config.max_connections < workers:
            raise Error("max_connections is shared out between the workers, so it can't be fewer than them")
        if not config.h1 and not config.h2:
            raise Error("h1 is off and h2 is too: turning HTTP/1.1 off leaves HTTP/2, which must be on")
        # Several threaded workers on Linux: a listening socket each, with
        # SO_REUSEPORT, the first deciding the port (`_ServeArgs.own_fds`).
        # A Unix-domain socket is one, shared.
        var unix = unix_path(host)
        var own = CompilationTarget.is_linux() and workers > 1 and not driven and unix.byte_length() == 0
        var listener = SharedListener.bind(host, port, backlog=4096, reuse_port=config.reuse_port or own)
        # Room for the connections' descriptors now, before a worker exists to
        # wait for it (`reserve_descriptors`).
        _ = reserve_descriptors(
            Int32(listener.fd), config.max_connections + _FD_SPARE if config.max_connections > 0 else _FD_ROOM
        )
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
        a.unsafe_ptr()[].head_hook = _on_head[A]
        a.unsafe_ptr()[].wants_head = _wants_head[A]
        a.unsafe_ptr()[].client_cert = client_cert
        a.unsafe_ptr()[].tls_held = tls_held
        a.unsafe_ptr()[].own_fds = own_fds^
        if unix.byte_length() > 0 and getenv(LISTEN_FD_ENV).byte_length() == 0:
            a.unsafe_ptr()[].unix_path = String(unix)
        if h3_tls != 0:
            a.unsafe_ptr()[].h3_tls = h3_tls
            a.unsafe_ptr()[].h3_fds = _h3_sockets(host, listener.local_port(), workers)
            a.unsafe_ptr()[].h3_routed = workers == 1 or (
                len(a.unsafe_ptr()[].h3_fds) > 0 and route_by_connection_id(a.unsafe_ptr()[].h3_fds[0])
            )
            a.unsafe_ptr()[].h3_port = listener.local_port()
            a.unsafe_ptr()[].h3_start = h3_start
            a.unsafe_ptr()[].h3_token_key = h3_token_key.copy()
            a.unsafe_ptr()[].h3_token_log = TokenLog()
        if config.pin_workers and not driven:
            # A worker for each CPU the process may use: each on its own.
            var cpus = own_cpus()
            if len(cpus) == workers:
                a.unsafe_ptr()[].share = core_share_new(cpus)
        if config.balance_workers and workers > 1 and not driven and tls == 0:
            a.unsafe_ptr()[].balance = balance_new(workers)
        var args = Int(a^.unsafe_leak())
        var group = WorkerGroup.start_driven[_http_worker](args) if driven else WorkerGroup.start[_http_worker](workers, args)
        return HttpServer(listener, group^, args, app_addr, _free_app[A], tls)

    def port(self) -> Int:
        return self._port

    def stop(self):
        """Close every connection now (requests in progress are cancelled)."""
        self.group.stop()

    def shutdown(self, grace_ms: Int = -1):
        """Graceful shutdown: stop accepting, close idle connections, let
        requests in progress finish (each response closes its connection;
        HTTP/2 connections get a GOAWAY and finish their streams), and
        cancel whatever is still open `grace_ms` after this call: the
        server's `shutdown_grace_ms` (a setting, 10 s) unless a figure is
        given. A grace of 0 cancels at once what is in progress, and one
        longer than the clock counts is no deadline (`grace_deadline_ns`).
        Calling it again can bring that deadline forward, never push it
        back; `stop` cancels at once. Returns at once; `join` waits. Safe
        from any thread."""
        var a = _ArgsPtr(unsafe_from_address=self._args)
        var grace = grace_ms if grace_ms >= 0 else a[].config.shutdown_grace_ms
        var deadline = grace_deadline_ns(monotonic_ns(), grace)
        var current = a[].drain_deadline.load[ordering=Ordering.acquire]()
        while deadline < current:
            if a[].drain_deadline.compare_exchange(current, deadline):
                break
        self.group.drain()

    def core_sharing(self) -> Int:
        """Whether the workers share a core just now, as they do while the server
        is nearly idle and each has a CPU of its own (runtime/share.mojo): 1 or
        0, plus twice the times they have changed between the two; -1 if they
        aren't pinned."""
        var p = _ArgsPtr(unsafe_from_address=self._args)
        return core_share_state(p[].share) if p[].share != 0 else -1

    def stats(self) -> ServerStats:
        """Totals over every worker so far (safe from any thread while the
        server is alive; each counter is read on its own, so a snapshot
        taken under load may be off by the requests in flight)."""
        var p = _ArgsPtr(unsafe_from_address=self._args)
        var t = ServerStats(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var closed = 0
        for i in range(p[].workers):
            var st = _StatsPtr(unsafe_from_address=p[].stats).unsafe_offset(i)
            t.accepted += st[].accepted.load[ordering=Ordering.relaxed]()
            closed += st[].closed.load[ordering=Ordering.relaxed]()
            t.requests += st[].requests.load[ordering=Ordering.relaxed]()
            t.aborted += st[].aborted.load[ordering=Ordering.relaxed]()
            t.body_bytes += st[].body_bytes.load[ordering=Ordering.relaxed]()
            t.s1xx += st[].s1xx.load[ordering=Ordering.relaxed]()
            t.s2xx += st[].s2xx.load[ordering=Ordering.relaxed]()
            t.s3xx += st[].s3xx.load[ordering=Ordering.relaxed]()
            t.s4xx += st[].s4xx.load[ordering=Ordering.relaxed]()
            t.s5xx += st[].s5xx.load[ordering=Ordering.relaxed]()
            t.shed += st[].shed.load[ordering=Ordering.relaxed]()
            t.moved += st[].moved.load[ordering=Ordering.relaxed]()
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
        # Closing a socket can move the last socket into its place in a
        # reuseport group. Preserve connection ID routing until the last
        # worker has finished draining its connections.
        var p = _ArgsPtr(unsafe_from_address=self._args)
        for fd in p[].h3_fds:
            _ = sys_close(c_int(fd))
        p[].h3_fds.clear()
        return failures

    def __deinit__(deinit self):
        _ = self.join()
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
        dealloc(ThinAllocation(unsafe_owned_ptr=pools).unsafe_with_layout(Layout[_CtlPool](length=p[].workers)))
        var stats = _StatsPtr(unsafe_from_address=p[].stats)
        for i in range(p[].workers):
            stats.unsafe_offset(i).unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=stats).unsafe_with_layout(Layout[_Stats](length=p[].workers)))
        if p[].share != 0:
            core_share_free(p[].share)
        if p[].balance != 0:
            balance_free(p[].balance)
        p.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_ServeArgs].single()))
        self._app_free(self._app)
        if self._tls != 0:
            self._tls_free(self._tls)
        if self._h3_tls != 0:
            self._tls_free(self._h3_tls)

def _no_tls_free(addr: Int):
    pass

def _alpn(config: ServerConfig) -> StaticString:
    """What a TLS listener offers: h2 first where HTTP/2 is on, http/1.1
    unless it is off (`ServerConfig.h1`)."""
    if not config.h2:
        return HTTP11_ALPN
    return H2_ALPN if config.h1 else H2_ONLY_ALPN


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
    if addr == 0:
        return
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
    gracefully: requests in progress get up to `config.shutdown_grace_ms`
    to finish, 10 s unless set (see `HttpServer.start`,
    `HttpServer.shutdown`). A second signal stops it at once."""
    var server = HttpServer.start(app^, host, port, workers, config)
    print("mojo_http listening on", host, "port", server.port(), "with", workers, "worker(s)", flush=True)
    _stop_on_signal(server, config.shutdown_grace_ms)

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
    _stop_on_signal(server, config.shutdown_grace_ms)


def grace_deadline_ns(now_ns: Int, grace_ms: Int) -> Int:
    """When a grace of `grace_ms` that starts at `now_ns` ends, on the same
    clock. None, or less than none, ends now: nothing is waited for. One
    that the clock has no room for (nanoseconds in an Int: 146 years) never
    ends, which is what so large a figure was written to mean; the sum is
    not left to wrap into the past."""
    if grace_ms <= 0:
        return now_ns
    return deadline_after(now_ns, ms_to_ns(grace_ms))


def _stop_on_signal(mut server: HttpServer, grace_ms: Int):
    """`serve`'s ending: wait for a stop signal, drain, join."""
    var sig = server.wait_for_signal()
    print(String("mojo_http: signal ", sig, " - finishing requests in progress (", max(grace_ms, 0) // 1000, " s at most)"), flush=True)
    server.shutdown(grace_ms=grace_ms)
    _ = server.join()
    print("mojo_http: stopped", flush=True)
