# Dependency cleanup (mojo_http/api/api.mojo: Cleanup, AsyncCleanup, Ending,
# CleanupContext; handoffs 59-61): FastAPI's dependencies with `yield`.
# Cleanups in reverse order of resolution, once per cached dependency; the
# function scope before the response (uncommitted, so its error replaces
# it), the request scope after, or before a failing request's error
# response, which it may replace too (FastAPI's order); the ending each one
# sees (an
# HTTPException's, a validation's, another error's, a cleanup's, a client
# that left); a failed resolution not cleaned up, its resolved children
# still are; async cleanups awaited on their CleanupContext, under the
# phase deadline (a sleep, and an outbound call through http_app.outbound,
# whose own earlier deadline still wins), after the client has left, after
# an HTTP/2 stream reset (its neighbour unaffected), and cancelled by a
# shutdown's grace period; a response whose write blocks and then fails
# (the request phase waits for the write, HTTP/2 too); a stale copy of a
# context; and the lifetime rule.

from std.ffi import _Global
from std.os import abort
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.api import (
    Api,
    AsyncCleanup,
    AsyncRoute,
    Cleanup,
    CleanupContext,
    Depends,
    Ending,
    HTTPException,
    Query,
    Resolver,
    Route,
)
from http_app.outbound import Client as Outbound, ClientTlsConfig, OutboundRequest, OutboundResponse, TaskOutcome
from mojo_http.api.api import _lifetimes_ok
from mojo_http.h2.frame import (
    DATA,
    FLAG_END_HEADERS,
    FLAG_END_STREAM,
    GOAWAY,
    HEADERS,
    PREFACE,
    RST_STREAM,
    SETTINGS,
    WINDOW_UPDATE,
    append_frame_header,
    frame_length,
    frame_stream,
    frame_type,
)
from mojo_http.h2.hpack import HPACK_OK, HpackDecoder, HpackTables, encode_field
from mojo_http.http import Context, HttpServer, Request, ServerConfig
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.platform.socket import (
    SO_RCVBUF,
    SO_SNDBUF,
    SOL_SOCKET,
    SockAddrIn,
    SockAddrIn6,
    set_nonblocking,
    sys_accept,
    sys_bind,
    sys_close,
    sys_connect,
    sys_getsockname,
    sys_listen,
    sys_send,
    sys_setsockopt_int,
    sys_socket,
)
from mojo_http.runtime import Runtime, Status, now_ns, sleep_ms
from mojo_http.runtime.io import ERR_TIMED_OUT, URING_TX_SLACK

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


# ------------------------------------------------------------------ the log


struct Log(Movable):
    var lines: List[String]
    var saved: Int
    """A CleanupContext kept past its hook (its Context's two fields)."""
    var saved_g: Int
    var port: Int
    """The server's, for the outbound cleanups' calls to it."""

    def __init__(out self):
        self.lines = List[String]()
        self.saved = 0
        self.saved_g = 0
        self.port = 0


def _make_log() -> Log:
    return Log()


comptime LOG = _Global["mojo_http.test_cleanup.log", _make_log]


def log(var line: String):
    try:
        LOG.get_or_create_ptr()[].lines.append(line^)
    except:
        pass


def take_log() -> String:
    """The lines so far, joined by "|", then forgotten."""
    try:
        ref l = LOG.get_or_create_ptr()[]
        var out = String()
        for i in range(len(l.lines)):
            out += String("|" if i > 0 else "", l.lines[i])
        l.lines.clear()
        return out^
    except:
        return String()


def told(e: Ending) -> String:
    """An ending, shortly: ok, or failed with its status (c: cancelled), then
    committed or not."""
    var s = String("ok") if not e.failed else String("failed", e.status, "c" if e.cancelled else "")
    return String(s, "/", "committed" if e.committed else "open")


# ------------------------------------------------------------ dependencies


