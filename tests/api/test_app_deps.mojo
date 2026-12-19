# App- and router-wide dependencies (mojo_http/api/api.mojo: `Api.depends`,
# `ApiRouter`, `Api.include`): FastAPI's
# `dependencies=` on the app, a router and an inclusion. They run before a
# route's own, app's, include's, router's, then the route's fields; a value
# shared with the route resolves once; an app dependency that refuses stops
# the request; their errors come before the route's own, and the others
# still run; the document lists the route's own parameters, then theirs,
# with the tags and prefixes concatenated; the snapshot rule (what was
# registered before a route is added); an async router dependency serves
# a synchronous route async; their cleanups run; overrides reach them; a
# JSON body in one joins the route's (embedded, theirs after the route's
# own in the document), and a form in one is read (the route served
# async).

from std.ffi import _Global
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import (
    Api,
    ApiRouter,
    AsyncResolver,
    Body,
    Cleanup,
    Depends,
    Ending,
    Form,
    HTTPException,
    Header,
    Query,
    Resolver,
    Route,
)
from mojo_http.http import HttpServer
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


struct Log(Movable):
    var lines: List[String]

    def __init__(out self):
        self.lines = List[String]()


def _make_log() -> Log:
    return Log()


comptime LOG = _Global["mojo_http.test_app_deps.log", _make_log]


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


struct VerifyApp(Resolver):
    comptime Out = Int
    var x_app: Header[String]

    def resolve(self) raises -> Int:
        log("app")
        if self.x_app.value == "bad":
            raise HTTPException(401, "app refused")
        return 0


