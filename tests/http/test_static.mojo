# Static files (`mojo_http/http/static.mojo`) over HTTP/1.1: a fixture
# directory with text, a nested stylesheet, a 300 kB binary, a dotfile and
# a symlink pointing outside it; raw TCP clients as in test_app.mojo. The
# cases run with the worker's cache holding the files, holding only the
# small ones, and holding none.

from std.ffi import external_call, c_int
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import getenv, makedirs, remove, rmdir, symlink
from std.os.path import exists
from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.time import sleep

from mojo_http.http import HttpServer, Request, Response, Router, Static
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.static import DEFAULT_CACHE_BYTES, DEFAULT_CACHE_FILE_MAX, content_type
from mojo_http.net import connect
from mojo_http.platform.fs import FileInfo, close_file, descriptor_under, open_read, path_info, real_path
from mojo_http.runtime import Runtime, now_ns

comptime ROOT = "/tmp/mojo-http-static-test/public"
comptime OUTSIDE = "/tmp/mojo-http-static-test/outside.txt"
comptime ELSEWHERE = "/tmp/mojo-http-static-test/elsewhere"
"""A directory on no served file's path."""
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
    for p in [
        ROOT + "/index.html",
        ROOT + "/a.txt",
        ROOT + "/sub/b.css",
        ROOT + "/.secret",
        ROOT + "/big.bin",
        ROOT + "/link.txt",
        ROOT + "/alias.txt",
        ROOT + "/tmp.txt",
        ROOT + "/app.js",
        ROOT + "/app.js.br",
        ROOT + "/app.js.gz",
        ROOT + "/only.js.gz",
        ROOT + "/sub/c.txt",
        ROOT + "/sub/c.txt.br",
        ROOT + "/sub.old/b.css",
        ROOT + "/sub.old/c.txt",
        ROOT + "/sub.old/c.txt.br",
        ROOT + "/a.txt.br",
        ROOT + "/swap.txt",
        ELSEWHERE + "/swap.txt",
        ELSEWHERE + "/x.txt",
        ELSEWHERE + "/early",
        ELSEWHERE + "/late",
        ELSEWHERE + "/twin",
        OUTSIDE,
    ]:
        try:
            remove(p)
        except:
            pass
    for d in [ROOT + "/sub", ROOT + "/sub.old", ROOT + "/empty", ROOT, ELSEWHERE, "/tmp/mojo-http-static-test"]:
        try:
            rmdir(d)
        except:
            pass


def start(
    cache_bytes: Int = DEFAULT_CACHE_BYTES, cache_file_max: Int = DEFAULT_CACHE_FILE_MAX, workers: Int = 2
) raises -> HttpServer:
    var r = Router()
    r.get("/api", api)
    var site = Static(r^, ROOT, cache_control="max-age=60", cache_bytes=cache_bytes, cache_file_max=cache_file_max)
    return HttpServer.start(site^, "127.0.0.1", 0, workers=workers)


def start_precompressed() raises -> HttpServer:
    var r = Router()
    r.get("/api", api)
    return HttpServer.start(Static(r^, ROOT, precompressed=True), "127.0.0.1", 0, workers=1)


def write_file(path: String, text: StringSpan) raises:
    with open(path, "w") as f:
        f.write(text)


def _cstr(s: StringSpan) -> List[UInt8]:
    var z = List[UInt8](capacity=s.byte_length() + 1)
    for b in s.as_bytes():
        z.append(b)
    z.append(0)
    return z^


def _rename_z(a: List[UInt8], b: List[UInt8]) -> Int:
    """By reference, so the names live through the call (runtime finding R3)."""
    return Int(external_call["rename", c_int](a.unsafe_ptr(), b.unsafe_ptr()))


def rename(src: String, dst: String) raises:
    if _rename_z(_cstr(src), _cstr(dst)) != 0:
        raise Error("rename failed: ", src)


def _link_z(a: List[UInt8], b: List[UInt8]) -> Int:
    return Int(external_call["link", c_int](a.unsafe_ptr(), b.unsafe_ptr()))


