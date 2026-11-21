# The toolchain's seam (mojo_http_toolchain): which one this build has, and
# what it changes. On the stock release every async request is a task of
# its own; on the patched toolchain an HTTP/1.1 connection's task awaits its
# handlers itself, so pipelined requests on one connection spawn nothing.

from std.memory import dealloc, Layout, ThinAllocation
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, current_executor, now_ns
from mojo_http_toolchain import DIRECT_HANDLERS, TOOLCHAIN


__async def spawned(req: Request, res: Response) -> Int:
    """How many tasks this worker has spawned so far."""
    res.text(current_executor()[].spawned)
    return 0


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
def buf_clear(addr: Int):
    BufPtr(unsafe_from_address=addr)[].clear()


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
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def bodies(resp: String) -> List[Int]:
    """Each response's body, as a number (they are short and unchunked)."""
    var out = List[Int]()
    var at = resp.find("\r\n\r\n")
    while at >= 0:
        var end = resp.find("HTTP/1.1", at)
        var body = resp[byte = at + 4 : end if end >= 0 else resp.byte_length()]
        try:
            out.append(Int(String(body)))
        except:
            out.append(-1)
        at = resp.find("\r\n\r\n", end) if end >= 0 else -1
    return out^


def test_the_seam_and_what_it_changes() raises:
    assert_true(TOOLCHAIN == "stock" or TOOLCHAIN == "patched", TOOLCHAIN)
    assert_equal(DIRECT_HANDLERS, TOOLCHAIN == "patched")
    var r = Router()
    r.get[spawned]("/spawned")
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var one = String("GET /spawned HTTP/1.1\r\nHost: t\r\n\r\n")
    var req = one * 4 + String("GET /spawned HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var rt = Runtime()
    var resp = rt.block_on(exchange(server.port(), Int(req.unsafe_ptr()), req.byte_length()))
    _ = rt^
    _ = req
    server.stop()
    _ = server.join()
    var counts = bodies(resp)
    assert_equal(len(counts), 5, resp)
    # Five requests, one connection: a task each on the stock release (the
    # count goes up by one a request), none on the patched toolchain.
    var grew = counts[4] - counts[0]
    assert_equal(grew, 0 if DIRECT_HANDLERS else 4, resp)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