struct B(Cleanup, Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        log("b:setup")
        return "B"

    def cleanup(self, value: String, ending: Ending) raises:
        log(String("b:exit ", value, " ", told(ending)))


struct A(Cleanup, Resolver):
    comptime Out = String
    var b: Depends[B]

    def resolve(self) raises -> String:
        log("a:setup")
        return String("A", self.b.value)

    def cleanup(self, value: String, ending: Ending) raises:
        log(String("a:exit ", value, " ", told(ending)))


struct Translate(Cleanup, Resolver):
    """Turns another error into a 409 (at either scope)."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        log("t:setup")
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        log(String("t:exit ", told(ending)))
        if ending.failed and ending.status == 0:
            raise HTTPException(409, "translated")


struct AsyncTranslate(AsyncCleanup, Resolver):
    """Request scope: waits on its context, then turns another error into a
    409."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        log("at:setup")
        return 0

    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        var st = __await context.context().sleep_ms(10)
        log(String("at:exit ", "slept" if st == Status.OK else "cancelled", " ", told(ending)))
        if ending.failed and ending.status == 0:
            raise HTTPException(409, "translated late")


struct Overdue[raises_late: Bool](AsyncCleanup, Resolver):
    """Request scope: waits past its phase's deadline (cut short there),
    then raises an HTTPException, or returns."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        log("od:setup")
        return 0

    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        var st = __await context.context().sleep_ms(2000)
        log(String("od:exit ", "slept" if st == Status.OK else "cancelled", " ", told(ending)))
        comptime if Self.raises_late:
            raise HTTPException(409, "too late to replace it")


struct Commit(Cleanup, Resolver):
    """Function scope: a commit that fails after the handler succeeded."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        log(String("commit:exit ", told(ending)))
        if not ending.failed:
            raise HTTPException(409, "commit failed")


struct Refuse(Cleanup, Resolver):
    """Resolves after its child B, then raises: not cleaned up itself."""

    comptime Out = Int
    var b: Depends[B]

    def resolve(self) raises -> Int:
        raise HTTPException(403, "refused")

    def cleanup(self, value: Int, ending: Ending) raises:
        log("refuse:exit (never)")


struct Pool(AsyncCleanup, Resolver):
    """An async cleanup: waits on its context, then reports."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        log("pool:setup")
        return 7

    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        var st = __await context.context().sleep_ms(20)
        log(String("pool:exit ", "slept" if st == Status.OK else "cancelled", " deadline:", context.deadline_ns() > 0, " ", told(ending)))


struct Slow(AsyncCleanup, Resolver):
    """An async cleanup that waits 2 s on its context (cut short by the
    phase deadline, or a shutdown), and keeps it."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        return 0

    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        keep(context)
        var t0 = now_ns()
        var st = __await context.context().sleep_ms(2000)
        var ms = (now_ns() - t0) // 1_000_000
        log(String("slow:exit ", "slept" if st == Status.OK else "cancelled", " fast:", ms < 1000, " now-cancelled:", context.cancelled()))


struct Upstream[own_ms: Int](AsyncCleanup, Resolver):
    """An async cleanup calling the server's /hang over the outbound client,
    by a deadline of its own `own_ms` from now: the phase deadline cuts a
    later one short (cancelled); an earlier one still times out first."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        return 0

    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        # Built by a call that doesn't raise: a raising one's result, live
        # across the wait, doesn't build (the envelope's rule 12).
        var c = context.context()
        var call = hang_call(c)
        var t0 = now_ns()
        var result = __await call.client.request(c, call.request, t0 + Self.own_ms * 1_000_000)
        var ms = (now_ns() - t0) // 1_000_000
        log(String("upstream:", outcome(result), " fast:", ms < 1000))


struct HangCall(Movable):
    var client: Outbound
    var request: OutboundRequest

    def __init__(out self, client: Outbound, var request: OutboundRequest):
        self.client = client
        self.request = request^


@no_inline
def hang_call(c: Context) -> HangCall:
    """A client on this worker and a request for the server's /hang."""
    try:
        var url = String("http://127.0.0.1:", LOG.get_or_create_ptr()[].port, "/hang")
        return HangCall(Outbound(c, ClientTlsConfig()), OutboundRequest(url))
    except e:
        abort(String("hang_call: ", e))


@no_inline
def outcome(result: TaskOutcome[OutboundResponse]) -> String:
    if result.is_success():
        return "ok"
    if result.kind == TaskOutcome[OutboundResponse].CANCELLED:
        return "cancelled"
    return "timed-out" if result.error.code == ERR_TIMED_OUT else String("failed", result.error.code)


struct Stale(Cleanup, Resolver):
    """Looks at the context a previous request's cleanup kept."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        log(String("stale:cancelled:", kept_cancelled()))


@no_inline
def keep(context: CleanupContext):
    try:
        ref l = LOG.get_or_create_ptr()[]
        var c = context.context()
        l.saved = c._h
        l.saved_g = c._g
    except:
        pass


@no_inline
def kept_cancelled() -> Bool:
    from mojo_http.http import Context

    try:
        ref l = LOG.get_or_create_ptr()[]
        return CleanupContext(Context(l.saved, l.saved_g)).cancelled()
    except:
        return False


# ------------------------------------------------------------------ routes


@fieldwise_init
struct Out(Copyable):
    var text: String


struct Ok(Route):
    comptime Out = Out
    var a: Depends[A]
    var b: Depends[B]

    def handle(self) raises -> Out:
        log("handler")
        return Out(String(self.a.value, self.b.value))


struct Scopes(Route):
    """The same dependency at both scopes: two resolutions."""

    comptime Out = Out
    var early: Depends[B, scope="function"]
    var late: Depends[B]

    def handle(self) raises -> Out:
        log("handler")
        return Out("scopes")


struct Teapot(Route):
    comptime Out = Out
    var a: Depends[A]

    def handle(self) raises -> Out:
        log("handler")
        raise HTTPException(418, "teapot")


struct Boom(Route):
    comptime Out = Out
    var b: Depends[B]
    var t: Depends[Translate, scope="function"]

    def handle(self) raises -> Out:
        log("handler")
        raise Error("boom")


struct BoomLate(Route):
    comptime Out = Out
    var t: Depends[Translate]

    def handle(self) raises -> Out:
        log("handler")
        raise Error("boom")


struct BoomAsync(Route):
    comptime Out = Out
    var t: Depends[AsyncTranslate]

    def handle(self) raises -> Out:
        log("handler")
        raise Error("boom")


struct TeapotOverdue[raises_late: Bool](Route):
    comptime Out = Out
    var o: Depends[Overdue[Self.raises_late]]

    def handle(self) raises -> Out:
        raise HTTPException(418, "teapot")


struct Committed(Route):
    comptime Out = Out
    var c: Depends[Commit, scope="function"]

    def handle(self) raises -> Out:
        log("handler")
        return Out("ok")


struct Invalid(Route):
    """Its own query input fails after its dependency resolved."""

    comptime Out = Out
    var b: Depends[B]
    var n: Query[Int]

    def handle(self) raises -> Out:
        return Out("never")


struct SetupFails(Route):
    comptime Out = Out
    var r: Depends[Refuse]

    def handle(self) raises -> Out:
        return Out("never")


struct Pooled(Route):
    comptime Out = Out
    var p: Depends[Pool]

    def handle(self) raises -> Out:
        log("handler")
        return Out("pooled")


struct PooledEarly(Route):
    """A function-scope async cleanup: the route is served async."""

    comptime Out = Out
    var p: Depends[Pool, scope="function"]

    def handle(self) raises -> Out:
        log("handler")
        return Out("early")


struct Leaving(AsyncRoute):
    """A handler the client leaves; its request-scope cleanup still runs."""

    comptime Out = Out
    var p: Depends[Pool]

    __async def handle(self) raises -> Out:
        _ = __await sleep_ms(500)
        return Out("late")


struct Slowly(Route):
    comptime Out = Out
    var s: Depends[Slow]

    def handle(self) raises -> Out:
        return Out("slowly")


struct Hang(AsyncRoute):
    """An upstream that doesn't answer for 2 s (or until its client leaves)."""

    comptime Out = Out
    var req: Request

    __async def handle(self) raises -> Out:
        _ = __await self.req.context().sleep_ms(2000)
        return Out("hung")


struct CallsUp[own_ms: Int](Route):
    comptime Out = Out
    var u: Depends[Upstream[Self.own_ms]]

    def handle(self) raises -> Out:
        return Out("called")


struct Big(Route):
    """`n` bytes of text, after its request-scope dependency B."""

    comptime Out = Out
    var b: Depends[B]
    var n: Query[Int]

    def handle(self) raises -> Out:
        log("handler")
        return Out(xs(self.n.value))


@no_inline
def xs(n: Int) -> String:
    var out = String(capacity_bytes=n)
    for _ in range(n):
        out += "x"
    return out^


struct LooksBack(Route):
    comptime Out = Out
    var s: Depends[Stale]

    def handle(self) raises -> Out:
        return Out("looked")


struct Inverted(Route):
    """A request-scope cleanup over a function-scope one: refused."""

    comptime Out = Out
    var a: Depends[Wraps]

    def handle(self) raises -> Out:
        return Out("never")


struct Wraps(Cleanup, Resolver):
    comptime Out = Int
    var b: Depends[B, scope="function"]

    def resolve(self) raises -> Int:
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        pass


def start(timeout_ms: Int = 10000, h2: Bool = False) raises -> HttpServer:
    var api = Api(title="Cleanup")
    api.cleanup_timeout_ms = timeout_ms
    api.get[Ok]("/ok")
    api.get[Scopes]("/scopes")
    api.get[Teapot]("/teapot")
    api.get[Boom]("/boom")
    api.get[BoomLate]("/boom-late")
    api.get[BoomAsync]("/boom-async")
    api.get[Committed]("/commit")
    api.get[Invalid]("/invalid")
    api.get[SetupFails]("/setup-fails")
    api.get[Pooled]("/pooled")
    api.get[PooledEarly]("/pooled-early")
    api.get[Leaving]("/leaving")
    api.get[Slowly]("/slowly")
    api.get[LooksBack]("/looks-back")
    api.get[Hang]("/hang")
    api.get[Big]("/big")
    api.get[TeapotOverdue[True]]("/overdue-raises")
    api.get[TeapotOverdue[False]]("/overdue-returns")
    api.get[CallsUp[5000]]("/calls-up-late")
    api.get[CallsUp[30]]("/calls-up-early")
    var config = ServerConfig.default()
    config.h2 = h2
    return HttpServer.start(api^, "127.0.0.1", 0, workers=1, config=config)


# ------------------------------------------------------------------ client


@no_inline
def alloc_buf() -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[ByteBuf](1)
    p.unsafe_write(ByteBuf(8192))
    return Int(p)


@no_inline
def buf_room(addr: Int, n: Int) -> Int:
    var b = BufPtr(unsafe_from_address=addr)
    b[].reserve(n)
    return b[].write_ptr()


@no_inline
def buf_writable(addr: Int) -> Int:
    return BufPtr(unsafe_from_address=addr)[].writable()


@no_inline
def buf_commit(addr: Int, n: Int):
    BufPtr(unsafe_from_address=addr)[].commit(n)


@no_inline
def buf_ptr(addr: Int) -> Int:
    return BufPtr(unsafe_from_address=addr)[].read_ptr()


@no_inline
def buf_len(addr: Int) -> Int:
    return BufPtr(unsafe_from_address=addr)[].readable()


@no_inline
def free_buf(addr: Int):
    var p = BufPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    p.unsafe_free()


@no_inline
def take_buf(addr: Int) -> String:
    var p = BufPtr(unsafe_from_address=addr)
    var s = p[].to_string()
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return s


__async def exchange(port: Int, p: Int, n: Int) -> String:
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(p, n)
    var buf = alloc_buf()
    var deadline = now_ns() + 5_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


__async def leave(port: Int, p: Int, n: Int) -> Int:
    """Send the request, then close after 100 ms without reading."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return 1
    _ = __await c.stream.write_all(p, n)
    _ = __await sleep_ms(100)
    c.stream.close()
    return 0


def get(port: Int, path: StringSpan) -> String:
    var req = String("GET ", path, " HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var rt = Runtime()
    var s = rt.block_on(exchange(port, Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    return s


def finish(mut server: HttpServer, grace_ms: Int = 5000):
    """A graceful shutdown: it waits for the cleanups still running."""
    server.shutdown(grace_ms=grace_ms)
    _ = server.join()


def body(resp: String) -> String:
    var at = resp.find("\r\n\r\n")
    return String(resp[byte = at + 4 :]) if at >= 0 else resp


# ------------------------------------------------------------------- tests


def test_order_and_caching() raises:
    _ = take_log()
    var server = start()
    var r = get(server.port(), "/ok")
    finish(server)
    assert_equal(body(r), '{"text":"ABB"}')
    # B once (A's and the route's use cached), A's cleanup before B's, both
    # after the response.
    assert_equal(take_log(), "b:setup|a:setup|handler|a:exit AB ok/committed|b:exit B ok/committed")


def test_two_scopes_two_resolutions() raises:
    _ = take_log()
    var server = start()
    _ = get(server.port(), "/scopes")
    finish(server)
    assert_equal(take_log(), "b:setup|b:setup|handler|b:exit B ok/open|b:exit B ok/committed")


def test_errors_seen_and_translated() raises:
    _ = take_log()
    var server = start()
    var p = server.port()
    var teapot = get(p, "/teapot")
    var t1 = take_log()
    var boom = get(p, "/boom")
    finish(server)
    var t2 = take_log()
    assert_true(teapot.startswith("HTTP/1.1 418 ") and body(teapot) == '{"detail":"teapot"}', teapot)
    # A failing request's request-scope cleanups run before its response.
    assert_equal(t1.split("|")[3], "a:exit AB failed418/open")
    # Translate (function scope) sees the 500's error and replaces it; B
    # (request scope) sees the 409.
    assert_true(boom.startswith("HTTP/1.1 409 ") and body(boom) == '{"detail":"translated"}', boom)
    assert_equal(t2, "b:setup|t:setup|handler|t:exit failed0/open|b:exit B failed409/open")


def test_request_scope_translating() raises:
    """FastAPI's dependency with `yield` that turns an error into an
    HTTPException, at the default scope: a sync one, and an async one that
    waits first."""
    _ = take_log()
    var server = start()
    var p = server.port()
    var sync = get(p, "/boom-late")
    var t1 = take_log()
    var async_ = get(p, "/boom-async")
    finish(server)
    assert_true(sync.startswith("HTTP/1.1 409 ") and body(sync) == '{"detail":"translated"}', sync)
    assert_equal(t1, "t:setup|handler|t:exit failed0/open")
    assert_true(async_.startswith("HTTP/1.1 409 ") and body(async_) == '{"detail":"translated late"}', async_)
    assert_equal(take_log(), "at:setup|handler|at:exit slept failed0/open")


def test_a_commit_failing_after_success() raises:
    _ = take_log()
    var server = start()
    var r = get(server.port(), "/commit")
    finish(server)
    assert_true(r.startswith("HTTP/1.1 409 ") and body(r) == '{"detail":"commit failed"}', r)
    assert_equal(take_log(), "handler|commit:exit ok/open")


def test_validation_after_setup() raises:
    _ = take_log()
    var server = start()
    var r = get(server.port(), "/invalid")
    finish(server)
    assert_true(r.startswith("HTTP/1.1 422 "), r)
    assert_equal(take_log(), "b:setup|b:exit B failed422/open")


def test_failed_setup_not_cleaned_up() raises:
    _ = take_log()
    var server = start()
    var r = get(server.port(), "/setup-fails")
    finish(server)
    assert_true(r.startswith("HTTP/1.1 403 "), r)
    assert_equal(take_log(), "b:setup|b:exit B failed403/open")


def test_async_cleanups() raises:
    _ = take_log()
    var server = start()
    var p = server.port()
    # Function scope first: its cleanup ends before its response does, so
    # the log's order is fixed (a request-scope one may still be running
    # when the next request starts).
    var early = get(p, "/pooled-early")
    var late = get(p, "/pooled")
    finish(server)
    assert_equal(body(early), '{"text":"early"}')
    assert_equal(body(late), '{"text":"pooled"}')
    # Function scope: the request's own context, no deadline; request scope:
    # the phase's.
    assert_equal(take_log(), "pool:setup|handler|pool:exit slept deadline:False ok/open|pool:setup|handler|pool:exit slept deadline:True ok/committed")


def test_cleanup_after_the_client_left() raises:
    _ = take_log()
    var server = start()
    var req = String("GET /leaving HTTP/1.1\r\nHost: t\r\n\r\n")
    var rt = Runtime()
    _ = rt.block_on(leave(server.port(), Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    finish(server)
    # The handler was cancelled; the request-scope cleanup still waited on its
    # own context, which the departure doesn't cancel.
    assert_equal(take_log(), "pool:setup|pool:exit slept deadline:True failed0c/open")


def test_phase_deadline_and_stale_copies() raises:
    _ = take_log()
    var server = start(timeout_ms=100)
    var p = server.port()
    _ = get(p, "/slowly")
    var waited = 0
    var rt = Runtime()
    while waited < 3000:
        if "slow:exit" in take_log_peek():
            break
        _ = rt.block_on(pause())
        waited += 20
    _ = get(p, "/looks-back")
    finish(server)
    assert_equal(take_log(), "slow:exit cancelled fast:True now-cancelled:True|stale:cancelled:True")


def test_outbound_under_the_phase_deadline() raises:
    _ = take_log()
    var server = start(timeout_ms=100)
    var p = server.port()
    set_port(p)
    _ = get(p, "/calls-up-late")
    wait_for("upstream:")
    _ = get(p, "/calls-up-early")
    wait_for("|upstream:")
    finish(server)
    # Its own 5 s deadline capped by the phase's 100 ms: cancelled; its own
    # 30 ms one first: timed out.
    assert_equal(take_log(), "upstream:cancelled fast:True|upstream:timed-out fast:True")


def set_port(port: Int):
    try:
        LOG.get_or_create_ptr()[].port = port
    except:
        pass


def wait_for(text: StringSpan):
    """Up to 3 s for `text` in the log (a request-scope cleanup still
    running after its response)."""
    var rt = Runtime()
    var waited = 0
    while waited < 3000 and text not in take_log_peek():
        _ = rt.block_on(pause())
        waited += 20


def test_h2_reset_stream() raises:
    """Over HTTP/2, stream 1 (/leaving, a request-scope async cleanup) is
    reset while its handler waits; stream 3 (/ok) beside it is answered.
    The reset stream's cleanup still runs, on its own context, seeing the
    cancellation; stream 3's run as usual."""
    _ = take_log()
    var server = start(h2=True)
    var t = HpackTables()
    var first = alloc_buf()
    var b = BufPtr(unsafe_from_address=first)
    b[].append(Int(PREFACE.ptr()), 24)
    append_frame_header(b[], 0, SETTINGS, 0, 0)
    h2_get(b[], t, 1, "/leaving")
    h2_get(b[], t, 3, "/ok")
    var second = alloc_buf()
    var c = BufPtr(unsafe_from_address=second)
    append_frame_header(c[], 4, RST_STREAM, 0, 1)
    for x in [0, 0, 0, 8]:  # CANCEL
        c[].append_byte(UInt8(x))
    append_frame_header(c[], 8, GOAWAY, 0, 0)
    for _ in range(8):
        c[].append_byte(0)  # last stream 0, NO_ERROR
    var rt = Runtime()
    var out = rt.block_on(h2_reset_exchange(server.port(), first, second))
    finish(server)
    var s3 = h2_reply(out, 3)
    var s1 = h2_reply(out, 1)
    free_buf(first)
    free_buf(second)
    free_buf(out)
    assert_equal(s3, '200 {"text":"ABB"}')
    assert_equal(s1, "")
    var pool = String()
    var rest = String()
    for line in take_log().split("|"):
        if line.startswith("pool:"):
            pool += String("|" if pool else "", line)
        else:
            rest += String("|" if rest else "", line)
    assert_equal(pool, "pool:setup|pool:exit slept deadline:True failed0c/open")
    assert_equal(rest, "b:setup|a:setup|handler|a:exit AB ok/committed|b:exit B ok/committed")


def h2_get(mut b: ByteBuf, t: HpackTables, sid: Int, path: StringSpan):
    """A GET's HEADERS frame, ending the stream."""
    var block = ByteBuf(256)
    for f in [(":method", "GET"), (":scheme", "http"), (":authority", "t"), (":path", String(path))]:
        encode_field(block, t, Int(f[0].unsafe_ptr()), f[0].byte_length(), Int(f[1].unsafe_ptr()), f[1].byte_length())
    append_frame_header(b, block.readable(), HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, sid)
    b.append(block.read_ptr(), block.readable())
    _ = block^


__async def h2_reset_exchange(port: Int, first: Int, second: Int) -> Int:
    """Send buffer `first`, and 100 ms later buffer `second`; then read until
    the server closes (or 3 s): a buffer of what came back."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    var out = alloc_buf()
    if not c.ok():
        return out
    _ = __await c.stream.write_all(buf_ptr(first), buf_len(first))
    _ = __await sleep_ms(100)
    _ = __await c.stream.write_all(buf_ptr(second), buf_len(second))
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(out, 16384)
        var r = __await c.stream.read_until(w, buf_writable(out), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return out
        buf_commit(out, r.n)


def h2_reply(addr: Int, sid: Int) raises -> String:
    """Stream `sid`'s response in what the server sent: its status and body,
    "reset" if it reset the stream, or ""."""
    var t = HpackTables()
    var d = HpackDecoder()
    var status = String()
    var body = String()
    var reset = False
    var p = buf_ptr(addr)
    var end = p + buf_len(addr)
    while end - p >= 9:
        var n = frame_length(p)
        var kind = frame_type(p)
        if kind == HEADERS:
            var out = ByteBuf(256)
            var fields = List[Int]()
            assert_equal(d.decode(t, p + 9, n, out, fields, 1 << 20), HPACK_OK)
            if frame_stream(p) == sid:
                for k in range(len(fields) // 4):
                    if bytes_text(out.ptr() + fields[4 * k], fields[4 * k + 1]) == ":status":
                        status = bytes_text(out.ptr() + fields[4 * k + 2], fields[4 * k + 3])
            _ = out^
        if frame_stream(p) == sid:
            if kind == DATA:
                body += bytes_text(p + 9, n)
            if kind == RST_STREAM:
                reset = True
        p += 9 + n
    if reset:
        return "reset"
    return String(status, " ", body) if status else String()


def bytes_text(p: Int, n: Int) -> String:
    var out = String()
    var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
    for i in range(n):
        out += chr(Int(q[unsafe_offset=i]))
    return out^


def test_blocked_write_then_close() raises:
    """HTTP/1.1: a 4 MB response to a client that never reads, then closes.
    The request phase waits for the write, so B sees it fail."""
    _ = take_log()
    var server = start()
    var req = alloc_buf()
    var b = BufPtr(unsafe_from_address=req)
    b[].append_str("GET /big?n=4000000 HTTP/1.1\r\nHost: t\r\n\r\n")
    blocked_reader(server.port(), req)
    free_buf(req)
    wait_for("b:exit")
    finish(server)
    assert_equal(take_log(), "b:setup|handler|b:exit B failed0c/committed")


def test_pipelined() raises:
    """Two pipelined requests with cleanups (their responses aren't
    coalesced: each request ends once its response is written): both are
    answered, and each one's cleanups run in turn."""
    _ = take_log()
    var server = start()
    var req = String("GET /ok HTTP/1.1\r\nHost: t\r\n\r\nGET /ok HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var rt = Runtime()
    var resp = rt.block_on(exchange(server.port(), Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    finish(server)
    assert_equal(resp.count('{"text":"ABB"}'), 2, resp)
    var one = "b:setup|a:setup|handler|a:exit AB ok/committed|b:exit B ok/committed"
    assert_equal(take_log(), String(one, "|", one))


def test_h2_unflushed_then_close() raises:
    """HTTP/2: a response 32 KB longer than a loopback socket takes before
    blocking (give or take a segment), to a client that never reads and
    then closes. The connection queues DATA up to 64 KiB (`_COALESCE`), so
    END_STREAM is queued while the socket is full. The request ends once
    its last frame is written: here, never, so B sees the write fail. The
    server's listener gets the measurement's SNDBUF, which its accepted
    sockets inherit: autotuned, the send buffer grew during the connection,
    under load past the margin, and the whole response was written."""
    # Plus, with room to spare, what io_uring's write-behind holds beyond
    # the socket (Linux, by default: the send in flight and the queue, with
    # HTTP/2's own 64 KiB on top); more than everything takes either way.
    var n = socket_capacity() + 32 * 1024 + 4 * URING_TX_SLACK
    _ = take_log()
    var server = start(h2=True)
    _ = sys_setsockopt_int(Int32(server.listener.fd), SOL_SOCKET, SO_SNDBUF, SNDBUF)
    var t = HpackTables()
    var req = alloc_buf()
    var b = BufPtr(unsafe_from_address=req)
    b[].append(Int(PREFACE.ptr()), 24)
    append_frame_header(b[], 6, SETTINGS, 0, 0)
    for x in [0, 4, 0x7F, 0xFF, 0xFF, 0xFF]:  # INITIAL_WINDOW_SIZE 2^31-1
        b[].append_byte(UInt8(x))
    append_frame_header(b[], 4, WINDOW_UPDATE, 0, 0)
    var more = 0x7FFFFFFF - 65535
    for shift in [24, 16, 8, 0]:
        b[].append_byte(UInt8((more >> shift) & 0xFF))
    h2_get(b[], t, 1, String("/big?n=", n))
    blocked_reader(server.port(), req)
    free_buf(req)
    wait_for("b:exit")
    finish(server)
    assert_equal(take_log(), "b:setup|handler|b:exit B failed0c/committed")


comptime SNDBUF = 64 * 1024
"""The send buffer of test_h2_unflushed_then_close's sockets. Explicit, it
isn't autotuned (macOS, Linux)."""


def socket_capacity() raises -> Int:
    """How many bytes a loopback TCP socket accepts, nonblocking, before it
    blocks, with a peer whose receive buffer is 4 KB and never read: on
    macOS about 390 KB, give or take a segment (SNDBUF rounded up to 80 KB,
    the peer's receive buffer raised to 320 KB on connect), on Linux about
    90 KB. SNDBUF is set on the listening socket after listen(), as on the
    server's: macOS rounds it differently before. Sends until 200 ms pass
    without progress."""
    from std.time import sleep

    var l = sys_socket()
    if sys_bind(l, SockAddrIn.ipv4(0x7F000001, 0)) != 0 or sys_listen(l, 1) != 0:
        raise Error("listen failed")
    _ = sys_setsockopt_int(l, SOL_SOCKET, SO_SNDBUF, SNDBUF)
    var c = sys_socket()
    _ = sys_setsockopt_int(c, SOL_SOCKET, SO_RCVBUF, 4096)
    if sys_connect(c, SockAddrIn.ipv4(0x7F000001, sys_getsockname(l).port())) != 0:
        raise Error("connect failed")
    var peer = SockAddrIn6(0, 0, 0, 0, 0, 0)
    var s = sys_accept(l, peer)
    _ = set_nonblocking(s)
    var chunk = List[UInt8](length=65536, fill=120)
    var total = 0
    var idle = 0
    while idle < 20:
        var k = sys_send(s, Int(chunk.unsafe_ptr()), len(chunk))
        if k > 0:
            total += k
            idle = 0
        else:
            idle += 1
            sleep(0.01)
    _ = chunk^
    _ = sys_close(s)
    _ = sys_close(c)
    _ = sys_close(l)
    return total


def blocked_reader(port: Int, req: Int) raises:
    """Connect with a 4 KB receive buffer, send buffer `req`'s bytes, never
    read, and close 300 ms later: the server's write of a large response
    blocks, then fails."""
    from std.time import sleep

    var fd = sys_socket()
    _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_RCVBUF, 4096)
    if sys_connect(fd, SockAddrIn.ipv4(0x7F000001, port)) != 0:
        _ = sys_close(fd)
        raise Error("connect failed")
    var sent = 0
    while sent < buf_len(req):
        var k = sys_send(fd, buf_ptr(req) + sent, buf_len(req) - sent)
        if k <= 0:
            break
        sent += k
    sleep(0.3)
    _ = sys_close(fd)


def test_after_the_phase_deadline() raises:
    """A failing request's request-scope cleanup that waits past its phase's
    deadline: if it then raises, nothing replaces the pending error, and the
    response is abandoned (the connection closes); if it returns, the error
    goes out (board Q6)."""
    _ = take_log()
    var server = start(timeout_ms=100)
    var p = server.port()
    var raised = get(p, "/overdue-raises")
    var t1 = take_log()
    var returned = get(p, "/overdue-returns")
    finish(server)
    assert_equal(raised, "")
    assert_equal(t1, "od:setup|od:exit cancelled failed418/open")
    assert_true(returned.startswith("HTTP/1.1 418 ") and body(returned) == '{"detail":"teapot"}', returned)
    assert_equal(take_log(), "od:setup|od:exit cancelled failed418/open")


def test_after_the_phase_deadline_h2() raises:
    """The same over HTTP/2: the abandoned response's stream is reset."""
    _ = take_log()
    var server = start(timeout_ms=100, h2=True)
    var t = HpackTables()
    var first = alloc_buf()
    var b = BufPtr(unsafe_from_address=first)
    b[].append(Int(PREFACE.ptr()), 24)
    append_frame_header(b[], 0, SETTINGS, 0, 0)
    h2_get(b[], t, 1, "/overdue-raises")
    var second = alloc_buf()
    var c = BufPtr(unsafe_from_address=second)
    append_frame_header(c[], 8, GOAWAY, 0, 0)
    for _ in range(8):
        c[].append_byte(0)
    var rt = Runtime()
    var out = rt.block_on(h2_reset_exchange(server.port(), first, second))
    finish(server)
    var s1 = h2_reply(out, 1)
    free_buf(first)
    free_buf(second)
    free_buf(out)
    assert_equal(s1, "reset")
    assert_equal(take_log(), "od:setup|od:exit cancelled failed418/open")


def test_shutdown_cancels_a_cleanup() raises:
    _ = take_log()
    var server = start()
    _ = get(server.port(), "/slowly")
    finish(server, grace_ms=100)
    assert_equal(take_log(), "slow:exit cancelled fast:True now-cancelled:True")


def test_lifetime_rule() raises:
    assert_false(_lifetimes_ok[Inverted, False]())
    assert_true(_lifetimes_ok[Ok, False]())
    assert_true(_lifetimes_ok[Scopes, False]())


def take_log_peek() -> String:
    try:
        ref l = LOG.get_or_create_ptr()[]
        var out = String()
        for i in range(len(l.lines)):
            out += String("|" if i > 0 else "", l.lines[i])
        return out^
    except:
        return String()


__async def pause() -> Int:
    _ = __await sleep_ms(20)
    return 0


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