def hard_link(src: String, dst: String) raises:
    """A second name, `dst`, for the file at `src`."""
    if _link_z(_cstr(src), _cstr(dst)) != 0:
        raise Error("link failed: ", src)


def _utimens_z(z: List[UInt8], times: List[Int]) -> Int:
    comptime at_fdcwd = -2 if CompilationTarget.is_macos() else -100
    return Int(external_call["utimensat", c_int](c_int(at_fdcwd), z.unsafe_ptr(), times.unsafe_ptr(), c_int(0)))


def set_mtime(path: String, info: FileInfo) raises:
    """Give the file `info`'s modification time (and access time), as
    `cp -p` or `touch -r` would."""
    var times: List[Int] = [info.mtime, info.mtime_ns, info.mtime, info.mtime_ns]
    if _utimens_z(_cstr(path), times) != 0:
        raise Error("utimensat failed: ", path)


def stat(path: String) raises -> FileInfo:
    var info = FileInfo.empty()
    if not path_info(path, info):
        raise Error("stat failed: ", path)
    return info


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


def files_and_fields(cache_bytes: Int, cache_file_max: Int) raises:
    setup()
    var server = start(cache_bytes, cache_file_max)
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


def conditional_and_ranges(cache_bytes: Int, cache_file_max: Int) raises:
    setup()
    var server = start(cache_bytes, cache_file_max)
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


def test_files_and_fields() raises:
    files_and_fields(DEFAULT_CACHE_BYTES, DEFAULT_CACHE_FILE_MAX)


def test_files_and_fields_big_from_disk() raises:
    files_and_fields(DEFAULT_CACHE_BYTES, 1000)


def test_files_and_fields_uncached() raises:
    files_and_fields(0, DEFAULT_CACHE_FILE_MAX)


def test_conditional_and_ranges() raises:
    conditional_and_ranges(DEFAULT_CACHE_BYTES, DEFAULT_CACHE_FILE_MAX)


def test_conditional_and_ranges_from_disk() raises:
    conditional_and_ranges(0, DEFAULT_CACHE_FILE_MAX)


def follows_the_disk(cache_bytes: Int) raises:
    """The cache answers for the file on disk now: replaced by a rename
    (even with its old modification time, as HttpArena's probe puts it
    back), rewritten in place under its old modification time, a symlink
    retargeted, the file gone and back. One worker, so one cache sees it
    all."""
    setup()
    symlink(ROOT + "/a.txt", ROOT + "/alias.txt")
    var server = start(cache_bytes, DEFAULT_CACHE_FILE_MAX, workers=1)
    var p = server.port()
    var first = get(p, req("GET", "/a.txt"))
    var again = get(p, req("GET", "/a.txt"))
    var old = stat(ROOT + "/a.txt")
    write_file(ROOT + "/tmp.txt", "HELLO, FILE")  # the same length
    set_mtime(ROOT + "/tmp.txt", old)
    rename(ROOT + "/tmp.txt", ROOT + "/a.txt")
    var renamed = get(p, req("GET", "/a.txt"))
    sleep(0.05)  # past the file system's coarsest change-time tick
    var before = stat(ROOT + "/a.txt")
    write_file(ROOT + "/a.txt", "hello, FILE")
    set_mtime(ROOT + "/a.txt", before)
    var rewritten = get(p, req("GET", "/a.txt"))
    var alias = get(p, req("GET", "/alias.txt"))
    remove(ROOT + "/alias.txt")
    symlink(ROOT + "/sub/b.css", ROOT + "/alias.txt")
    var retargeted = get(p, req("GET", "/alias.txt"))
    remove(ROOT + "/a.txt")
    var gone = get(p, req("GET", "/a.txt"))
    write_file(ROOT + "/a.txt", "back")
    var back = get(p, req("GET", "/a.txt"))
    server.stop()
    _ = server.join()
    teardown()
    assert_equal(first.text(), "hello, file")
    assert_equal(again.text(), "hello, file")
    assert_equal(renamed.field("Content-Length"), "11")
    assert_equal(renamed.text(), "HELLO, FILE")
    assert_equal(rewritten.text(), "hello, FILE")
    assert_equal(alias.text(), "hello, FILE")
    assert_equal(alias.field("Content-Type"), "text/plain; charset=utf-8")
    assert_equal(retargeted.text(), "body{}")
    assert_equal(retargeted.field("Content-Type"), "text/plain; charset=utf-8")  # by the name asked for
    assert_true(gone.head.startswith("HTTP/1.1 404 "), gone.head)
    assert_equal(gone.text(), "404 Not Found\n")
    assert_equal(back.text(), "back")


