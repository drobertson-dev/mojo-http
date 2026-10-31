# Static files (`mojo_http/http/static.mojo`) over HTTP/1.1: a fixture
# directory with text, a nested stylesheet, a 300 kB binary, a dotfile and
# a symlink pointing outside it; raw TCP clients as in test_app.mojo.

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import makedirs, remove, rmdir, symlink
from std.os.path import exists
from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.http import HttpServer, Request, Response, Router, Static
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns

comptime ROOT = "/tmp/mojo-http-static-test/public"
comptime OUTSIDE = "/tmp/mojo-http-static-test/outside.txt"
comptime BIG = 300_000


def api(req: Request, res: Response):
    res.text("api")


def big_byte(i: Int) -> UInt8:
    return UInt8((i * 7 + i // 256) & 0xFF)


def setup() raises:
    teardown()
    makedirs(ROOT + "/sub")
    makedirs(ROOT + "/empty")
    with open(ROOT + "/index.html", "w") as f:
        f.write("<h1>home</h1>")
    with open(ROOT + "/a.txt", "w") as f:
        f.write("hello, file")
    with open(ROOT + "/sub/b.css", "w") as f:
        f.write("body{}")
    with open(ROOT + "/.secret", "w") as f:
        f.write("no")
    with open(OUTSIDE, "w") as f:
        f.write("outside")
    var big = List[UInt8](capacity=BIG)
    for i in range(BIG):
        big.append(big_byte(i))
    with open(ROOT + "/big.bin", "w") as f:
        f.write_bytes(Span(big))
    symlink(OUTSIDE, ROOT + "/link.txt")


def teardown():
    for p in [ROOT + "/index.html", ROOT + "/a.txt", ROOT + "/sub/b.css", ROOT + "/.secret", ROOT + "/big.bin", ROOT + "/link.txt", OUTSIDE]:
        try:
            remove(p)
        except:
            pass
    for d in [ROOT + "/sub", ROOT + "/empty", ROOT, "/tmp/mojo-http-static-test"]:
        try:
            rmdir(d)
        except:
            pass


def start() raises -> HttpServer:
    var r = Router()
    r.get("/api", api)
    return HttpServer.start(Static(r^, ROOT, cache_control="max-age=60"), "127.0.0.1", 0, workers=2)


# ------------------------------------------------------------ client side

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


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
def take_bytes(addr: Int) -> List[UInt8]:
    var p = BufPtr(unsafe_from_address=addr)
    var out = List[UInt8](capacity=p[].readable())
    var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p[].read_ptr())
    for i in range(p[].readable()):
        out.append(q[unsafe_offset=i])
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return out^


__async def exchange(port: Int, p: Int, n: Int) -> List[UInt8]:
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return List[UInt8]()
    _ = __await c.stream.write_all(p, n)
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_bytes(buf)
        buf_commit(buf, r.n)


@fieldwise_init
struct Resp(Copyable, Movable):
    var head: String
    var body: List[UInt8]

    def text(self) -> String:
        return String(unsafe_from_utf8=Span(self.body))

    def field(self, name: StringSpan) -> String:
        var key = String("\r\n", name, ": ")
        var i = self.head.find(key)
        if i < 0:
            return "MISSING"
        var j = self.head.find("\r\n", i + 2)
        return String(self.head[byte = i + key.byte_length() : j])


def get(port: Int, req: String) -> Resp:
    var rt = Runtime()
    var raw = rt.block_on(exchange(port, Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    var end = -1
    for i in range(len(raw) - 3):
        if raw[i] == 13 and raw[i + 1] == 10 and raw[i + 2] == 13 and raw[i + 3] == 10:
            end = i
            break
    if end < 0:
        return Resp(String(unsafe_from_utf8=Span(raw)), List[UInt8]())
    var body = List[UInt8](capacity=len(raw) - end - 4)
    for i in range(end + 4, len(raw)):
        body.append(raw[i])
    return Resp(String(unsafe_from_utf8=Span(raw)[0 : end + 2]), body^)


def req(method: StringSpan, path: StringSpan, extra: StringSpan = "") -> String:
    return String(method, " ", path, " HTTP/1.1\r\nHost: t\r\nConnection: close\r\n", extra, "\r\n")


# ------------------------------------------------------------------ tests


def test_files_and_fields() raises:
    setup()
    var server = start()
    var p = server.port()
    var a = get(p, req("GET", "/a.txt"))
    var home = get(p, req("GET", "/"))
    var css = get(p, req("GET", "/sub/b.css"))
    var api_ = get(p, req("GET", "/api"))
    var big = get(p, req("GET", "/big.bin"))
    var head = get(p, req("HEAD", "/big.bin"))
    server.stop()
    _ = server.join()
    teardown()
    assert_true(a.head.startswith("HTTP/1.1 200 OK"), a.head)
    assert_equal(a.text(), "hello, file")
    assert_equal(a.field("Content-Type"), "text/plain; charset=utf-8")
    assert_equal(a.field("Content-Length"), "11")
    assert_equal(a.field("Cache-Control"), "max-age=60")
    assert_equal(a.field("Accept-Ranges"), "bytes")
    assert_true(a.field("ETag").startswith('W/"') and a.field("Last-Modified").endswith(" GMT"), a.head)
    assert_true(a.head.find("Transfer-Encoding") == -1, a.head)
    assert_equal(home.text(), "<h1>home</h1>")
    assert_equal(home.field("Content-Type"), "text/html; charset=utf-8")
    assert_equal(css.field("Content-Type"), "text/css; charset=utf-8")
    assert_equal(api_.text(), "api")
    assert_equal(big.field("Content-Type"), "application/octet-stream")
    assert_equal(len(big.body), BIG)
    var same = True
    for i in range(BIG):
        if big.body[i] != big_byte(i):
            same = False
            break
    assert_true(same, "big.bin differs")
    assert_equal(head.field("Content-Length"), String(BIG))
    assert_equal(len(head.body), 0)


def test_conditional_and_ranges() raises:
    setup()
    var server = start()
    var p = server.port()
    var first = get(p, req("GET", "/big.bin"))
    var etag = first.field("ETag")
    var modified = first.field("Last-Modified")
    var inm = get(p, req("GET", "/big.bin", String('If-None-Match: "other", ', etag, "\r\n")))
    var ims = get(p, req("GET", "/big.bin", String("If-Modified-Since: ", modified, "\r\n")))
    var mid = get(p, req("GET", "/big.bin", "Range: bytes=100-199\r\n"))
    var suffix = get(p, req("GET", "/big.bin", "Range: bytes=-10\r\n"))
    var open_end = get(p, req("GET", "/big.bin", "Range: bytes=299990-\r\n"))
    var past = get(p, req("GET", "/big.bin", "Range: bytes=400000-\r\n"))
    var several = get(p, req("GET", "/big.bin", "Range: bytes=0-1,5-6\r\n"))
    var stale = get(p, req("GET", "/big.bin", "Range: bytes=0-9\r\nIf-Range: \"stale\"\r\n"))
    var by_etag = get(p, req("GET", "/big.bin", String("Range: bytes=0-9\r\nIf-Range: ", etag, "\r\n")))
    var by_date = get(p, req("GET", "/big.bin", String("Range: bytes=0-9\r\nIf-Range: ", modified, "\r\n")))
    var strong = get(p, req("GET", "/big.bin", String("If-None-Match: ", String(etag[byte=2:]), "\r\n")))
    server.stop()
    _ = server.join()
    teardown()
    assert_true(inm.head.startswith("HTTP/1.1 304 "), inm.head)
    assert_equal(len(inm.body), 0)
    assert_true(ims.head.startswith("HTTP/1.1 304 "), ims.head)
    assert_true(mid.head.startswith("HTTP/1.1 206 "), mid.head)
    assert_equal(mid.field("Content-Range"), "bytes 100-199/300000")
    assert_equal(len(mid.body), 100)
    assert_true(mid.body[0] == big_byte(100) and mid.body[99] == big_byte(199))
    assert_equal(suffix.field("Content-Range"), "bytes 299990-299999/300000")
    assert_true(len(suffix.body) == 10 and suffix.body[9] == big_byte(BIG - 1))
    assert_equal(open_end.field("Content-Length"), "10")
    assert_true(past.head.startswith("HTTP/1.1 416 "), past.head)
    assert_equal(past.field("Content-Range"), "bytes */300000")
    assert_true(several.head.startswith("HTTP/1.1 200 ") and len(several.body) == BIG, several.head)
    assert_true(stale.head.startswith("HTTP/1.1 200 ") and len(stale.body) == BIG, stale.head)
    # Weak ETags: never a strong If-Range match (whole file), but a weak
    # If-None-Match match even when the client strips the W/.
    assert_true(etag.startswith('W/"'), etag)
    assert_true(by_etag.head.startswith("HTTP/1.1 200 ") and len(by_etag.body) == BIG, by_etag.head)
    # Nor is a modification time strong for a file that can change (RFC 9110,
    # 8.8.2.2): an exactly matching If-Range date still gets the whole file.
    assert_true(by_date.head.startswith("HTTP/1.1 200 ") and len(by_date.body) == BIG, by_date.head)
    assert_true(strong.head.startswith("HTTP/1.1 304 "), strong.head)


def test_refused_paths_fall_through() raises:
    # Each of these reaches the router, which has no such route: 404 from it.
    setup()
    var server = start()
    var p = server.port()
    var paths: List[String] = [
        "/../outside.txt",
        "/%2e%2e/outside.txt",
        "/sub/../a.txt",
        "/.secret",
        "/sub//b.css",
        "/a.txt%00",
        "/a%2ftxt",
        "/link.txt",
        "/empty/",
        "/nope.txt",
    ]
    var codes = List[String]()
    for k in range(len(paths)):
        codes.append(get(p, req("GET", paths[k])).head)
    var post = get(p, req("POST", "/a.txt", "Content-Length: 0\r\n"))
    server.stop()
    _ = server.join()
    teardown()
    for k in range(len(paths)):
        assert_true(codes[k].startswith("HTTP/1.1 404 "), String(paths[k], ": ", codes[k]))
    assert_true(post.head.startswith("HTTP/1.1 404 "), post.head)


def test_keepalive_across_files() raises:
    setup()
    var server = start()
    var two = String("GET /a.txt HTTP/1.1\r\nHost: t\r\n\r\n") + req("GET", "/sub/b.css")
    var r = get(server.port(), two)
    server.stop()
    _ = server.join()
    teardown()
    var all = r.head + "\r\n" + r.text()
    assert_true(all.find("hello, file") != -1 and all.endswith("body{}"), all)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
