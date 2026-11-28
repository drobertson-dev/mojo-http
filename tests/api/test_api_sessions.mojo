# Sessions and rate limits on an Api (mojo_http.middleware's `Sessions` and
# `RateLimit`, through `Api.add_middleware`): a route reaches its session
# through its request, and the limiter's 429 is the layer's error shape.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import Api, AsyncRoute, Body, HTTPException, NoState, Request, Route
from mojo_http.middleware import RateLimit, RequestId, Sessions, request_id, session
from mojo_http.runtime import sleep_ms
from mojo_http.testing import TestClient


@fieldwise_init
struct Credentials(Copyable):
    var name: String
    var password: String


@fieldwise_init
struct Who(Copyable):
    var user: String
    var request: String


struct Login(Route):
    comptime Out = Who
    var form: Body[Credentials]
    var req: Request

    def handle(self) raises -> Who:
        if self.form.value.password != "open sesame":
            raise HTTPException(401, "wrong password")
        _ = session(self.req).set("user", self.form.value.name)
        return Who(self.form.value.name.copy(), String(request_id(self.req)))


struct Me(AsyncRoute):
    """An async route reads the session after a wait."""

    comptime Out = Who
    var req: Request

    __async def handle(self) raises -> Who:
        _ = __await sleep_ms(2)
        var user = session(self.req).get("user")
        if user.byte_length() == 0:
            raise HTTPException(401, "not logged in")
        return Who(user^, String(request_id(self.req)))


struct Logout(Route):
    comptime Out = Who
    var req: Request

    def handle(self) raises -> Who:
        session(self.req).clear()
        return Who(String(), String(request_id(self.req)))


def make(limit: Int) -> Api[NoState]:
    var api = Api[NoState](NoState(), title="sessions")
    api.add_middleware(RequestId())
    api.add_middleware(RateLimit(limit, per_seconds=600))
    api.add_middleware(Sessions("0123456789abcdef0123456789abcdef"))
    api.post[Login]("/login")
    api.get[Me]("/me")
    api.post[Logout]("/logout")
    return api^


def test_a_session_through_routes() raises:
    var client = TestClient(make(100))
    var before = client.get("/me")
    assert_equal(before.status, 401)
    assert_equal(before.text(), "{\"detail\":\"not logged in\"}")
    var bad = client.post("/login", "{\"name\":\"ada\",\"password\":\"guess\"}", "application/json")
    assert_equal(bad.status, 401)
    assert_equal(bad.header("set-cookie"), "")
    var ok = client.post("/login", "{\"name\":\"ada\",\"password\":\"open sesame\"}", "application/json")
    assert_equal(ok.status, 200)
    assert_true(ok.header("set-cookie").startswith("session=v1."), ok.header("set-cookie"))
    # The route saw the id its response carries.
    assert_equal(ok.text(), String("{\"user\":\"ada\",\"request\":\"", ok.header("x-request-id"), "\"}"))
    var me = client.get("/me")
    assert_equal(me.status, 200)
    assert_true(me.text().startswith("{\"user\":\"ada\","), me.text())
    assert_equal(me.header("set-cookie"), "")
    var out = client.post("/logout")
    assert_true(out.header("set-cookie").startswith("session=; Max-Age=0"), out.header("set-cookie"))
    assert_equal(client.get("/me").status, 401)


def test_the_limiters_answer_on_an_api() raises:
    var client = TestClient(make(2))
    assert_equal(client.get("/me").status, 401)
    assert_equal(client.get("/me").status, 401)
    var over = client.get("/me")
    assert_equal(over.status, 429)
    assert_equal(over.text(), "{\"detail\":\"Too Many Requests\"}")
    # The middleware before it still marks the answer.
    assert_equal(over.header("x-request-id").byte_length(), 32)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