def test_follows_the_disk() raises:
    follows_the_disk(DEFAULT_CACHE_BYTES)


def test_follows_the_disk_uncached() raises:
    follows_the_disk(0)


def test_follows_the_disk_along_the_path() raises:
    """What a worker learns without a `stat` (on Linux it watches the
    directories, and skips them while nothing happens) still follows the
    disk: a twin that wasn't there appears, a parent directory is swapped
    for another (whose files are then watched in their turn: a later edit
    there is seen too), and every answer in between comes from the cache."""
    setup()
    write_file(ROOT + "/sub/c.txt", "old c")
    var server = start_precompressed()
    var p = server.port()
    var br = "Accept-Encoding: br\r\n"
    var plain = get(p, req("GET", "/sub/c.txt", br))
    var plain_again = get(p, req("GET", "/sub/c.txt", br))
    write_file(ROOT + "/sub/c.txt.br", "BR-C")
    var twin = get(p, req("GET", "/sub/c.txt", br))
    var twin_again = get(p, req("GET", "/sub/c.txt", br))
    rename(ROOT + "/sub", ROOT + "/sub.old")
    makedirs(ROOT + "/sub")
    write_file(ROOT + "/sub/c.txt", "new c")
    var swapped = get(p, req("GET", "/sub/c.txt", br))
    var swapped_again = get(p, req("GET", "/sub/c.txt"))
    write_file(ROOT + "/sub/c.txt", "newer")
    var edited = get(p, req("GET", "/sub/c.txt", br))
    write_file(ROOT + "/sub.old/c.txt", "moved away")
    var unmoved = get(p, req("GET", "/sub/c.txt"))
    server.stop()
    _ = server.join()
    teardown()
    assert_equal(plain.text(), "old c")
    assert_equal(plain_again.text(), "old c")
    assert_equal(twin.text(), "BR-C")
    assert_equal(twin.field("Content-Encoding"), "br")
    assert_equal(twin_again.text(), "BR-C")
    assert_equal(swapped.text(), "new c")
    assert_equal(swapped.field("Content-Encoding"), "MISSING")
    assert_equal(swapped_again.text(), "new c")
    assert_equal(edited.text(), "newer")
    assert_equal(unmoved.text(), "newer")


def follows_another_link(cache_bytes: Int) raises:
    """A file changed through a hard link in a directory that isn't on its
    path, which no directory's watch hears of: a link that was there before
    the file was first served, one made afterwards, and one to a twin.
    Nothing else happens under the root meanwhile, so nothing else prompts
    a check."""
    setup()
    makedirs(ELSEWHERE)
    write_file(ROOT + "/a.txt.br", "BR-ONE")
    hard_link(ROOT + "/a.txt", ELSEWHERE + "/early")
    var r = Router()
    r.get("/api", api)
    var site = Static(r^, ROOT, precompressed=True, cache_bytes=cache_bytes)
    var server = HttpServer.start(site^, "127.0.0.1", 0, workers=1)
    var p = server.port()
    var br = "Accept-Encoding: br\r\n"
    var first = get(p, req("GET", "/a.txt"))
    var css = get(p, req("GET", "/sub/b.css"))
    var twin = get(p, req("GET", "/a.txt", br))
    var again = get(p, req("GET", "/a.txt"))
    write_file(ELSEWHERE + "/early", "changed by its other name")
    var early = get(p, req("GET", "/a.txt"))
    var early_again = get(p, req("GET", "/a.txt"))
    hard_link(ROOT + "/sub/b.css", ELSEWHERE + "/late")
    write_file(ELSEWHERE + "/late", "p{margin:0}")
    var late = get(p, req("GET", "/sub/b.css"))
    hard_link(ROOT + "/a.txt.br", ELSEWHERE + "/twin")
    write_file(ELSEWHERE + "/twin", "BR-TWO, longer")
    var twin_late = get(p, req("GET", "/a.txt", br))
    server.stop()
    _ = server.join()
    teardown()
    assert_equal(first.text(), "hello, file")
    assert_equal(css.text(), "body{}")
    assert_equal(twin.text(), "BR-ONE")
    assert_equal(again.text(), "hello, file")
    assert_equal(early.text(), "changed by its other name")
    assert_equal(early.field("Content-Length"), "25")
    assert_equal(early_again.text(), "changed by its other name")
    assert_equal(late.text(), "p{margin:0}")
    assert_equal(twin_late.text(), "BR-TWO, longer")
    assert_equal(twin_late.field("Content-Encoding"), "br")


