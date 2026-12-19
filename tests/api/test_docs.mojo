# The Swagger UI pages (mojo_http/api/schema.mojo): `/docs`, which tells
# Swagger UI where its OAuth2 redirect page is, and that page,
# `/docs/oauth2-redirect` (FastAPI's `swagger_ui_oauth2_redirect_url`),
# served whenever `/docs` is; with "" for the URL, neither mentions it; a
# custom URL, served there; one that would end the script, escaped; no
# `/docs`, no page. The page's script itself is run in Node by
# tests/api/redirect_check.mjs (api-check).

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import Api, Route
from mojo_http.http import HttpServer
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


@fieldwise_init
struct Out(Copyable):
    var text: String


struct Hello(Route):
    comptime Out = Out

    def handle(self) raises -> Out:
        return Out("hello")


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


def test_docs_and_the_oauth2_redirect_page() raises:
    var api = Api(title="Docs")
    api.get[Hello]("/hello")
    var server = HttpServer.start(api^, "127.0.0.1", 0, workers=1)
    var docs = get(server.port(), "/docs")
    var page = get(server.port(), "/docs/oauth2-redirect")
    finish(server)
    assert_equal(status(docs), "200")
    assert_true("oauth2RedirectUrl: window.location.origin + \"/docs/oauth2-redirect\"," in body(docs), body(docs))
    assert_equal(status(page), "200")
    assert_true("content-type: text/html; charset=utf-8" in page.lower(), page)
    assert_true("<title>Swagger UI: OAuth2 Redirect</title>" in page and "window.opener.swaggerUIRedirectOauth2" in page, page)


def test_no_redirect_page() raises:
    var api = Api(title="Docs")
    api.swagger_ui_oauth2_redirect_url = ""
    api.get[Hello]("/hello")
    var server = HttpServer.start(api^, "127.0.0.1", 0, workers=1)
    var docs = get(server.port(), "/docs")
    var page = get(server.port(), "/docs/oauth2-redirect")
    finish(server)
    assert_true("oauth2RedirectUrl" not in body(docs), body(docs))
    assert_equal(status(page), "404")


def test_a_custom_redirect_url() raises:
    var api = Api(title="Docs")
    api.swagger_ui_oauth2_redirect_url = "/auth/back"
    api.get[Hello]("/hello")
    var server = HttpServer.start(api^, "127.0.0.1", 0, workers=1)
    var docs = get(server.port(), "/docs")
    var page = get(server.port(), "/auth/back")
    var default = get(server.port(), "/docs/oauth2-redirect")
    finish(server)
    assert_true('oauth2RedirectUrl: window.location.origin + "/auth/back",' in body(docs), body(docs))
    assert_equal(status(page), "200")
    assert_equal(status(default), "404")


def test_the_urls_stay_inside_the_script() raises:
    """A URL that would end the script element early is escaped."""
    var api = Api(title="Docs")
    api.swagger_ui_oauth2_redirect_url = '/x"</script><b>'
    api.get[Hello]("/hello")
    var server = HttpServer.start(api^, "127.0.0.1", 0, workers=1)
    var docs = body(get(server.port(), "/docs"))
    finish(server)
    assert_true('"/x\\"\\u003c/script>\\u003cb>"' in docs, docs)
    assert_equal(docs.count("</script>"), 2, docs)  # the two elements' own


def test_without_docs() raises:
    var api = Api(title="Docs")
    api.docs_url = ""
    api.get[Hello]("/hello")
    var server = HttpServer.start(api^, "127.0.0.1", 0, workers=1)
    var docs = get(server.port(), "/docs")
    var page = get(server.port(), "/docs/oauth2-redirect")
    finish(server)
    assert_equal(status(docs), "404")
    assert_equal(status(page), "404")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
