# Middleware on an Api (`Api.add_middleware`, mojo_http/http/middleware.mojo):
# around routes of every kind (plain, async, with a dependency that waits),
# the 422 and the 404 the layer answers itself, the document, and with the
# layer's own cleanups.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import (
    Api,
    AsyncMiddleware,
    AsyncResolver,
    AsyncRoute,
    Depends,
    HTTPException,
    Middleware,
    Next,
    NoState,
    Query,
    Request,
    Response,
    Route,
)
from mojo_http.client.protocol import Header
from mojo_http.runtime import sleep_ms
from mojo_http.testing import TestClient


@fieldwise_init
struct Out(Copyable):
    var said: String


struct Plain(Route):
    comptime Out = Out
    var n: Query[Int]

    def handle(self) raises -> Out:
        if self.n.value < 0:
            raise HTTPException(409, "negative")
        return Out(String("plain ", self.n.value))


struct Waiting(AsyncRoute):
    comptime Out = Out

    __async def handle(self) raises -> Out:
        _ = __await sleep_ms(2)
        return Out("waited")


struct Slowly(AsyncResolver):
    comptime Out = Int

    __async def resolve(self) raises -> Int:
        _ = __await sleep_ms(2)
        return 7


struct OnSlow(Route):
    comptime Out = Out
    var seven: Depends[Slowly]

    def handle(self) raises -> Out:
        return Out(String("got ", self.seven.value))


@fieldwise_init
struct Tag(Copyable, Middleware):
    var name: String
    var refuse: String
    """A path this middleware answers itself (a 403), or ""."""

    def before(mut self, req: Request, res: Response) -> Bool:
        res.header("X-Before", self.name)
        if self.refuse.byte_length() > 0 and req.path() == self.refuse:
            res.status(403)
            res.header("Content-Type", "application/json")
            res.text("{\"detail\":\"not here\"}")
            return False
        return True

    def on_head(mut self, req: Request, res: Response):
        res.header("X-Head", self.name)


@fieldwise_init
struct Waits(AsyncMiddleware, Copyable):
    var name: String

    __async def call(mut self, req: Request, res: Response, next: Next) -> Int:
        _ = __await sleep_ms(2)
        res.header("X-Before", self.name)
        return __await next.run()

    def on_head(mut self, req: Request, res: Response):
        res.header("X-Head", self.name)


@fieldwise_init
struct Guard(Copyable, Middleware):
    """Raises as a route would: an `HTTPException` without the key, any
    other error for /broken."""

    def before(mut self, req: Request, res: Response) raises -> Bool:
        if req.path() == "/broken":
            raise Error("a fault of the middleware's own")
        if not (req.header("x-key") == "secret"):
            raise HTTPException(401, "Not authenticated", headers=[("WWW-Authenticate", "Bearer")])
        return True


@fieldwise_init
struct LateGuard(AsyncMiddleware, Copyable):
    """Raises after the rest has run, for /plain."""

    __async def call(mut self, req: Request, res: Response, next: Next) raises -> Int:
        _ = __await sleep_ms(1)
        var code = __await next.run()
        if req.path() == "/plain":
            raise HTTPException(503, "afterwards")
        return code


def key() -> List[Header]:
    var h = List[Header]()
    h.append(Header("X-Key", "secret"))
    return h^


def routes() -> Api[NoState]:
    var api = Api[NoState](NoState(), title="middleware")
    api.get[Plain]("/plain")
    api.get[Waiting]("/waiting")
    api.get[OnSlow]("/on-slow")
    return api^


def joined(values: List[String]) -> String:
    var out = String()
    for v in values:
        if out.byte_length() > 0:
            out += ","
        out += v
    return out


