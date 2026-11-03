# Dependency overrides (mojo_http/api/api.mojo: `Api.override[T, U]`,
# `clear_overrides`; handoffs 59-60): FastAPI's `app.dependency_overrides`.
# Every use of the original resolves the replacement, once per request,
# cached as the original; the replacement's own inputs are read and
# checked, under its own locations; the document still describes the
# original; an async replacement in a route served synchronously makes it
# served async, and a synchronous one replaces an async original; a use is
# looked up once (a replacement isn't replaced again, but its own
# dependencies are looked up); a replacement's cleanup runs; a replacement
# with a JSON body or a form makes the route read it (embedding the body
# beside the route's own, serving a form's route async); scope
# sensitivity comes from the effective graph (a scope-blind dependency
# replaced by one reading SecurityScopes resolves once per scopes asked
# for: ["read","write"], where FastAPI answers ["read","read"]); and the
# checks of the effective graph: no cycle, no request-scope cleanup over a
# function-scope one.

from std.ffi import _Global
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import (
    Api,
    AsyncResolver,
    Body,
    Cleanup,
    Depends,
    Ending,
    Form,
    Header,
    Query,
    Resolver,
    Route,
    Security,
    SecurityScopes,
)
from mojo_http.http import HttpServer
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


# ------------------------------------------------------------------ the log


struct Log(Movable):
    var lines: List[String]

    def __init__(out self):
        self.lines = List[String]()


def _make_log() -> Log:
    return Log()


comptime LOG = _Global["mojo_http.test_overrides.log", _make_log]


def log(var line: String):
    try:
        LOG.get_or_create_ptr()[].lines.append(line^)
    except:
        pass


def take_log() -> String:
    try:
        ref l = LOG.get_or_create_ptr()[]
        var out = String()
        for i in range(len(l.lines)):
            out += String("|" if i > 0 else "", l.lines[i])
        l.lines.clear()
        return out^
    except:
        return String()


# ------------------------------------------------------------ dependencies


struct NeedsHeader(Resolver):
    """The original: an X-Token header."""

    comptime Out = String
    var x_token: Header[String]

    def resolve(self) raises -> String:
        log("needs:setup")
        return self.x_token.value.copy()


struct FromQuery(Resolver):
    """A replacement: a `user` query parameter instead."""

    comptime Out = String
    var user: Query[String]

    def resolve(self) raises -> String:
        log("query:setup")
        return String("q:", self.user.value)


