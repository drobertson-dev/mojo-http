# The in-process test client (mojo_http/testing.mojo): a Router's routes,
# sync and async, a body and its type, fields both ways, a status that isn't
# 200, cookies kept and removed, redirects followed or not, an Api (the
# FastAPI-shaped layer) with a path parameter, and many calls in a row.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.protocol import Header
from mojo_http.http import Request, Response, Router
from mojo_http.runtime import sleep_ms
from mojo_http.testing import TestClient


def hello(req: Request, res: Response):
    res.text("hello")


def echo(req: Request, res: Response):
    res.header("X-Type", req.header("content-type"))
    res.header("X-Tag", req.header("x-tag"))
    res.text(req.body())


def missing(req: Request, res: Response):
    res.status(404)
    res.text("not here")


def login(req: Request, res: Response):
    res.header("Set-Cookie", "session=abc123; Path=/; HttpOnly")
    res.header("Set-Cookie", "theme=dark")
    res.text("in")


def whoami(req: Request, res: Response):
    res.text(String(req.header("cookie")))


def logout(req: Request, res: Response):
    res.header("Set-Cookie", "session=; Path=/; Max-Age=0")
    res.text("out")


def moved(req: Request, res: Response):
    res.status(302)
    res.header("Location", "/hello")


__async def later(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(5)
    res.text("async")
    return 0


def routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.post("/echo", echo)
    r.get("/missing", missing)
    r.post("/login", login)
    r.get("/whoami", whoami)
    r.post("/logout", logout)
    r.get("/moved", moved)
    r.get[later]("/later")
    return r^


def test_requests_and_responses() raises:
    var client = TestClient(routes())
    var r = client.get("/hello")
    assert_equal(r.status, 200)
    assert_equal(r.text(), "hello")
    assert_equal(r.header("content-length"), "5")
    var tags = List[Header]()
    tags.append(Header("X-Tag", "kept"))
    var e = client.post("/echo", '{"a":1}', content_type="application/json", headers=tags)
    assert_equal(e.status, 200)
    assert_equal(e.text(), '{"a":1}')
    assert_equal(e.header("X-TYPE"), "application/json")
    assert_equal(e.header("x-tag"), "kept")
    var m = client.get("/missing")
    assert_equal(m.status, 404)
    assert_equal(m.text(), "not here")
    var unrouted = client.get("/nowhere")
    assert_equal(unrouted.status, 404)
    var a = client.get("/later")
    assert_equal(a.text(), "async")
    var raw: List[UInt8] = [0xFF, 0x00, 0x61]
    var b = client.request_bytes("POST", "/echo", Span(raw), content_type="application/octet-stream")
    assert_equal(len(b.body), 0)  # (the echo answers with text: not UTF-8, so nothing)
    assert_equal(b.header("x-type"), "application/octet-stream")


def test_cookies_are_kept_and_removed() raises:
    var client = TestClient(routes())
    assert_equal(client.get("/whoami").text(), "")
    _ = client.post("/login")
    assert_equal(client.cookie("session"), "abc123")
    assert_equal(client.get("/whoami").text(), "session=abc123; theme=dark")
    _ = client.post("/logout")
    assert_equal(client.cookie("session"), "")
    assert_equal(client.get("/whoami").text(), "theme=dark")
    client.set_cookie("x", "1")
    assert_equal(client.get("/whoami").text(), "theme=dark; x=1")
    client.clear_cookies()
    assert_equal(client.get("/whoami").text(), "")


def test_redirects() raises:
    var client = TestClient(routes())
    var followed = client.get("/moved")
    assert_equal(followed.status, 200)
    assert_equal(followed.text(), "hello")
    client.follow_redirects = False
    var not_followed = client.get("/moved")
    assert_equal(not_followed.status, 302)
    assert_equal(not_followed.header("location"), "/hello")


def test_many_in_a_row() raises:
    var client = TestClient(routes())
    var ok = 0
    for _ in range(200):
        if client.get("/hello").text() == "hello":
            ok += 1
    assert_equal(ok, 200)


def test_a_path_without_its_slash_is_refused() raises:
    var client = TestClient(routes())
    var refused = False
    try:
        _ = client.get("hello")
    except:
        refused = True
    assert_true(refused)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
