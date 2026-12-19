# The middleware that comes with mojo-http (mojo_http/middleware): CORS,
# trusted hosts, the redirect to https, request ids and the security
# fields. What Starlette's own answer in each case is compared in the API
# comparison (`pixi run api-check`, the cors, corsany, hosts and https
# suites); here, each one's rules.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.protocol import Header
from mojo_http.http import ProxyHeaders, Request, Response, Router, WithMiddleware
from mojo_http.middleware import Cors, HttpsRedirect, RequestId, SecurityHeaders, TrustedHost, request_id
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms
from mojo_http.testing import TestClient


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("hello")


def own_frame(req: Request, res: Response):
    res.header("X-Frame-Options", "SAMEORIGIN")
    res.text("framed")


def tells_id(req: Request, res: Response):
    res.text(request_id(req))


__async def pieces(req: Request, res: Response) -> Int:
    _ = __await res.send("one;")
    _ = __await sleep_ms(1)
    _ = __await res.send("two;")
    return 0


def routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.post("/hello", hello)
    r.get("/framed", own_frame)
    r.get("/id", tells_id)
    r.get[pieces]("/pieces")
    return r^


def one(name: StringSpan, value: StringSpan) -> List[Header]:
    var out = List[Header]()
    out.append(Header(name, value))
    return out^


def two(n1: StringSpan, v1: StringSpan, n2: StringSpan, v2: StringSpan) -> List[Header]:
    var out = one(n1, v1)
    out.append(Header(n2, v2))
    return out^


def three(n1: StringSpan, v1: StringSpan, n2: StringSpan, v2: StringSpan, n3: StringSpan, v3: StringSpan) -> List[Header]:
    var out = two(n1, v1, n2, v2)
    out.append(Header(n3, v3))
    return out^


@no_inline
def take(dest: Int, src: Int, n: Int):
    var out = Pointer[List[UInt8], MutUntrackedOrigin](unsafe_from_address=dest)
    for i in range(n):
        out[].append(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src + i)[])