struct AllowAll(Resolver):
    """VerifyApp's replacement."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        log("allowed")
        return 0


struct Shared(Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        log("shared")
        return "s"


struct IncludeDep(Resolver):
    comptime Out = Int

    def resolve(self) raises -> Int:
        log("include")
        return 0


struct RouterDep(Resolver):
    comptime Out = Int
    var x_router: Header[Optional[String]]

    def resolve(self) raises -> Int:
        log("router")
        return 0


struct RouteDep(Resolver):
    comptime Out = Int

    def resolve(self) raises -> Int:
        log("route")
        return 0


struct Waits(AsyncResolver):
    comptime Out = Int

    __async def resolve(self) raises -> Int:
        _ = __await sleep_ms(5)
        log("waited")
        return 0


struct Held(Cleanup, Resolver):
    comptime Out = Int

    def resolve(self) raises -> Int:
        log("held:setup")
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        log(String("held:exit ", "failed" if ending.failed else "ok"))


@fieldwise_init
struct Out(Copyable):
    var text: String


@fieldwise_init
struct Note(Copyable):
    var text: String


struct Audit(Resolver):
    """An app dependency with a JSON body."""

    comptime Out = Int
    var note: Body[Note]

    def resolve(self) raises -> Int:
        log(String("audit:", self.note.value.text))
        return 0


struct Signed(Resolver):
    """A router dependency with a form."""

    comptime Out = Int
    var signature: Form[String]

    def resolve(self) raises -> Int:
        log(String("signed:", self.signature.value))
        return 0


struct PostItem(Route):
    comptime Out = Out
    var item: Body[Note]

    def handle(self) raises -> Out:
        return Out(self.item.value.text.copy())


struct PostPlain(Route):
    comptime Out = Out

    def handle(self) raises -> Out:
        return Out("posted")


struct ReadX(Route):
    comptime Out = Out
    var _r: Depends[RouteDep]
    var s: Depends[Shared]
    var q: Query[Int, default="0"]

    def handle(self) raises -> Out:
        log("handler")
        return Out(String(self.s.value, self.q.value))


struct Plain(Route):
    comptime Out = Out

    def handle(self) raises -> Out:
        log("plain")
        return Out("plain")


def shop() -> Api[]:
    var api = Api(title="Shop")
    api.get[Plain]("/before")  # added before the app's dependencies: none
    api.depends[Depends[VerifyApp]]()
    api.depends[Depends[Shared]]()
    var r = ApiRouter(prefix="/r", tags="r")
    r.depends[Depends[RouterDep]]()
    r.get[ReadX]("/x", tags="x")
    api.include[Depends[IncludeDep]](r^, prefix="/inc", tags="inc")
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
    var at = resp.find("\r\n\r\n").or_else(-1)
    return String(resp[byte = at + 4 :]) if at >= 0 else resp


def status(resp: String) -> String:
    return String(resp[byte = 9:12]) if resp.byte_length() >= 12 else resp


# ------------------------------------------------------------------- tests


def test_order_and_caching() raises:
    _ = take_log()
    var server = serve(shop())
    var r = get(server.port(), "/inc/r/x?q=1", "X-App: ok\r\n")
    finish(server)
    assert_equal(body(r), '{"text":"s1"}')
    # App's, include's, router's, then the route's fields; Shared once.
    assert_equal(take_log(), "app|shared|include|router|route|handler")


def test_an_app_dependency_refuses() raises:
    _ = take_log()
    var server = serve(shop())
    var r = get(server.port(), "/inc/r/x", "X-App: bad\r\n")
    finish(server)
    assert_equal(status(r), "401")
    assert_equal(take_log(), "app")


def test_errors_first_and_the_others_still_run() raises:
    _ = take_log()
    var server = serve(shop())
    var r = get(server.port(), "/inc/r/x?q=z")
    finish(server)
    assert_equal(status(r), "422")
    var b = body(r)
    assert_true('"loc":["header","x-app"]' in b and b.find('"loc":["header","x-app"]').or_else(-1) < b.find('"loc":["query","q"]').or_else(-1), b)
    assert_equal(take_log(), "shared|include|router|route")


def test_the_document() raises:
    var server = serve(shop())
    var doc = body(get(server.port(), "/openapi.json"))
    finish(server)
    var op = String(doc[byte = doc.find('"/inc/r/x"').or_else(-1) :])
    assert_true('"tags":["inc","r","x"]' in op and '"operationId":"read_x_inc_r_x_get"' in op, op)
    var q = op.find('"name":"q"').or_else(-1)
    var app = op.find('"name":"x-app"').or_else(-1)
    var router = op.find('"name":"x-router"').or_else(-1)
    assert_true(q >= 0 and q < app and app < router, op)
    var before = String(doc[byte = doc.find('"/before"').or_else(-1) : doc.find('"/inc/r/x"').or_else(-1)])
    assert_true('"parameters"' not in before, before)


def test_the_snapshot_rule() raises:
    _ = take_log()
    var server = serve(shop())
    var r = get(server.port(), "/before")
    finish(server)
    assert_equal(body(r), '{"text":"plain"}')
    assert_equal(take_log(), "plain")


def test_an_async_router_dependency() raises:
    _ = take_log()
    var api = Api(title="Async")
    var r = ApiRouter(prefix="/a")
    r.depends[Depends[Waits]]()
    r.get[Plain]("/p")
    api.include(r^)
    var server = serve(api^)
    var resp = get(server.port(), "/a/p")
    finish(server)
    assert_equal(body(resp), '{"text":"plain"}')
    assert_equal(take_log(), "waited|plain")


def test_cleanup_in_an_app_dependency() raises:
    _ = take_log()
    var api = Api(title="Cleanup")
    api.depends[Depends[Held, scope="function"]]()
    api.get[Plain]("/p")
    var server = serve(api^)
    var resp = get(server.port(), "/p")
    finish(server)
    assert_equal(body(resp), '{"text":"plain"}')
    assert_equal(take_log(), "held:setup|plain|held:exit ok")


def test_an_override_reaches_an_app_dependency() raises:
    _ = take_log()
    var api = shop()
    api.override[VerifyApp, AllowAll]()
    var server = serve(api^)
    var r = get(server.port(), "/inc/r/x")
    finish(server)
    assert_equal(body(r), '{"text":"s0"}')
    assert_equal(take_log(), "allowed|shared|include|router|route|handler")


def post(port: Int, target: StringSpan, content_type: StringSpan, data: StringSpan) -> String:
    var req = String(
        "POST ", target, " HTTP/1.1\r\nHost: t\r\nContent-Type: ", content_type, "\r\nContent-Length: ",
        data.byte_length(), "\r\nConnection: close\r\n\r\n", data,
    )
    var rt = Runtime()
    var s = rt.block_on(exchange(port, Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    return s


def test_a_body_in_an_app_dependency() raises:
    _ = take_log()
    var api = Api(title="Bodies")
    api.depends[Depends[Audit]]()
    api.post[PostItem]("/items")
    api.post[PostPlain]("/plain")
    var server = serve(api^)
    var both = post(server.port(), "/items", "application/json", '{"item": {"text": "i"}, "note": {"text": "n"}}')
    var alone = post(server.port(), "/plain", "application/json", '{"text": "n2"}')
    var doc = body(get(server.port(), "/openapi.json"))
    finish(server)
    # Beside the route's own, embedded; alone, the body.
    assert_equal(body(both), '{"text":"i"}')
    assert_equal(body(alone), '{"text":"posted"}')
    assert_equal(take_log(), "audit:n|audit:n2")
    var schema = String(doc[byte = doc.find('"Body_post_item_items_post"').or_else(-1) :])
    var item = schema.find('"item"').or_else(-1)
    var note = schema.find('"note"').or_else(-1)
    assert_true(item >= 0 and item < note, schema)


def test_a_form_in_a_router_dependency() raises:
    _ = take_log()
    var api = Api(title="Forms")
    var r = ApiRouter(prefix="/f")
    r.depends[Depends[Signed]]()
    r.post[PostPlain]("/p")
    api.include(r^)
    var server = serve(api^)
    var resp = post(server.port(), "/f/p", "application/x-www-form-urlencoded", "signature=ana")
    finish(server)
    assert_equal(body(resp), '{"text":"posted"}')
    assert_equal(take_log(), "signed:ana")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