def test_follows_the_disk_through_another_link() raises:
    follows_another_link(DEFAULT_CACHE_BYTES)


def test_follows_the_disk_through_another_link_uncached() raises:
    follows_another_link(0)


def test_an_empty_root_serves_nothing() raises:
    """A root that was never set (an unset variable's empty string) is no
    root. Nothing is served from it, where every path on the machine once
    was: "" before each "/"."""
    setup()
    var r = Router()
    r.get("/api", api)
    var server = HttpServer.start(Static(r^, ""), "127.0.0.1", 0, workers=1)
    var p = server.port()
    var outside = get(p, req("GET", OUTSIDE))  # the file's own absolute path
    var routed = get(p, req("GET", "/api"))
    server.stop()
    _ = server.join()
    teardown()
    assert_true(outside.head.startswith("HTTP/1.1 404 "), outside.head)
    assert_equal(routed.text(), "api")


def test_a_descriptor_is_held_to_the_root() raises:
    """`descriptor_under` goes by the file that was opened, not by the name
    it was opened by: a name inside the root that leads outside it gives a
    descriptor that is outside it."""
    setup()
    makedirs(ELSEWHERE)
    write_file(ELSEWHERE + "/x.txt", "elsewhere")
    var root = real_path(ROOT)
    var inside = open_read(root + "/a.txt")
    var nested = open_read(root + "/sub/b.css")
    var by_link = open_read(root + "/link.txt")  # a symlink to OUTSIDE
    var outside = open_read(real_path(ELSEWHERE) + "/x.txt")
    var results: List[Bool] = [
        descriptor_under(inside, root),
        descriptor_under(nested, root),
        descriptor_under(nested, root + "/sub"),
        descriptor_under(inside, "/"),
        descriptor_under(by_link, root),
        descriptor_under(outside, root),
        descriptor_under(inside, root + "/sub"),
        # "…/public/a.txt" begins with "…/pub", which is not a directory above it.
        descriptor_under(inside, String(root[byte = 0 : root.byte_length() - 3])),
        descriptor_under(inside, ""),
        descriptor_under(-1, root),
    ]
    for fd in [inside, nested, by_link, outside]:
        assert_true(fd >= 0)
        close_file(fd)
    teardown()
    for i in range(4):
        assert_true(results[i], String("case ", i))
    for i in range(4, len(results)):
        assert_false(results[i], String("case ", i))


def _exchange_z(a: List[UInt8], b: List[UInt8]) -> Int:
    """renameat2 with RENAME_EXCHANGE: the two entries change places, atomically."""
    return Int(external_call["renameat2", c_int](c_int(-100), a.unsafe_ptr(), c_int(-100), b.unsafe_ptr(), UInt32(2)))


def swapper(a: String, b: String) -> Int:
    """A child process that makes the entries `a` and `b` change places,
    over and over, until it is killed. Its process id."""
    var za = _cstr(a)
    var zb = _cstr(b)
    var pid = Int(external_call["fork", c_int]())
    if pid == 0:
        while True:
            _ = _exchange_z(za, zb)
    _ = za^
    _ = zb^
    return pid


