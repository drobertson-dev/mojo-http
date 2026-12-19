# A handler that takes its time is not a client that has stopped. With
# every timeout of the server's at 300 ms, a response its handler computes
# for 1.5 s and one streamed with 700 ms between its pieces both arrive
# whole: the timeouts are for a peer that isn't sending or isn't reading,
# never for the application's own time.

from std.testing import assert_equal, assert_true, TestSuite
from std.time import perf_counter_ns

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


__async def computed(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(1500)
    res.text("computed")
    return 0


@no_inline
def piece(i: Int) -> String:
    return String("piece ", i, "\n")


__async def streamed(req: Request, res: Response) -> Int:
    res.header("Content-Type", "text/plain")
    var i = 0
    while i < 3:
        if __await res.send(piece(i)) != 0:
            return 1
        _ = __await sleep_ms(700)
        i += 1
    return 0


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


__async def fetch(port: Int, path: StaticString) -> String:
    """One HTTP/1.0 request, read to the end."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    var req = String("GET ", path, " HTTP/1.0\r\n\r\n")
    _ = __await c.stream.write_all(Int(req.unsafe_ptr()), req.byte_length())
    _ = req
    var buf = alloc_buf()
    var deadline = now_ns() + 30_000_000_000
    while True:
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def impatient() -> ServerConfig:
    var config = ServerConfig.default()
    config.idle_timeout_ms = 300
    config.request_timeout_ms = 300
    config.write_timeout_ms = 300
    config.body_idle_timeout_ms = 300
    return config


def body(resp: String) -> String:
    var at = resp.find("\r\n\r\n").or_else(-1)
    return String(resp[byte = at + 4 :]) if at >= 0 else resp


def test_the_timeouts_are_not_for_the_handlers_own_time() raises:
    var r = Router()
    r.get[computed]("/computed")
    r.get[streamed]("/streamed")
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1, config=impatient())
    var rt = Runtime()
    var began = perf_counter_ns()
    var slow = rt.block_on(fetch(server.port(), "/computed"))
    var took = Int(perf_counter_ns() - began) // 1_000_000
    var pieces = rt.block_on(fetch(server.port(), "/streamed"))
    _ = rt^
    server.stop()
    _ = server.join()
    assert_true(slow.startswith("HTTP/1.1 200 ") or slow.startswith("HTTP/1.0 200 "), slow)
    assert_equal(body(slow), "computed")
    assert_true(took >= 1400, String("answered after ", took, " ms"))
    assert_true(pieces.startswith("HTTP/1.1 200 ") or pieces.startswith("HTTP/1.0 200 "), pieces)
    assert_equal(body(pieces), "piece 0\npiece 1\npiece 2\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