struct Constant(Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        log("constant:setup")
        return "constant"


struct Waiting(AsyncResolver):
    """An async replacement for a synchronous original."""

    comptime Out = String

    __async def resolve(self) raises -> String:
        _ = __await sleep_ms(5)
        log("waiting:setup")
        return "waited"


struct Wrapper(Resolver):
    """Uses the original inside another dependency."""

    comptime Out = String
    var inner: Depends[NeedsHeader]

    def resolve(self) raises -> String:
        return String("w(", self.inner.value, ")")


struct WrapAgain(Resolver):
    """A replacement for Wrapper that uses the original too: its use is
    looked up in turn."""

    comptime Out = String
    var inner: Depends[NeedsHeader]

    def resolve(self) raises -> String:
        return String("w2(", self.inner.value, ")")


struct Slowly(AsyncResolver):
    """An async original."""

    comptime Out = String

    __async def resolve(self) raises -> String:
        _ = __await sleep_ms(5)
        return "slow"


struct Fake(Cleanup, Resolver):
    """A replacement with a cleanup."""

    comptime Out = String

    def resolve(self) raises -> String:
        log("fake:setup")
        return "fake"

    def cleanup(self, value: String, ending: Ending) raises:
        log(String("fake:exit ", "failed" if ending.failed else "ok"))


struct LoopsBack(Resolver):
    """A replacement for NeedsHeader whose tree uses NeedsHeader: a cycle."""

    comptime Out = String
    var inner: Depends[NeedsHeader]

    def resolve(self) raises -> String:
        return self.inner.value.copy()


struct Held(Cleanup, Resolver):
    """A request-scope cleanup over a function-scope use of NeedsHeader."""

    comptime Out = String
    var inner: Depends[NeedsHeader, scope="function"]

    def resolve(self) raises -> String:
        return self.inner.value.copy()

    def cleanup(self, value: String, ending: Ending) raises:
        pass


@fieldwise_init
struct Item(Copyable):
    var name: String


struct WithBody(Resolver):
    """A replacement that reads a JSON body."""

    comptime Out = String
    var item: Body[Item]

    def resolve(self) raises -> String:
        return String("body:", self.item.value.name)


struct WithForm(Resolver):
    """A replacement that reads a form."""

    comptime Out = String
    var username: Form[String]

    def resolve(self) raises -> String:
        return String("form:", self.username.value)


struct Blind(Resolver):
    """Scope-blind: one resolution per request, whatever the scopes."""

    comptime Out = String

    def resolve(self) raises -> String:
        return "blind"


struct ReadsScopes(Resolver):
    """Blind's replacement: reads the scopes asked for above it."""

    comptime Out = String
    var scopes: SecurityScopes

    def resolve(self) raises -> String:
        log(String("reads:", self.scopes.scope_str))
        return self.scopes.scope_str.copy()


struct Reader(Resolver):
    comptime Out = String
    var n: Depends[Blind]

    def resolve(self) raises -> String:
        return self.n.value.copy()


struct Writer(Resolver):
    comptime Out = String
    var n: Depends[Blind]

    def resolve(self) raises -> String:
        return self.n.value.copy()


# ------------------------------------------------------------------ routes


@fieldwise_init
struct Out(Copyable):
    var text: String


struct Who(Route):
    comptime Out = Out
    var a: Depends[NeedsHeader]
    var b: Depends[Wrapper]

    def handle(self) raises -> Out:
        log("handler")
        return Out(String(self.a.value, "|", self.b.value))


struct Slow(Route):
    comptime Out = Out
    var s: Depends[Slowly]

    def handle(self) raises -> Out:
        return Out(self.s.value.copy())


struct Posted(Route):
    """No body of its own, declared: Constant has none."""

    comptime Out = Out
    var c: Depends[Constant]

    def handle(self) raises -> Out:
        return Out(self.c.value.copy())


struct PostedWith(Route):
    """A body of its own beside Constant's use."""

    comptime Out = Out
    var c: Depends[Constant]
    var note: Body[Item]

    def handle(self) raises -> Out:
        return Out(String(self.c.value, "+", self.note.value.name))


struct Holding(Route):
    comptime Out = Out
    var h: Depends[Held]

    def handle(self) raises -> Out:
        return Out(self.h.value.copy())


struct Scoped(Route):
    comptime Out = Out
    var r: Security[Reader, "read"]
    var w: Security[Writer, "write"]

    def handle(self) raises -> Out:
        return Out(String(self.r.value, ",", self.w.value))


def routes() -> Api[]:
    var api = Api(title="Overrides")
    api.get[Who]("/who")
    api.get[Slow]("/slow")
    api.get[Scoped]("/scoped")
    api.post[Posted]("/posted")
    api.post[PostedWith]("/posted-with")
    return api^


def serve(var api: Api[]) raises -> HttpServer:
    return HttpServer.start(api^, "127.0.0.1", 0, workers=1)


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


def get(port: Int, target: StringSpan, headers: StringSpan = "") -> String:
    var req = String("GET ", target, " HTTP/1.1\r\nHost: t\r\n", headers, "Connection: close\r\n\r\n")
    var rt = Runtime()
    var s = rt.block_on(exchange(port, Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    return s


def finish(mut server: HttpServer):
    server.shutdown(grace_ms=5000)
    _ = server.join()


def body(resp: String) -> String:
    var at = resp.find("\r\n\r\n")
    return String(resp[byte = at + 4 :]) if at >= 0 else resp


def status(resp: String) -> String:
    return String(resp[byte = 9:12]) if resp.byte_length() >= 12 else resp


# ------------------------------------------------------------------- tests


def test_declared_graph() raises:
    _ = take_log()
    var server = serve(routes())
    var r = get(server.port(), "/who", "X-Token: t\r\n")
    finish(server)
    assert_equal(body(r), '{"text":"t|w(t)"}')
    assert_equal(take_log(), "needs:setup|handler")


def test_every_use_replaced_once() raises:
    _ = take_log()
    var api = routes()
    api.override[NeedsHeader, FromQuery]()
    var server = serve(api^)
    var ok = get(server.port(), "/who?user=ana")
    var t1 = take_log()
    var missing = get(server.port(), "/who", "X-Token: t\r\n")
    finish(server)
    # The header is no longer needed; the query parameter is, under the
    # replacement's own location. Both uses get the one resolution.
    assert_equal(body(ok), '{"text":"q:ana|w(q:ana)"}')
    assert_equal(t1, "query:setup|handler")
    assert_equal(status(missing), "422")
    assert_true('"loc":["query","user"]' in body(missing), body(missing))
    assert_true("x-token" not in body(missing), body(missing))


def test_cleared() raises:
    var api = routes()
    api.override[NeedsHeader, FromQuery]()
    api.clear_overrides()
    var server = serve(api^)
    var r = get(server.port(), "/who?user=ana")
    finish(server)
    assert_equal(status(r), "422")
    assert_true('"loc":["header","x-token"]' in body(r), body(r))


def test_document_describes_the_original() raises:
    var api = routes()
    api.override[NeedsHeader, FromQuery]()
    var server = serve(api^)
    var doc = body(get(server.port(), "/openapi.json"))
    finish(server)
    assert_true('"name":"x-token"' in doc, doc)
    assert_true('"name":"user"' not in doc, doc)


def test_async_replacement_in_a_synchronous_route() raises:
    _ = take_log()
    var api = routes()
    api.override[NeedsHeader, Waiting]()
    var server = serve(api^)
    var r = get(server.port(), "/who")
    finish(server)
    assert_equal(body(r), '{"text":"waited|w(waited)"}')
    assert_equal(take_log(), "waiting:setup|handler")


def test_synchronous_replacement_of_an_async_original() raises:
    _ = take_log()
    var api = routes()
    api.override[Slowly, Constant]()
    var server = serve(api^)
    var r = get(server.port(), "/slow")
    finish(server)
    assert_equal(body(r), '{"text":"constant"}')


def test_one_lookup_per_use() raises:
    _ = take_log()
    var api = routes()
    # NeedsHeader's use resolves FromQuery, not Constant: a replacement
    # isn't replaced again. Wrapper's replacement uses NeedsHeader, whose
    # use is looked up in turn.
    api.override[NeedsHeader, FromQuery]()
    api.override[FromQuery, Constant]()
    api.override[Wrapper, WrapAgain]()
    var server = serve(api^)
    var r = get(server.port(), "/who?user=ana")
    finish(server)
    assert_equal(body(r), '{"text":"q:ana|w2(q:ana)"}')
    assert_equal(take_log(), "query:setup|handler")


def test_a_replacement_cleans_up() raises:
    _ = take_log()
    var api = routes()
    api.override[NeedsHeader, Fake]()
    var server = serve(api^)
    var r = get(server.port(), "/who")
    finish(server)
    assert_equal(body(r), '{"text":"fake|w(fake)"}')
    assert_equal(take_log(), "fake:setup|handler|fake:exit ok")


def post(port: Int, target: StringSpan, content_type: StringSpan, data: StringSpan) -> String:
    var req = String(
        "POST ", target, " HTTP/1.1\r\nHost: t\r\nContent-Type: ", content_type, "\r\nContent-Length: ",
        data.byte_length(), "\r\nConnection: close\r\n\r\n", data,
    )
    var rt = Runtime()
    var s = rt.block_on(exchange(port, Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    return s


def test_a_replacement_with_a_body() raises:
    var api = routes()
    api.override[Constant, WithBody]()
    var server = serve(api^)
    var alone = post(server.port(), "/posted", "application/json", '{"name": "n"}')
    var beside = post(server.port(), "/posted-with", "application/json", '{"item": {"name": "n"}, "note": {"name": "m"}}')
    var flat = post(server.port(), "/posted-with", "application/json", '{"name": "n"}')
    finish(server)
    # Alone, the replacement's body is the body; beside the route's own,
    # both are embedded (the effective graph's plan, where FastAPI keeps
    # the declared one and reads no body for the replacement).
    assert_equal(body(alone), '{"text":"body:n"}')
    assert_equal(body(beside), '{"text":"body:n+m"}')
    assert_equal(status(flat), "422")
    assert_true('"loc":["body","note"]' in body(flat) and '"loc":["body","item"]' in body(flat), body(flat))


def test_a_replacement_with_a_form() raises:
    # Without /posted-with: a form beside its JSON body is refused at start.
    var api = Api(title="Forms")
    api.post[Posted]("/posted")
    api.override[Constant, WithForm]()
    var server = serve(api^)
    var r = post(server.port(), "/posted", "application/x-www-form-urlencoded", "username=ana")
    var multipart = post(
        server.port(), "/posted", "multipart/form-data; boundary=b",
        '--b\r\nContent-Disposition: form-data; name="username"\r\n\r\nbo\r\n--b--\r\n',
    )
    finish(server)
    assert_equal(body(r), '{"text":"form:ana"}')
    assert_equal(body(multipart), '{"text":"form:bo"}')


def test_scope_sensitivity_of_the_effective_graph() raises:
    _ = take_log()
    var plain = serve(routes())
    var before = get(plain.port(), "/scoped")
    finish(plain)
    var api = routes()
    api.override[Blind, ReadsScopes]()
    var server = serve(api^)
    var after = get(server.port(), "/scoped")
    finish(server)
    assert_equal(body(before), '{"text":"blind,blind"}')
    # Two resolutions, one per scopes asked for (a deliberate difference:
    # FastAPI keeps Blind's scope-blind key and answers "read,read").
    assert_equal(body(after), '{"text":"read,write"}')
    assert_equal(take_log(), "reads:read|reads:write")


def test_effective_graph_checks() raises:
    var api = routes()
    api.override[NeedsHeader, LoopsBack]()
    var cycle = api._override_problem()
    assert_true("Who (/who), with its overrides: the override of " in cycle and "a cycle" in cycle, cycle)
    var api2 = Api(title="Checks")
    api2.get[Holding]("/held")
    api2.override[NeedsHeader, Fake]()
    var held = api2._override_problem()
    assert_true("function-scope cleanup under a request-scope one" in held, held)
    var api3 = routes()
    api3.override[NeedsHeader, FromQuery]()
    assert_equal(api3._override_problem(), "")
    var api4 = routes()
    api4.override[Constant, WithForm]()  # a form beside /posted-with's JSON body
    var both = api4._override_problem()
    assert_true("PostedWith (/posted-with), with its overrides: has both Form or File and Body inputs" in both, both)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