def never_serves_what_was_swapped_in(cache_bytes: Int) raises:
    """An entry under the root changes places, while it is being asked
    for, with a symlink to a file outside: someone able to write there,
    racing the server's check of the name against its opening of it. A
    request finds the file or finds nothing; it never gets the outside
    file's bytes. One worker; with `cache_bytes` 0 every response opens
    the file again."""
    setup()
    makedirs(ELSEWHERE)
    write_file(ROOT + "/swap.txt", "inside the root")
    symlink(OUTSIDE, ELSEWHERE + "/swap.txt")
    var server = start(cache_bytes, DEFAULT_CACHE_FILE_MAX, workers=1)
    var p = server.port()
    var child = swapper(ROOT + "/swap.txt", ELSEWHERE + "/swap.txt")
    var served = 0
    var refused = 0
    var leaked = 0
    var other = String()
    for _ in range(1500):
        var r = get(p, req("GET", "/swap.txt"))
        if r.text() == "inside the root":
            served += 1
        elif r.head.startswith("HTTP/1.1 404 "):
            refused += 1
        elif r.text() == "outside":
            leaked += 1
        else:
            other = r.head + r.text()
    _ = external_call["kill", c_int](c_int(child), c_int(9))
    var status = c_int(0)
    _ = external_call["waitpid", c_int](c_int(child), Pointer(to=status), c_int(0))
    server.stop()
    _ = server.join()
    teardown()
    assert_true(child > 0)
    assert_equal(leaked, 0)
    assert_equal(other, "")
    assert_equal(served + refused, 1500)


def test_never_serves_what_was_swapped_in() raises:
    comptime if CompilationTarget.is_linux():
        never_serves_what_was_swapped_in(DEFAULT_CACHE_BYTES)


def test_never_serves_what_was_swapped_in_from_disk() raises:
    comptime if CompilationTarget.is_linux():
        never_serves_what_was_swapped_in(0)


def peak_rss() -> Int:
    """The process's peak resident size in bytes (ru_maxrss: bytes on macOS,
    KiB on Linux)."""
    var usage = List[Int](length=18, fill=0)
    _ = external_call["getrusage", Int32](Int32(0), usage.unsafe_ptr())
    comptime if CompilationTarget.is_macos():
        return usage[4]
    return usage[4] * 1024


def test_replaced_files_are_freed() raises:
    """Each replacement drops the cached copy, and each response its
    reference: 100 replacements of a 256 kB file, each served, leave no
    25 MB behind. Not under ASAN, which holds freed memory back."""
    if getenv("ASAN_OPTIONS").byte_length() > 0:
        return
    setup()
    comptime SIZE = 256 * 1024
    var server = start(workers=1)
    var p = server.port()
    var fill = String(capacity_bytes=SIZE)
    for _ in range(SIZE):
        fill += "x"
    write_file(ROOT + "/tmp.txt", fill)
    rename(ROOT + "/tmp.txt", ROOT + "/a.txt")
    _ = get(p, req("GET", "/a.txt"))
    var before = peak_rss()
    var served = 0
    for i in range(100):
        write_file(ROOT + "/tmp.txt", fill)
        rename(ROOT + "/tmp.txt", ROOT + "/a.txt")  # a new inode each time
        var r = get(p, req("GET", "/a.txt", "Range: bytes=0-0\r\n" if i % 2 == 0 else ""))
        if r.head.startswith("HTTP/1.1 20"):
            served += 1
    var grew = peak_rss() - before
    server.stop()
    _ = server.join()
    teardown()
    assert_equal(served, 100)
    assert_true(grew < 8 * 1024 * 1024, String("peak RSS grew ", grew, " bytes"))


