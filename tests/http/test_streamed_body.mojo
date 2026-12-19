# A body read by an async handler as it arrives, and the request's head
# beside it: views of the head are good until the request is over, whatever
# the body's framing carries.

from std.testing import assert_equal, TestSuite

from mojo_http.http import App, Endpoint, HttpServer, Request, Response, Router
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.server import _conn
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]
comptime HEAD = "POST /tagged HTTP/1.1\r\nHost: t\r\nX-Tag: a-view-of-the-head\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"


@no_inline
def answer(res: Response, tag: StringSpan, total: Int, code: Int):
    res.text(String(tag, " ", total, " ", code))


__async def tagged(req: Request, res: Response) -> Int:
    """Its X-Tag field, taken before the body is read and written after;
    how many bytes of body there were; and how the last read ended."""
    var tag = req.header("x-tag")
    var total = 0
    while True:
        var n = __await req.read()
        if n <= 0:
            answer(res, tag, total, n)
            return 0
        total += n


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


def answered(body: String) raises -> String:
    """What the handler answers a request with this chunked body."""
    var r = Router()
    r.post[tagged]("/tagged")
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var req = String(HEAD) + body
    var rt = Runtime()
    var resp = rt.block_on(exchange(server.port(), Int(req.unsafe_ptr()), req.byte_length()))
    _ = rt^
    _ = req
    server.stop()
    _ = server.join()
    var at = resp.find("\r\n\r\n").or_else(-1)
    if at < 0:
        return String("NO-ANSWER: ", resp)
    return String(resp[byte = at + 4 :])


def test_a_view_of_the_head_is_good_after_the_body() raises:
    assert_equal(answered("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"), "a-view-of-the-head 11 0")


def test_and_after_far_more_framing_than_body() raises:
    # 64 one-byte chunks, each behind an extension of 8000 bytes, then
    # trailers: half a megabyte of framing around 64 bytes.
    var body = String()
    for i in range(64):
        body += "1;"
        body += "e" * 8000
        body += "\r\nx\r\n"
    body += "0\r\nX-Sum: 64\r\nX-More: "
    body += "t" * 4000
    body += "\r\n\r\n"
    assert_equal(answered(body), "a-view-of-the-head 64 0")


def test_an_extension_that_does_not_end_is_malformed() raises:
    # (It was read for as long as it came, into a buffer that grew with it:
    # as much memory as the client cared to send, and the head moved from
    # under the handler's view of it.)
    var body = String("1;")
    body += "a" * 200000
    body += "\r\nZ\r\n0\r\n\r\n"
    assert_equal(answered(body), "a-view-of-the-head 0 -400")


struct Watching(App):
    """`/tagged`, and `/held`, which answers for the connection whose body
    `/tagged` is reading: how much of the chunk's size line its decoder has
    read, and how many bytes its input buffer holds past the head (one
    worker, so both are read between that connection's steps)."""

    var router: Router
    var reading: Int
    var seen: String

    def __init__(out self):
        self.router = Router()
        self.router.post[tagged]("/tagged")
        self.reading = 0
        self.seen = String()

    def endpoint(mut self, req: Request) -> Endpoint:
        if req.path() == "/held":
            var c = _conn(self.reading)
            self.seen = String(c[].dec.size_line, " ", c[].inbuf.readable() - c[].head.head_len)
            req.add_param("*held", self.seen)
            return Endpoint.call(answer_held)
        self.reading = req._c()
        return self.router.endpoint(req)


def answer_held(req: Request, res: Response):
    res.text(req.param("*held"))


comptime HELD = "GET /held HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
comptime PIECES = 40
comptime PIECE = 200


@no_inline
def two_numbers(resp: String, mut first: Int, mut second: Int) -> Bool:
    var at = resp.find("\r\n\r\n").or_else(-1)
    if at < 0:
        return False
    var parts = String(resp[byte = at + 4 :]).split(" ")
    if len(parts) != 2:
        return False
    try:
        first = Int(String(parts[0]))
        second = Int(String(parts[1]))
        return True
    except:
        return False


__async def dribbled_extension(port: Int, piece: Int, n: Int) -> String:
    """A chunk's extension sent `n` bytes at a time (they are at `piece`),
    each piece waited for until the server's decoder has read it; then the
    chunk and the end. "<the most the input buffer held past the head, at
    those moments>|<bytes of extension the decoder read>|<the answer>"."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    var start = String(HEAD) + "1;"
    _ = __await c.stream.write_all(Int(start.unsafe_ptr()), start.byte_length())
    _ = start
    var most = 0
    var read = 0
    for k in range(PIECES):
        _ = __await c.stream.write_all(piece, n)
        var polls = 0
        while polls < 2000:
            var size_line = 0
            var held = 0
            if two_numbers(__await exchange(port, Int(HELD.ptr()), HELD.byte_length()), size_line, held):
                if size_line == 15 + (k + 1) * n:  # (the digits' allowance, and the extension so far)
                    most = max(most, held)
                    read = size_line - 15
                    break
            _ = __await sleep_ms(1)
            polls += 1
        if polls == 2000:
            c.stream.close()
            return String("piece ", k, " was never read")
    var rest = String("\r\nx\r\n0\r\n\r\n")
    _ = __await c.stream.write_all(Int(rest.unsafe_ptr()), rest.byte_length())
    _ = rest
    var buf = alloc_buf()
    var deadline = now_ns() + 5_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            break
        buf_commit(buf, r.n)
    c.stream.close()
    var resp = take_buf(buf)
    var at = resp.find("\r\n\r\n").or_else(-1)
    var answer = String(resp[byte = at + 4 :]) if at >= 0 else String("NO-ANSWER")
    return String(most, "|", read, "|", answer)


def test_framing_read_while_a_body_is_waited_for_leaves_the_input_buffer() raises:
    # A chunk's extension that comes in forty pieces, with no byte of body
    # yet. Each piece is framing the decoder has read: it leaves the input
    # buffer before the next is waited for, so the buffer holds the head and
    # nothing more however much framing has gone by, and never has to grow
    # (which would move the head from under the handler's views of it).
    var server = HttpServer.start(Watching(), "127.0.0.1", 0, workers=1)
    var piece = "e" * PIECE
    var rt = Runtime()
    var r = rt.block_on(dribbled_extension(server.port(), Int(piece.unsafe_ptr()), PIECE))
    _ = rt^
    _ = piece
    server.stop()
    _ = server.join()
    assert_equal(r, "0|8000|a-view-of-the-head 1 0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