__async def exchange(port: Int, text: Int, n: Int, dest: Int) -> Int:
    """Send the `n` bytes at `text` and gather what comes until the server
    closes (the request says `Connection: close`)."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    _ = __await c.stream.write_all(text, n)
    var buffer = List[UInt8](length=16384, fill=0)
    var deadline = now_ns() + 3_000_000_000
    while True:
        var r = __await c.stream.read_until(Int(buffer.unsafe_ptr()), 16384, deadline)
        if not r.ok() or r.n == 0:
            break
        take(dest, Int(buffer.unsafe_ptr()), r.n)
    c.stream.close()
    _ = buffer^
    return 0


def raw(port: Int, path: StringSpan, host: StringSpan, extra: StringSpan = "") -> String:
    """A GET with the Host field given (the test client writes its own):
    the whole response as text."""
    var text = String("GET ", path, " HTTP/1.1\r\nHost: ", host, "\r\n", extra, "Connection: close\r\n\r\n")
    var got = List[UInt8]()
    var rt = Runtime()
    _ = rt.block_on(exchange(port, Int(text.unsafe_ptr()), text.byte_length(), Int(Pointer(to=got))))
    _ = rt^
    _ = text^
    return String(StringSpan(unsafe_from_utf8=Span(got)))


def status_of(response: String) -> Int:
    try:
        return Int(String(response[byte=9:12]))
    except:
        return -1


def field_of(response: String, name: StringSpan) -> String:
    """The value of the first field `name` (as written, in lower case)."""
    var head = String(response[byte = 0 : max(response.find("\r\n\r\n").or_else(-1), 0)])
    for line in head.split("\r\n"):
        var colon = line.find(":").or_else(-1)
        if colon > 0 and String(line[byte=0:colon]).lower() == name:
            return String(String(line[byte = colon + 1 :]).strip())
    return String()


def body_of(response: String) -> String:
    var at = response.find("\r\n\r\n").or_else(-1)
    return String(response[byte = at + 4 :]) if at >= 0 else String()


def joined(values: List[String]) -> String:
    var out = String()
    for v in values:
        if out.byte_length() > 0:
            out += " | "
        out += v
    return out


# -------------------------------------------------------------------- CORS


def listed() raises -> TestClient:
    var app = WithMiddleware(routes())
    app.add(
        Cors(
            allow_origins=["https://app.example", "https://other.example"],
            allow_methods=["GET", "POST"],
            allow_headers=["X-Token"],
            allow_credentials=True,
            expose_headers=["X-Total", "X-Page"],
            max_age=120,
        )
    )
    return TestClient(app^)


def test_cors_without_an_origin() raises:
    var client = listed()
    var r = client.get("/hello")
    assert_equal(r.status, 200)
    assert_equal(r.header("access-control-allow-origin"), "")
    assert_equal(r.header("access-control-allow-credentials"), "")
    # The answer depends on the Origin, present or not.
    assert_equal(r.header("vary"), "Origin")


def test_cors_a_listed_origin() raises:
    var client = listed()
    var r = client.get("/hello", one("Origin", "https://app.example"))
    assert_equal(r.text(), "hello")
    assert_equal(r.header("access-control-allow-origin"), "https://app.example")
    assert_equal(r.header("access-control-allow-credentials"), "true")
    assert_equal(r.header("access-control-expose-headers"), "X-Total, X-Page")
    assert_equal(r.header("vary"), "Origin")
    # An origin that is not listed: the response goes out, without leave to read it.
    var other = client.get("/hello", one("Origin", "https://evil.example"))
    assert_equal(other.status, 200)
    assert_equal(other.header("access-control-allow-origin"), "")
    # A response sent in pieces has the fields too.
    var p = client.get("/pieces", one("Origin", "https://other.example"))
    assert_equal(p.text(), "one;two;")
    assert_equal(p.header("access-control-allow-origin"), "https://other.example")


def test_cors_preflight() raises:
    var client = listed()
    var r = client.options(
        "/hello",
        three("Origin", "https://app.example", "Access-Control-Request-Method", "POST", "Access-Control-Request-Headers", "X-Token, content-type"),
    )
    assert_equal(r.status, 200)
    assert_equal(r.text(), "OK")
    assert_equal(r.header("access-control-allow-origin"), "https://app.example")
    assert_equal(r.header("access-control-allow-methods"), "GET, POST")
    assert_equal(r.header("access-control-allow-headers"), "Accept, Accept-Language, Content-Language, Content-Type, X-Token")
    assert_equal(r.header("access-control-allow-credentials"), "true")
    assert_equal(r.header("access-control-max-age"), "120")
    assert_equal(
        r.header("vary"), "Origin, Access-Control-Request-Method, Access-Control-Request-Headers, Access-Control-Request-Private-Network"
    )
    assert_equal(r.header("content-type"), "text/plain; charset=utf-8")
    # Each thing refused is named.
    var bad = client.options(
        "/hello",
        three("Origin", "https://evil.example", "Access-Control-Request-Method", "DELETE", "Access-Control-Request-Headers", "X-Other"),
    )
    assert_equal(bad.status, 400)
    assert_equal(bad.text(), "Disallowed CORS origin, method, headers")
    assert_equal(bad.header("access-control-allow-origin"), "")
    var method = client.options("/hello", two("Origin", "https://app.example", "Access-Control-Request-Method", "PUT"))
    assert_equal(method.text(), "Disallowed CORS method")
    # An OPTIONS without Access-Control-Request-Method is an ordinary request.
    var plain = client.options("/hello", one("Origin", "https://app.example"))
    assert_true(plain.text() != "OK", plain.text())


def test_cors_any_origin() raises:
    var app = WithMiddleware(routes())
    app.add(Cors(allow_origins=["*"], allow_methods=["*"], allow_headers=["*"]))
    var client = TestClient(app^)
    var r = client.get("/hello", one("Origin", "https://anyone.example"))
    assert_equal(r.header("access-control-allow-origin"), "*")
    assert_equal(r.header("vary"), "Origin")
    var cookie = client.get("/hello", two("Origin", "https://anyone.example", "Cookie", "a=b"))
    assert_equal(cookie.header("access-control-allow-origin"), "*")
    var pre = client.options(
        "/hello",
        three("Origin", "https://anyone.example", "Access-Control-Request-Method", "PATCH", "Access-Control-Request-Headers", "X-Anything, X-Else"),
    )
    assert_equal(pre.status, 200)
    assert_equal(pre.header("access-control-allow-origin"), "*")
    assert_equal(pre.header("access-control-allow-methods"), "DELETE, GET, HEAD, OPTIONS, PATCH, POST, PUT, QUERY")
    assert_equal(pre.header("access-control-allow-headers"), "X-Anything, X-Else")


def test_cors_any_origin_with_credentials() raises:
    # Credentials are never answered with `*`: the origin itself, in a
    # preflight too.
    var app = WithMiddleware(routes())
    app.add(Cors(allow_origins=["*"], allow_credentials=True, allow_private_network=True))
    var client = TestClient(app^)
    var r = client.get("/hello", one("Origin", "https://anyone.example"))
    assert_equal(r.header("access-control-allow-origin"), "https://anyone.example")
    assert_equal(r.header("access-control-allow-credentials"), "true")
    assert_equal(r.header("vary"), "Origin")
    var pre = client.options(
        "/hello",
        three("Origin", "https://anyone.example", "Access-Control-Request-Method", "GET", "Access-Control-Request-Private-Network", "true"),
    )
    assert_equal(pre.status, 200)
    assert_equal(pre.header("access-control-allow-origin"), "https://anyone.example")
    assert_equal(pre.header("access-control-allow-private-network"), "true")


def test_cors_origins_by_pattern() raises:
    """`allow_origin_regex`: the origins the pattern matches whole, beside
    those listed."""
    var app = WithMiddleware(routes())
    app.add(Cors(allow_origins=["https://app.example"], allow_origin_regex="https://(.+\\.)?example\\.org(:\\d+)?"))
    var client = TestClient(app^)
    for origin in ["https://api.example.org", "https://example.org", "https://a.b.example.org:8443", "https://app.example"]:
        var r = client.get("/hello", one("Origin", origin))
        assert_equal(r.header("access-control-allow-origin"), origin)
    for origin in [
        "https://api.example.org.evil.example",  # the pattern at its start only
        "x-https://api.example.org",  # at its end only
        "http://api.example.org",
        "https://apiXexample.org",
        "https://other.example",
    ]:
        var r = client.get("/hello", one("Origin", origin))
        assert_equal(r.status, 200)
        assert_equal(r.header("access-control-allow-origin"), "", origin)
    var pre = client.request("OPTIONS", "/hello", headers=two("Origin", "https://api.example.org", "Access-Control-Request-Method", "GET"))
    assert_equal(pre.status, 200)
    assert_equal(pre.header("access-control-allow-origin"), "https://api.example.org")
    var refused = client.request("OPTIONS", "/hello", headers=two("Origin", "https://example.org.evil.example", "Access-Control-Request-Method", "GET"))
    assert_equal(refused.status, 400)
    assert_equal(refused.text(), "Disallowed CORS origin")


def test_cors_a_pattern_that_is_refused_matches_nothing() raises:
    # Lookaround is Python's `re`, not this engine's: refused, said, and
    # no origin is let in by it.
    var cors = Cors(allow_origins=["https://app.example"], allow_origin_regex="https://(?!evil).*")
    assert_true(cors.regex_error().byte_length() > 0, "a lookahead compiled")
    assert_equal(Cors(allow_origin_regex="https://.*").regex_error(), "")
    assert_equal(Cors().regex_error(), "")
    var app = WithMiddleware(routes())
    app.add(cors^)
    var client = TestClient(app^)
    var r = client.get("/hello", one("Origin", "https://good.example"))
    assert_equal(r.status, 200)
    assert_equal(r.header("access-control-allow-origin"), "")
    var listed_one = client.get("/hello", one("Origin", "https://app.example"))
    assert_equal(listed_one.header("access-control-allow-origin"), "https://app.example")


def test_cors_private_network_not_allowed() raises:
    var client = listed()
    var pre = client.options(
        "/hello",
        three("Origin", "https://app.example", "Access-Control-Request-Method", "GET", "Access-Control-Request-Private-Network", "true"),
    )
    assert_equal(pre.status, 400)
    assert_equal(pre.text(), "Disallowed CORS private-network")


# ------------------------------------------------------------ trusted hosts


def test_trusted_host() raises:
    var app = WithMiddleware(routes())
    app.add(TrustedHost(["example.com", "*.example.com", "www.other.test"]))
    var client = TestClient(app^)
    var port = client.port()
    assert_equal(status_of(raw(port, "/hello", "example.com")), 200)
    assert_equal(status_of(raw(port, "/hello", "example.com:8443")), 200)
    assert_equal(status_of(raw(port, "/hello", "api.example.com")), 200)
    var bad = raw(port, "/hello", "evil.test")
    assert_equal(status_of(bad), 400)
    assert_equal(body_of(bad), "Invalid host header")
    assert_equal(field_of(bad, "content-type"), "text/plain; charset=utf-8")
    assert_equal(status_of(raw(port, "/hello", "notexample.com")), 400)
    var www = raw(port, "/hello?x=1", "other.test")
    assert_equal(status_of(www), 307)
    assert_equal(field_of(www, "location"), "http://www.other.test/hello?x=1")
    # An absolute-form target names the request's host, whatever the Host field
    # beside it says, and the redirect is to its path and query alone.
    assert_equal(status_of(raw(port, "http://example.com/hello", "evil.test")), 200)
    assert_equal(status_of(raw(port, "http://evil.test/hello", "example.com")), 400)
    assert_equal(field_of(raw(port, "http://other.test/hello?x=1", "t"), "location"), "http://www.other.test/hello?x=1")
    _ = client^  # (its server, till here)


def test_trusted_host_any() raises:
    var app = WithMiddleware(routes())
    app.add(TrustedHost())
    var client = TestClient(app^)
    assert_equal(status_of(raw(client.port(), "/hello", "whatever.test")), 200)
    _ = client^  # (its server, till here)


# -------------------------------------------------------- redirect to https


def test_https_redirect() raises:
    var app = WithMiddleware(routes())
    app.add(HttpsRedirect())
    var client = TestClient(app^)
    var port = client.port()
    var r = raw(port, "/hello?x=1", "example.com")
    assert_equal(status_of(r), 307)
    assert_equal(field_of(r, "location"), "https://example.com/hello?x=1")
    assert_equal(field_of(raw(port, "/hello", "example.com:80"), "location"), "https://example.com/hello")
    assert_equal(field_of(raw(port, "/hello", "example.com:8000"), "location"), "https://example.com:8000/hello")
    assert_equal(field_of(raw(port, "http://example.com/hello?x=1", "t"), "location"), "https://example.com/hello?x=1")
    assert_equal(field_of(raw(port, "http://example.com", "t"), "location"), "https://example.com/")
    _ = client^  # (its server, till here)


def test_https_redirect_behind_a_proxy() raises:
    var app = WithMiddleware(routes())
    app.add(HttpsRedirect(proxy=ProxyHeaders("127.0.0.1")))
    var client = TestClient(app^)
    client.follow_redirects = False
    assert_equal(client.get("/hello", one("X-Forwarded-Proto", "https")).status, 200)
    assert_equal(client.get("/hello", one("X-Forwarded-Proto", "http")).status, 307)
    assert_equal(client.get("/hello").status, 307)


# -------------------------------------------------------------- request ids


def test_request_id() raises:
    var app = WithMiddleware(routes())
    app.add(RequestId())
    var client = TestClient(app^)
    var r = client.get("/id")
    var id = r.header("x-request-id")
    assert_equal(id.byte_length(), 32)
    assert_equal(r.text(), id)  # the handler sees the id the response carries
    var again = client.get("/id")
    assert_true(again.header("x-request-id") != id, "two requests, one id")
    # One the request brings is kept; one that is not printable is replaced.
    var given = client.get("/id", one("X-Request-Id", "from-the-proxy-42"))
    assert_equal(given.header("x-request-id"), "from-the-proxy-42")
    assert_equal(given.text(), "from-the-proxy-42")
    var spaced = client.get("/id", one("X-Request-Id", "two words"))
    assert_equal(spaced.header("x-request-id").byte_length(), 32)
    var p = client.get("/pieces")
    assert_equal(p.header("x-request-id").byte_length(), 32)
    # Many: the buffers of finished requests are used again, ids are not.
    var seen = List[String]()
    for _ in range(300):
        var next = client.get("/hello").header("x-request-id")
        assert_true(next not in seen, "an id came twice")
        seen.append(next^)


def test_request_id_not_trusting() raises:
    var app = WithMiddleware(routes())
    app.add(RequestId(header="X-Trace", trust_incoming=False))
    var client = TestClient(app^)
    var r = client.get("/id", one("X-Trace", "mine"))
    assert_equal(r.header("x-trace").byte_length(), 32)
    assert_equal(r.header("x-request-id"), "")


# ---------------------------------------------------------- security fields


def test_security_headers() raises:
    var app = WithMiddleware(routes())
    app.add(SecurityHeaders(hsts_seconds=3600, content_security_policy="default-src 'self'"))
    var client = TestClient(app^)
    var r = client.get("/hello")
    assert_equal(r.header("x-content-type-options"), "nosniff")
    assert_equal(r.header("x-frame-options"), "DENY")
    assert_equal(r.header("referrer-policy"), "strict-origin-when-cross-origin")
    assert_equal(r.header("content-security-policy"), "default-src 'self'")
    # Not over TLS: no Strict-Transport-Security.
    assert_equal(r.header("strict-transport-security"), "")
    # A handler's own value stands, once.
    var framed = client.get("/framed")
    assert_equal(joined(framed.header_all("x-frame-options")), "SAMEORIGIN")
    var p = client.get("/pieces")
    assert_equal(p.header("x-content-type-options"), "nosniff")


def test_them_together() raises:
    var app = WithMiddleware(routes())
    app.add(RequestId())
    app.add(SecurityHeaders())
    app.add(Cors(allow_origins=["https://app.example"]))
    app.add(TrustedHost(["good.test"]))
    var client = TestClient(app^)
    var port = client.port()
    # The host is refused by the innermost; the three before it still mark
    # its answer, so a browser at an allowed origin can read the 400.
    var bad = raw(port, "/hello", "evil.test", "Origin: https://app.example\r\n")
    assert_equal(status_of(bad), 400)
    assert_equal(field_of(bad, "x-request-id").byte_length(), 32)
    assert_equal(field_of(bad, "x-content-type-options"), "nosniff")
    assert_equal(field_of(bad, "access-control-allow-origin"), "https://app.example")
    var good = raw(port, "/hello", "good.test", "Origin: https://app.example\r\n")
    assert_equal(status_of(good), 200)
    assert_equal(body_of(good), "hello")
    assert_equal(field_of(good, "access-control-allow-origin"), "https://app.example")
    _ = client^  # (its server, till here)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
