# `Compress` (mojo_http/http/compress.mojo): which responses are gzipped
# and which aren't, the fields that go with it, and the bodies decoded
# back; then the Accept-Encoding and Content-Type rules on their own.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.compress import INFLATE_OK, Gzip
from std.os import makedirs, remove, rmdir

from mojo_http.http import Compress, HttpServer, Request, Response, Router, Static, Stream
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.compress import _eligible, _qualities, accepts_gzip, coding_q, compressible_type
from mojo_http.http.response import ResponseFields
from mojo_http.http.server import Conn
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns


def json_body() -> String:
    var s = String("{\"items\":[")
    for i in range(60):
        if i > 0:
            s += ","
        s += String("{\"id\":", i, ",\"name\":\"Item ", i, "\",\"category\":\"electronics\",\"active\":true}")
    return s + "]}"


def noise(n: Int) -> List[UInt8]:
    """Bytes of every value in no pattern: no smaller for coding."""
    var out = List[UInt8](capacity=n)
    var x = 7
    for _ in range(n):
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        out.append(UInt8((x >> 16) & 0xFF))
    return out^


def h_json(req: Request, res: Response):
    res.header("Content-Type", "application/json")
    res.text(json_body())


def h_small(req: Request, res: Response):
    res.header("Content-Type", "application/json")
    res.text("{\"ok\":true}")


def h_png(req: Request, res: Response):
    res.header("Content-Type", "image/png")
    res.text(json_body())


