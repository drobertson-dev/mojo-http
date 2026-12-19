# A response sent in pieces to a client that reads late: each piece is the
# bytes the handler gave `send`, however long the send had to wait and
# whatever became of the handler's own copy meanwhile.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]
comptime PIECE = 65536
comptime PIECES = 256


@no_inline
def piece(i: Int) -> String:
    return chr(65 + i % 26) * PIECE


__async def big(req: Request, res: Response) -> Int:
    """PIECES pieces, piece i all one letter, each a temporary handed
    straight to `send` (as examples/app_server.mojo's `events` does)."""
    res.header("Content-Type", "text/plain")
    var i = 0
    while i < PIECES:
        if __await res.send(piece(i)) != 0:
            return 1
        i += 1
    return 0


def other(req: Request, res: Response):
    """Another client's response: a block the size of a piece, all '#'."""
    res.text("#" * PIECE)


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


__async def late_reader(port: Int) -> String:
    """Ask for /big and don't read: the server's sends fill the sockets'
    buffers and one has to wait. Meanwhile other requests come and go on
    the same worker, their responses the size of a piece. Then read."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    var req = String("GET /big HTTP/1.0\r\n\r\n")
    _ = __await c.stream.write_all(Int(req.unsafe_ptr()), req.byte_length())
    _ = req
    for _ in range(40):
        var o = __await fetch(port, "/other")
        if o.byte_length() < PIECE:
            c.stream.close()
            return String("OTHER-FAILED ", o.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 30_000_000_000
    while True:
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def test_a_piece_is_what_was_sent_however_late_it_is_read() raises:
    var r = Router()
    r.get[big]("/big")
    r.get("/other", other)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var rt = Runtime()
    var resp = rt.block_on(late_reader(server.port()))
    _ = rt^
    server.stop()
    _ = server.join()
    var at = resp.find("\r\n\r\n").or_else(-1)
    assert_true(at > 0, String(resp[byte = 0 : min(resp.byte_length(), 80)]))
    var body = resp.as_bytes()[at + 4 :]
    assert_equal(len(body), PIECES * PIECE)
    var wrong = 0
    var first = -1
    for i in range(PIECES):
        var want = UInt8(65 + i % 26)
        for j in range(PIECE):
            if body[i * PIECE + j] != want:
                wrong += 1
                if first < 0:
                    first = i * PIECE + j
    assert_equal(wrong, 0, String("the first at byte ", first, " (piece ", first // PIECE, "): ", body[first] if first >= 0 else UInt8(0)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