def check(mut client: TestClient, path: StringSpan, status: Int, body: StringSpan, before: StringSpan, head: StringSpan) raises:
    var r = client.get(path)
    assert_equal(r.status, status, String(path))
    assert_equal(r.text(), body, String(path))
    assert_equal(joined(r.header_all("x-before")), before, String(path))
    assert_equal(joined(r.header_all("x-head")), head, String(path))


def test_around_routes_of_every_kind() raises:
    var api = routes()
    api.add_middleware(Tag("a", "/forbidden"))
    api.add_middleware(Tag("b", ""))
    var client = TestClient(api^)
    check(client, "/plain?n=1", 200, "{\"said\":\"plain 1\"}", "a,b", "b,a")
    check(client, "/waiting", 200, "{\"said\":\"waited\"}", "a,b", "b,a")
    check(client, "/on-slow", 200, "{\"said\":\"got 7\"}", "a,b", "b,a")
    # What the layer answers itself: an HTTPException, a 422, a 404.
    check(client, "/plain?n=-1", 409, "{\"detail\":\"negative\"}", "a,b", "b,a")
    var invalid = client.get("/plain?n=x")
    assert_equal(invalid.status, 422)
    assert_equal(joined(invalid.header_all("x-head")), "b,a")
    check(client, "/nowhere", 404, "{\"detail\":\"Not Found\"}", "a,b", "b,a")
    # And a middleware's own answer.
    check(client, "/forbidden", 403, "{\"detail\":\"not here\"}", "a", "")
    # The document and the docs page are behind them too.
    var doc = client.get("/openapi.json")
    assert_equal(doc.status, 200)
    assert_equal(joined(doc.header_all("x-head")), "b,a")


def test_a_middleware_that_waits_around_them() raises:
    var api = routes()
    api.add_middleware(Tag("a", ""))
    api.add_middleware(Waits("w"))
    var client = TestClient(api^)
    check(client, "/plain?n=2", 200, "{\"said\":\"plain 2\"}", "a,w", "w,a")
    check(client, "/waiting", 200, "{\"said\":\"waited\"}", "a,w", "w,a")
    check(client, "/on-slow", 200, "{\"said\":\"got 7\"}", "a,w", "w,a")
    check(client, "/nowhere", 404, "{\"detail\":\"Not Found\"}", "a,w", "w,a")


def test_what_a_middleware_raises_is_answered_as_a_routes_error() raises:
    var api = routes()
    api.add_middleware(Tag("a", ""))
    api.add_middleware(Guard())
    var client = TestClient(api^)
    var refused = client.get("/plain?n=1")
    assert_equal(refused.status, 401)
    assert_equal(refused.text(), "{\"detail\":\"Not authenticated\"}")
    assert_equal(refused.header("www-authenticate"), "Bearer")
    assert_equal(refused.header("content-type"), "application/json")
    assert_equal(joined(refused.header_all("x-head")), "a")
    var let_in = client.get("/plain?n=1", headers=key())
    assert_equal(let_in.status, 200)
    assert_equal(let_in.text(), "{\"said\":\"plain 1\"}")
    # Anything else is a 500, as from a route.
    var broken = client.get("/broken", headers=key())
    assert_equal(broken.status, 500)
    assert_equal(broken.text(), "Internal Server Error")


def test_raised_after_the_rest_it_replaces_the_response() raises:
    var api = routes()
    api.add_middleware(LateGuard())
    var client = TestClient(api^)
    var r = client.get("/plain?n=1")
    assert_equal(r.status, 503)
    assert_equal(r.text(), "{\"detail\":\"afterwards\"}")
    assert_equal(len(r.header_all("content-type")), 1)
    var other = client.get("/waiting")
    assert_equal(other.status, 200)
    assert_equal(other.text(), "{\"said\":\"waited\"}")


def test_an_api_without_middleware_is_as_before() raises:
    var client = TestClient(routes())
    var r = client.get("/plain?n=3")
    assert_equal(r.text(), "{\"said\":\"plain 3\"}")
    assert_equal(len(r.header_all("x-head")), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