def test_precompressed_twins() raises:
    """`precompressed=True`: the twin the client's Accept-Encoding prefers
    (brotli on a tie), with the original's type, its own validators and
    length, and Vary on every response; the original for a range, for a
    client that takes neither, and once a twin is gone."""
    setup()
    write_file(ROOT + "/app.js", "console.log('hi')")
    write_file(ROOT + "/app.js.br", "BR-TWIN")
    write_file(ROOT + "/app.js.gz", "GZIP-TWIN")
    write_file(ROOT + "/only.js.gz", "ORPHAN")
    var server = start_precompressed()
    var p = server.port()
    var arena = get(p, req("GET", "/app.js", "Accept-Encoding: br;q=1, gzip;q=0.8\r\n"))
    var gz = get(p, req("GET", "/app.js", "Accept-Encoding: gzip\r\n"))
    var gz_first = get(p, req("GET", "/app.js", "Accept-Encoding: gzip;q=1, br;q=0.5\r\n"))
    var star = get(p, req("GET", "/app.js", "Accept-Encoding: *\r\n"))
    var refused = get(p, req("GET", "/app.js", "Accept-Encoding: br;q=0, gzip;q=0\r\n"))
    var plain = get(p, req("GET", "/app.js"))
    var ranged = get(p, req("GET", "/app.js", "Accept-Encoding: br\r\nRange: bytes=0-6\r\n"))
    var head = get(p, req("HEAD", "/app.js", "Accept-Encoding: br\r\n"))
    var tag = arena.field("ETag")
    var cached = get(p, req("GET", "/app.js", String("Accept-Encoding: br\r\nIf-None-Match: ", tag, "\r\n")))
    var orphan = get(p, req("GET", "/only.js", "Accept-Encoding: gzip\r\n"))
    remove(ROOT + "/app.js.br")
    var no_br = get(p, req("GET", "/app.js", "Accept-Encoding: br, gzip\r\n"))
    server.stop()
    _ = server.join()
    var off = start()
    write_file(ROOT + "/app.js.br", "BR-TWIN")
    var unasked = get(off.port(), req("GET", "/app.js", "Accept-Encoding: br\r\n"))
    off.stop()
    _ = off.join()
    teardown()
    assert_equal(arena.text(), "BR-TWIN")
    assert_equal(arena.field("Content-Encoding"), "br")
    assert_equal(arena.field("Content-Type"), "text/javascript; charset=utf-8")
    assert_equal(arena.field("Content-Length"), "7")
    assert_equal(arena.field("Vary"), "Accept-Encoding")
    assert_equal(gz.text(), "GZIP-TWIN")
    assert_equal(gz.field("Content-Encoding"), "gzip")
    assert_equal(gz_first.text(), "GZIP-TWIN")
    assert_equal(star.text(), "BR-TWIN")
    assert_equal(refused.text(), "console.log('hi')")
    assert_equal(refused.field("Content-Encoding"), "MISSING")
    assert_equal(refused.field("Vary"), "Accept-Encoding")
    assert_equal(plain.text(), "console.log('hi')")
    assert_true(plain.field("ETag") != tag, tag)
    assert_true(ranged.head.startswith("HTTP/1.1 206 "), ranged.head)
    assert_equal(ranged.text(), "console")
    assert_equal(ranged.field("Content-Encoding"), "MISSING")
    assert_equal(head.field("Content-Length"), "7")
    assert_equal(head.field("Content-Encoding"), "br")
    assert_equal(len(head.body), 0)
    assert_true(cached.head.startswith("HTTP/1.1 304 "), cached.head)
    assert_equal(cached.field("Vary"), "Accept-Encoding")
    assert_true(orphan.head.startswith("HTTP/1.1 404 "), orphan.head)
    assert_equal(no_br.text(), "GZIP-TWIN")
    assert_equal(unasked.text(), "console.log('hi')")
    assert_equal(unasked.field("Vary"), "MISSING")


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


def _named(before: StringSpan, byte: Int) -> String:
    """A file's name that ends in a byte no text ends in."""
    var b = List[UInt8](before.as_bytes())
    b.append(UInt8(byte))
    return String(unsafe_from_utf8=Span(b))


def _odd_root(first: Int) -> String:
    """A directory beside the usual root whose name begins with `first`."""
    var b = List[UInt8]("/tmp/mojo-http-static-test/".as_bytes())
    b.append(UInt8(first))
    b.extend("root".as_bytes())
    return String(unsafe_from_utf8=Span(b))


def _remove_tree(root: String, inner: String):
    """The two files and two directories of an odd root, whichever are there."""
    for path in [inner + "/b.txt", root + "/a.txt"]:
        try:
            remove(path)
        except:
            pass
    for path in [inner, root]:
        try:
            rmdir(path)
        except:
            pass