def h_coded(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.header("Content-Encoding", "br")
    res.text(json_body())


def h_no_transform(req: Request, res: Response):
    res.header("Content-Type", "text/html; charset=utf-8")
    res.header("Cache-Control", "public, no-transform")
    res.text(json_body())


def h_etag(req: Request, res: Response):
    res.header("Content-Type", "text/html; charset=utf-8")
    res.header("ETag", "\"v1\"")
    res.text(json_body())


def h_noise(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.write_bytes(Span(noise(4000)))


def piece(i: Int) -> String:
    return String("{\"event\":", i, ",\"kind\":\"tick\",\"note\":\"the same words again and again\"}\n")


def all_pieces() -> String:
    var s = String()
    for i in range(3):
        s += piece(i)
    return s^


__async def h_events(req: Request, res: Response) -> Int:
    res.header("Content-Type", "application/x-ndjson")
    var i = 0  # no `for` around an await (docs/ASYNC-ENVELOPE.md)
    while i < 3:
        if __await res.send(piece(i)) != 0:
            return 1
        i += 1
    return 0


__async def ticker(s: Stream) -> Int:
    var i = 0
    while i < 3:
        if __await s.send(piece(i)) != 0:
            return 1
        i += 1
    return 0


def h_produce(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.stream[ticker]()


__async def h_declared(req: Request, res: Response) -> Int:
    res.header("Content-Type", "text/plain")
    res.content_length(all_pieces().byte_length())
    var i = 0  # no `for` around an await (docs/ASYNC-ENVELOPE.md)
    while i < 3:
        if __await res.send(piece(i)) != 0:
            return 1
        i += 1
    return 0


comptime STATIC_ROOT = "/tmp/mojo-http-compress-test"


def start() raises -> HttpServer:
    try:
        makedirs(STATIC_ROOT)
    except:
        pass
    with open(STATIC_ROOT + "/page.html", "w") as f:
        f.write(json_body())
    var r = Router()
    r.get[h_events]("/events")
    r.get("/produce", h_produce)
    r.get[h_declared]("/declared")
    r.get("/json", h_json)
    r.get("/small", h_small)
    r.get("/png", h_png)
    r.get("/coded", h_coded)
    r.get("/no-transform", h_no_transform)
    r.get("/etag", h_etag)
    r.get("/noise", h_noise)
    return HttpServer.start(Compress(Static(r^, STATIC_ROOT, prefix="/files/"), level=4, min_size=256), "127.0.0.1", 0, workers=1)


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
        var i = self.head.find(key).or_else(-1)
        if i < 0:
            return "MISSING"
        var j = self.head.find("\r\n", i + 2).or_else(-1)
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


def req(method: StringSpan, path: StringSpan, accept: StringSpan = "") -> String:
    var extra = String("Accept-Encoding: ", accept, "\r\n") if accept.byte_length() > 0 else String()
    return String(method, " ", path, " HTTP/1.1\r\nHost: t\r\nConnection: close\r\n", extra, "\r\n")


def dechunk(body: List[UInt8]) -> List[UInt8]:
    """A chunked body's data (RFC 9112 7.1), or empty if it's malformed."""
    var out = List[UInt8]()
    var i = 0
    while i < len(body):
        var size = 0
        while i < len(body) and body[i] != 13:
            var d = Int(body[i])
            size = size * 16 + (d - 48 if d <= 57 else (d | 32) - 87)
            i += 1
        i += 2
        if size == 0:
            return out^
        for k in range(size):
            out.append(body[i + k])
        i += size + 2
    return List[UInt8]()


def as_text(b: ByteBuf) -> String:
    """By reference, so `b` lives while it's read (runtime finding R3)."""
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr())
    var s = String(capacity_bytes=b.readable())
    for i in range(b.readable()):
        s += chr(Int(p[unsafe_offset=i]))
    return s^


def gunzip(body: List[UInt8]) -> String:
    """The decoded body, or "REFUSED"."""
    var g = Gzip()
    var out = ByteBuf(256)
    if g.decompress(Int(body.unsafe_ptr()), len(body), out, 1 << 24) != INFLATE_OK:
        return "REFUSED"
    return as_text(out)


# ------------------------------------------------------------------ tests


def test_gzipped_when_accepted() raises:
    var server = start()
    var port = server.port()
    var a = get(port, req("GET", "/json", "gzip, deflate, br"))
    var plain = get(port, req("GET", "/json"))
    var head = get(port, req("HEAD", "/json", "gzip"))
    server.stop()
    _ = server.join()
    assert_true(a.head.startswith("HTTP/1.1 200"), a.head)
    assert_equal(a.field("Content-Encoding"), "gzip")
    assert_equal(a.field("Vary"), "Accept-Encoding")
    assert_equal(a.field("Content-Length"), String(len(a.body)))
    assert_true(len(a.body) < json_body().byte_length() // 3, String(len(a.body)))
    assert_equal(gunzip(a.body), json_body())
    # Without Accept-Encoding: the body as it is, and still Vary.
    assert_equal(plain.field("Content-Encoding"), "MISSING")
    assert_equal(plain.field("Vary"), "Accept-Encoding")
    assert_equal(plain.text(), json_body())
    # A HEAD gets its GET's fields.
    assert_equal(head.field("Content-Encoding"), "gzip")
    assert_equal(head.field("Content-Length"), String(len(a.body)))
    assert_equal(len(head.body), 0)


def test_accept_encoding_negotiation() raises:
    var server = start()
    var port = server.port()
    var cases = [
        ("gzip;q=0", False),
        ("*", True),
        ("br, gzip;q=0.5", True),
        ("identity", False),
        ("*;q=0", False),
        ("deflate", False),
        ("GZIP", True),
        ("*, gzip;q=0", False),
    ]
    for c in cases:
        var r = get(port, req("GET", "/json", c[0]))
        var coded = r.field("Content-Encoding") == "gzip"
        assert_equal(coded, c[1], c[0])
    server.stop()
    _ = server.join()


def test_left_alone() raises:
    var server = start()
    var port = server.port()
    var small = get(port, req("GET", "/small", "gzip"))
    var png = get(port, req("GET", "/png", "gzip"))
    var coded = get(port, req("GET", "/coded", "gzip"))
    var keep = get(port, req("GET", "/no-transform", "gzip"))
    var noisy = get(port, req("GET", "/noise", "gzip"))
    var etag = get(port, req("GET", "/etag", "gzip"))
    server.stop()
    _ = server.join()
    # Under min_size, or a type that doesn't compress: no Vary either.
    assert_equal(small.field("Content-Encoding"), "MISSING")
    assert_equal(small.field("Vary"), "MISSING")
    assert_equal(png.field("Content-Encoding"), "MISSING")
    assert_equal(png.field("Vary"), "MISSING")
    # The handler's own coding, and no-transform.
    assert_equal(coded.field("Content-Encoding"), "br")
    assert_equal(coded.text(), json_body())
    assert_equal(keep.field("Content-Encoding"), "MISSING")
    # No smaller: sent as it is, but it varies.
    assert_equal(noisy.field("Content-Encoding"), "MISSING")
    assert_equal(noisy.field("Vary"), "Accept-Encoding")
    assert_equal(len(noisy.body), 4000)
    # A strong ETag is weakened on the coded body.
    assert_equal(etag.field("Content-Encoding"), "gzip")
    assert_equal(etag.field("ETag"), "W/\"v1\"")
    assert_equal(gunzip(etag.body), json_body())


def test_streams_gzipped_as_they_go() raises:
    var server = start()
    var port = server.port()
    var events = get(port, req("GET", "/events", "gzip"))
    var plain = get(port, req("GET", "/events"))
    var produced = get(port, req("GET", "/produce", "gzip"))
    var head = get(port, req("HEAD", "/events", "gzip"))
    var declared = get(port, req("GET", "/declared", "gzip"))
    var file = get(port, req("GET", "/files/page.html", "gzip"))
    server.stop()
    _ = server.join()
    # An async handler's sends, chunked, each piece coded as it went.
    assert_equal(events.field("Content-Encoding"), "gzip")
    assert_equal(events.field("Transfer-Encoding"), "chunked")
    assert_equal(events.field("Vary"), "Accept-Encoding")
    assert_equal(gunzip(dechunk(events.body)), all_pieces())
    assert_equal(plain.field("Content-Encoding"), "MISSING")
    assert_equal(String(unsafe_from_utf8=Span(dechunk(plain.body))), all_pieces())
    # A producer's (`Response.stream`).
    assert_equal(produced.field("Content-Encoding"), "gzip")
    assert_equal(gunzip(dechunk(produced.body)), all_pieces())
    # HEAD: a GET's fields, no body.
    assert_equal(head.field("Content-Encoding"), "gzip")
    assert_equal(len(head.body), 0)
    # A declared length, and a file: left as they are.
    assert_equal(declared.field("Content-Encoding"), "MISSING")
    assert_equal(declared.text(), all_pieces())
    assert_equal(file.field("Content-Encoding"), "MISSING")
    assert_equal(file.text(), json_body())
    try:
        remove(STATIC_ROOT + "/page.html")
        rmdir(STATIC_ROOT)
    except:
        pass


def ae(text: StringSpan) -> Bool:
    return accepts_gzip(Int(text.unsafe_ptr()), text.byte_length())


def q(text: StringSpan, coding: StringSpan) -> Int:
    return coding_q(Int(text.unsafe_ptr()), text.byte_length(), coding)


def test_qualities_together() raises:
    var terms: List[String] = [
        "", "br", " BR ;q=0.3", "br;q=0", "*", "*;q=0.02", "gzip", "GZIP;Q=1.000",
        "gzip;q=0", "gzip;q=bad", "gzip;v=2; q=0.234", "x-gzip", "deflate",
    ]
    for a in terms:
        for b in terms:
            for c in terms:
                var offer = String(a, ", ", b, ",", c)
                var qb, qg = _qualities[True](Int(offer.unsafe_ptr()), offer.byte_length(), "br", "gzip")
                assert_equal(qb, q(offer, "br"), offer)
                assert_equal(qg, q(offer, "gzip"), offer)


def ct(text: StringSpan) -> Bool:
    return compressible_type(Int(text.unsafe_ptr()), text.byte_length())


def _can_code(fields: StringSpan) -> Bool:
    var c = Conn(0, 0, 0, 0)
    c.status = 200
    c.declared_len = -1
    c.resp_headers.append_str(fields)
    return _eligible(c)


def test_first_occurrence_and_later_vetoes() raises:
    assert_false(_can_code(""))
    assert_false(_can_code("Content-Type: image/png\r\nContent-Type: text/plain\r\n"))
    assert_true(_can_code("Content-Type: text/plain\r\nContent-Type: image/png\r\n"))
    assert_false(_can_code("Content-Type: application/json\r\nCache-Control: No-Transform\r\n"))
    assert_false(_can_code("Cache-Control: private\r\nContent-Type: text/html\r\nCONTENT-ENCODING: br\r\n"))
    assert_true(_can_code("A: b:c\r\nCoNtEnT-TyPe: \t application/JSON ; charset=utf-8\r\n"))
    assert_true(_can_code("Cache-Control: public\r\nCache-Control: no-transform\r\nContent-Type: text/html\r\n"))


def test_response_line_boundaries() raises:
    for n in range(1, 50):
        var name = String()
        for _ in range(n):
            name += "a"
        var buf = ByteBuf(0)
        buf.append_str(name)
        buf.append_str(":  \t")
        buf.append_str(name)
        buf.append_str(":b \t\r\nEmpty: \t \r\nEnd: x\r\n")
        var fields = ResponseFields(buf.read_ptr(), buf.readable())
        assert_true(fields.next())
        assert_equal(fields.name_len, n)
        assert_equal(fields.value - fields.name, n + 4)
        assert_equal(fields.value_len, n + 2)
        assert_true(fields.next())
        assert_equal(fields.name_len, 5)
        assert_equal(fields.value_len, 0)
        assert_true(fields.next())
        assert_equal(fields.name_len, 3)
        assert_equal(fields.value_len, 1)
        assert_false(fields.next())
        _ = buf^


def test_rules() raises:
    assert_true(ae("gzip"))
    assert_true(ae(" gzip ; q=1.0 , br"))
    assert_true(ae("x-gzip"))
    assert_true(ae("gzip;q=0.001"))
    assert_false(ae("gzip;q=0.000"))
    assert_false(ae("gzip; q=0"))
    assert_false(ae(""))
    assert_false(ae("br, zstd"))
    assert_equal(q("br;q=1, gzip;q=0.8", "br"), 1000)
    assert_equal(q("br;q=1, gzip;q=0.8", "gzip"), 800)
    assert_equal(q("gzip", "br"), 0)
    assert_equal(q("", "br"), 0)
    assert_equal(q("*", "br"), 1000)
    assert_equal(q("*;q=0.5, gzip", "br"), 500)
    assert_equal(q("*;q=0.5, gzip", "gzip"), 1000)
    assert_equal(q("br;q=0, *", "br"), 0)
    assert_equal(q(" BR ; Q=0.25 ", "br"), 250)
    assert_equal(q("br;q=0.1239", "br"), 123)
    assert_equal(q("br;level=5;q=0.7", "br"), 700)
    assert_equal(q("br;q=2", "br"), 0)
    assert_equal(q("br;q=", "br"), 0)
    assert_true(ct("application/json"))
    assert_true(ct("text/html; charset=utf-8"))
    assert_true(ct("application/problem+json"))
    assert_true(ct("image/svg+xml"))
    assert_true(ct("APPLICATION/JAVASCRIPT"))
    assert_false(ct("image/png"))
    assert_false(ct("application/octet-stream"))
    assert_false(ct("video/mp4"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