def test_a_root_whose_path_isnt_utf8() raises:
    # A directory's name is bytes too, the root's own and those above it:
    # the cache watches each directory on a file's path, and names the
    # entry it goes through in those above the root. (That name was a byte
    # slice of the path as text: under a directory whose name begins with
    # a byte no character begins with, the first request for any file
    # ended the server, and this program with it.)
    setup()
    var answers = 0
    for first in [0x80, 0xBF, 0xE2]:
        var root = _odd_root(first)
        var inner = String(root, "/", _named("in", 0xA0))
        # Made under plain names and renamed: `open` and `makedirs` take a
        # path apart as text.
        var plain = String("/tmp/mojo-http-static-test/plain-root")
        _remove_tree(root, inner)  # (what a run that ended here left)
        _remove_tree(plain, plain + "/in")
        _remove_tree(plain, plain + "/" + _named("in", 0xA0))
        makedirs(plain + "/in")
        write_file(plain + "/a.txt", "under an odd name")
        write_file(plain + "/in/b.txt", "and deeper")
        rename(plain + "/in", plain + "/" + _named("in", 0xA0))
        rename(plain, root)
        var r = Router()
        r.get("/api", api)
        var server = HttpServer.start(Static(r^, inner, prefix="/in/"), "127.0.0.1", 0, workers=1)
        var q = Router()
        q.get("/api", api)
        var outer = HttpServer.start(Static(q^, root), "127.0.0.1", 0, workers=1)
        var a = get(outer.port(), req("GET", "/a.txt"))
        var again = get(outer.port(), req("GET", "/a.txt"))
        var b = get(server.port(), req("GET", "/in/b.txt"))
        server.stop()
        _ = server.join()
        outer.stop()
        _ = outer.join()
        _remove_tree(root, inner)
        assert_true(a.head.startswith("HTTP/1.1 200 OK"), a.head)
        assert_equal(a.text(), "under an odd name")
        assert_equal(again.text(), "under an odd name")
        assert_true(b.head.startswith("HTTP/1.1 200 OK"), b.head)
        assert_equal(b.text(), "and deeper")
        answers += 3
    teardown()
    assert_equal(answers, 9)


def test_a_file_whose_name_isnt_utf8() raises:
    # A file's name is bytes. One whose extension begins with a byte that
    # no character begins with, and one that ends part way through a
    # character, are served as any file of no known type is. (The type
    # was found by a byte slice of the name as text: before that was done
    # by bytes, the first of these requests ended the server, and this
    # program with it: "String span starts on N which is not a codepoint
    # boundary".)
    setup()
    var odd = String(ROOT, _named("/n.", 0x80))
    var cut = String(ROOT, _named("/m.", 0xE2))
    write_file(odd, "by its bytes")
    write_file(cut, "cut short")
    write_file(ROOT + "/UP.TXT", "upper")
    var server = start()
    var p = server.port()
    var a = get(p, req("GET", "/n.%80"))
    var b = get(p, req("GET", "/m.%E2"))
    var c = get(p, req("GET", "/UP.TXT"))
    var none = get(p, req("GET", "/zz.%80"))
    server.stop()
    _ = server.join()
    for path in [odd, cut, ROOT + "/UP.TXT"]:
        try:
            remove(path)
        except:
            pass
    teardown()
    assert_true(a.head.startswith("HTTP/1.1 200 OK"), a.head)
    assert_equal(a.text(), "by its bytes")
    assert_equal(a.field("Content-Type"), "application/octet-stream")
    assert_true(b.head.startswith("HTTP/1.1 200 OK"), b.head)
    assert_equal(b.text(), "cut short")
    assert_equal(b.field("Content-Type"), "application/octet-stream")
    assert_equal(c.field("Content-Type"), "text/plain; charset=utf-8")
    assert_true(none.head.startswith("HTTP/1.1 404 "), none.head)
    assert_equal(String(content_type(_named("/x/y.", 0xBF))), "application/octet-stream")
    assert_equal(String(content_type("/x.d/y.HtMl")), "text/html; charset=utf-8")
    assert_equal(String(content_type("/x.html/y")), "application/octet-stream")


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
