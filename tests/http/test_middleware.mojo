# Middleware (mojo_http/http/middleware.mojo): the three hooks and the async
# one, around synchronous and async handlers. What each test reads is in the
# response itself: every `before` adds an X-Before field with its
# middleware's name, every `on_head` an X-Head field, so the fields' order
# is the order the hooks ran in.

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.testing import assert_equal, assert_true, TestSuite
from std.time import sleep

from mojo_http.client.h2 import (
    H2_HEAD,
    H2_NEXT,
    H2Fields,
    H2Origin,
    H2Wait,
    h2_head,
    h2_piece,
    h2_piece_len,
    h2_pool_close,
    h2_pool_new,
    h2_pool_release,
    h2_release,
    h2_request,
    h2_status,
)
from mojo_http.http import (
    AsyncMiddleware,
    HttpServer,
    Middleware,
    Next,
    Request,
    Response,
    ResponseInfo,
    Router,
    ServerConfig,
    Stream,
    WithMiddleware,
)
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms
from mojo_http.testing import TestClient


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("hello")


def echo(req: Request, res: Response):
    res.text(req.body())


__async def pieces(req: Request, res: Response) -> Int:
    """A response sent in pieces: its head goes out at the first."""
    _ = __await res.send("one;")
    _ = __await sleep_ms(2)
    _ = __await res.send("two;")
    return 0


__async def late(req: Request, res: Response) -> Int:
    """An async handler with a buffered response."""
    _ = __await sleep_ms(2)
    res.text("late")
    return 0


__async def ticker(s: Stream) -> Int:
    """A producer: three pieces, a wait between them."""
    var k = 0
    while k < 3:
        if __await s.send("tick;") != 0:
            return 1
        _ = __await sleep_ms(1)
        k += 1
    return 0


def ticks(req: Request, res: Response):
    """A synchronous handler whose body a producer sends."""
    res.header("Content-Type", "text/plain")
    res.text("start;")
    res.stream[ticker]()


def no_ticks(req: Request, res: Response):
    """A response that has no body, whatever its handler asked for."""
    res.status(204)
    res.stream[ticker]()


def routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get("/ticks", ticks)
    r.get("/no-ticks", no_ticks)
    r.post("/echo", echo)
    r.get[pieces]("/pieces")
    r.get[late]("/late")
    return r^


@no_inline
def cell() -> Int:
    """A counter in memory of its own (the server's worker adds to it)."""
    var p = unsafe_alloc[Int](1)
    p.unsafe_write(0)
    return Int(p)


@no_inline
def value(addr: Int) -> Int:
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)[]


@no_inline
def drop(addr: Int):
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Int].single()))


@fieldwise_init
struct Tag(Copyable, Middleware):
    """Says where it ran: `name` in an X-Before and an X-Head field, and
    one more in `seen` after each request. With `answers`, it answers the
    request itself (a 403)."""

    var name: String
    var answers: Bool
    var seen: Int

    def before(mut self, req: Request, res: Response) -> Bool:
        res.header("X-Before", self.name)
        if self.answers:
            res.status(403)
            res.text(String("refused by ", self.name))
            return False
        return True

    def on_head(mut self, req: Request, res: Response):
        res.header("X-Head", self.name)

    def after(mut self, req: Request, info: ResponseInfo):
        if self.seen != 0:
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=self.seen)[] += 1


@fieldwise_init
struct Waits(AsyncMiddleware, Copyable):
    """Waits, runs the rest, and says so in a field if the response is
    still open. With `answers`, it answers without running the rest."""

    var name: String
    var answers: Bool

    __async def call(mut self, req: Request, res: Response, next: Next) -> Int:
        _ = __await sleep_ms(2)
        res.header("X-Before", self.name)
        if self.answers:
            res.status(429)
            res.text("not now")
            return 0
        var code = __await next.run()
        res.header("X-After-Next", self.name)  # (no effect once the head is out)
        return code

    def on_head(mut self, req: Request, res: Response):
        res.header("X-Head", self.name)


@fieldwise_init
struct Raises(Copyable, Middleware):
    """Raises in `before` for the path /hello."""

    var seen: Int

    def before(mut self, req: Request, res: Response) raises -> Bool:
        if req.path() == "/hello":
            raise Error("no hello today")
        return True

    def on_head(mut self, req: Request, res: Response):
        res.header("X-Head", "raises")

    def after(mut self, req: Request, info: ResponseInfo):
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=self.seen)[] += 1


@fieldwise_init
struct RaisesWaiting(AsyncMiddleware, Copyable):
    """Raises from `call`: before the rest for /hello, after it for the
    others."""

    __async def call(mut self, req: Request, res: Response, next: Next) raises -> Int:
        _ = __await sleep_ms(1)
        if req.path() == "/hello":
            raise Error("not before")
        _ = __await next.run()
        raise Error("not after")


def joined(values: List[String]) -> String:
    var out = String()
    for v in values:
        if out.byte_length() > 0:
            out += ","
        out += v
    return out


def test_the_hooks_run_in_order_around_a_synchronous_handler() raises:
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Tag("b", False, 0))
    app.add(Tag("c", False, 0))
    var client = TestClient(app^)
    var r = client.get("/hello")
    assert_equal(r.status, 200)
    assert_equal(r.text(), "hello")
    assert_equal(joined(r.header_all("x-before")), "a,b,c")
    assert_equal(joined(r.header_all("x-head")), "c,b,a")
    assert_equal(r.header("content-type"), "text/plain")


def test_a_middleware_that_answers_stops_the_rest() raises:
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Tag("b", True, 0))
    app.add(Tag("c", False, 0))
    var client = TestClient(app^)
    var r = client.get("/hello")
    assert_equal(r.status, 403)
    assert_equal(r.text(), "refused by b")
    assert_equal(joined(r.header_all("x-before")), "a,b")
    # Its own `on_head` is not called, nor those after it: it has answered.
    assert_equal(joined(r.header_all("x-head")), "a")


def test_a_path_no_route_has_goes_through_them_too() raises:
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    var client = TestClient(app^)
    var r = client.get("/nowhere")
    assert_equal(r.status, 404)
    assert_equal(joined(r.header_all("x-before")), "a")
    assert_equal(joined(r.header_all("x-head")), "a")


def test_on_head_reaches_a_response_sent_in_pieces() raises:
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Tag("b", False, 0))
    var client = TestClient(app^)
    var r = client.get("/pieces")
    assert_equal(r.status, 200)
    assert_equal(r.text(), "one;two;")
    assert_equal(joined(r.header_all("x-before")), "a,b")
    assert_equal(joined(r.header_all("x-head")), "b,a")
    var buffered = client.get("/late")
    assert_equal(buffered.text(), "late")
    assert_equal(joined(buffered.header_all("x-head")), "b,a")


def test_a_middleware_that_waits() raises:
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Waits("w", False))
    app.add(Tag("c", False, 0))
    var client = TestClient(app^)
    # Around a synchronous handler: its body is read first, as the server
    # would have, and its response is still open after `next.run()`.
    var r = client.post("/echo", "a body")
    assert_equal(r.status, 200)
    assert_equal(r.text(), "a body")
    assert_equal(joined(r.header_all("x-before")), "a,w,c")
    assert_equal(joined(r.header_all("x-after-next")), "w")
    assert_equal(joined(r.header_all("x-head")), "c,w,a")
    # Around an async handler that sends in pieces: the head is out by the
    # time `next.run()` returns.
    var p = client.get("/pieces")
    assert_equal(p.text(), "one;two;")
    assert_equal(joined(p.header_all("x-before")), "a,w,c")
    assert_equal(joined(p.header_all("x-after-next")), "")
    assert_equal(joined(p.header_all("x-head")), "c,w,a")


def test_a_synchronous_handler_that_streams_under_a_middleware_that_waits() raises:
    """`res.stream[producer]()` from a synchronous handler: under hooks the
    server runs the producer, as without middleware; under a middleware
    that waits its task awaits the producer, after the head."""
    var plain = WithMiddleware(routes())
    plain.add(Tag("a", False, 0))
    var first = TestClient(plain^)
    var h = first.get("/ticks")
    assert_equal(h.status, 200)
    assert_equal(h.text(), "start;tick;tick;tick;")
    assert_equal(joined(h.header_all("x-head")), "a")

    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Waits("w", False))
    app.add(Tag("c", False, 0))
    var client = TestClient(app^)
    var r = client.get("/ticks")
    assert_equal(r.status, 200)
    assert_equal(r.text(), "start;tick;tick;tick;")
    assert_equal(r.header("content-type"), "text/plain")
    assert_equal(joined(r.header_all("x-before")), "a,w,c")
    assert_equal(joined(r.header_all("x-head")), "c,w,a")
    # The body has been sent by the time `next.run()` returns.
    assert_equal(joined(r.header_all("x-after-next")), "")
    # A 204 has no body: the producer does not run, and the response is
    # still open after `next.run()`.
    var none = client.get("/no-ticks")
    assert_equal(none.status, 204)
    assert_equal(none.text(), "")
    assert_equal(joined(none.header_all("x-after-next")), "w")
    # The connection is good for the next request.
    var again = client.get("/ticks")
    assert_equal(again.text(), "start;tick;tick;tick;")
    var hello_after = client.get("/hello")
    assert_equal(hello_after.text(), "hello")


def test_a_middleware_that_raises_has_answered() raises:
    """What `before` raises is a 500 under a plain application; the
    middleware before it see the response, it and those after it do not."""
    var count = cell()
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Raises(count))
    app.add(Tag("c", False, 0))
    var client = TestClient(app^)
    var r = client.get("/hello")
    assert_equal(r.status, 500)
    assert_equal(r.text(), "500 Internal Server Error\n")
    assert_equal(joined(r.header_all("x-before")), "a")
    assert_equal(joined(r.header_all("x-head")), "a")
    # The others pass, and the connection is good.
    var ok = client.post("/echo", "still here")
    assert_equal(ok.status, 200)
    assert_equal(ok.text(), "still here")
    assert_equal(joined(ok.header_all("x-head")), "c,raises,a")
    _ = client^
    assert_equal(value(count), 1)  # `after` for the request it let through only
    drop(count)


def test_a_middleware_that_waits_and_raises() raises:
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(RaisesWaiting())
    var client = TestClient(app^)
    # Before the rest: the handler does not run.
    var r = client.get("/hello")
    assert_equal(r.status, 500)
    assert_equal(r.text(), "500 Internal Server Error\n")
    assert_equal(joined(r.header_all("x-head")), "a")
    # After the rest, the response still open: the error replaces it.
    var late_one = client.get("/late")
    assert_equal(late_one.status, 500)
    assert_equal(late_one.text(), "500 Internal Server Error\n")
    var echoed = client.post("/echo", "a body")
    assert_equal(echoed.status, 500)
    # After the rest, the head out: the response is cut short (the
    # chunked body never ends, and the connection closes).
    var failed = False
    try:
        var cut = client.get("/pieces")
        failed = cut.status != 200 or cut.text() != "one;two;"
    except e:
        failed = True
    assert_true(failed, "a response whose middleware raised after its head went out was complete")


def test_a_middleware_that_waits_may_answer_itself() raises:
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Waits("w", True))
    app.add(Tag("c", False, 0))
    var client = TestClient(app^)
    var r = client.get("/hello")
    assert_equal(r.status, 429)
    assert_equal(r.text(), "not now")
    assert_equal(joined(r.header_all("x-before")), "a,w")
    assert_equal(joined(r.header_all("x-head")), "w,a")


def test_a_body_too_large_under_a_middleware_that_waits() raises:
    var app = WithMiddleware(routes())
    app.add(Waits("w", False))
    var config = ServerConfig.default()
    config.max_body = 16
    var client = TestClient(app^, config)
    var r = client.post("/echo", "more than sixteen bytes of body")
    assert_equal(r.status, 413)
    var small = client.post("/echo", "small")
    assert_equal(small.text(), "small")


def test_after_runs_for_the_middleware_a_request_got_to() raises:
    var a = cell()
    var b = cell()
    var c = cell()
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, a))
    app.add(Tag("b", True, b))
    app.add(Tag("c", False, c))
    var client = TestClient(app^)
    for _ in range(3):
        var r = client.get("/hello")
        assert_equal(r.status, 403)
    # `after` runs once the response is written: a moment after the client has it.
    var waited = 0
    while value(a) < 3 and waited < 200:
        sleep(0.01)
        waited += 1
    assert_equal(value(a), 3)
    assert_equal(value(b), 0)
    assert_equal(value(c), 0)
    _ = client^
    drop(a)
    drop(b)
    drop(c)


@no_inline
def raw_buf() -> Int:
    var p = unsafe_alloc[ByteBuf](1)
    p.unsafe_write(ByteBuf(4096))
    return Int(p)


@no_inline
def raw_room(addr: Int) -> Int:
    var b = Pointer[ByteBuf, MutUntrackedOrigin](unsafe_from_address=addr)
    b[].reserve(4096)
    return b[].write_ptr()


@no_inline
def raw_commit(addr: Int, n: Int):
    Pointer[ByteBuf, MutUntrackedOrigin](unsafe_from_address=addr)[].commit(n)


@no_inline
def raw_has(addr: Int, text: StringSpan) -> Bool:
    return Pointer[ByteBuf, MutUntrackedOrigin](unsafe_from_address=addr)[].to_string().find(text) != -1


@no_inline
def raw_take(addr: Int) -> String:
    var p = Pointer[ByteBuf, MutUntrackedOrigin](unsafe_from_address=addr)
    var s = p[].to_string()
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return s


comptime SERVED_THEN_REFUSED = "GET /hello HTTP/1.1\r\nHost: t\r\n\r\nNOT A REQUEST\r\n\r\n"
comptime ECHO_HEAD = "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n"
comptime NOWHERE_HEAD = "POST /nowhere HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n"
comptime FIVE = "abcde"


__async def after_a_refused_head(port: Int, dest: Int) -> Int:
    """One connection: a request, then a head the server refuses. Then two
    more, each with a request whose head is in (the server has said to go
    on) while its body is not; the first one's body, then the second's.
    What the server wrote on each goes to `dest`."""
    var deadline = now_ns() + 5_000_000_000
    var a = __await connect("127.0.0.1", port, attempts=5)
    if not a.ok():
        return 1
    _ = __await a.stream.write_all(Int(SERVED_THEN_REFUSED.ptr()), SERVED_THEN_REFUSED.byte_length())
    var abuf = raw_buf()
    while True:
        var r = __await a.stream.read_until(raw_room(abuf), 4096, deadline)
        if not r.ok() or r.n == 0:
            break
        raw_commit(abuf, r.n)
    a.stream.close()
    note(dest, raw_take(abuf))
    var b = __await connect("127.0.0.1", port, attempts=5)
    if not b.ok():
        return 2
    _ = __await b.stream.write_all(Int(ECHO_HEAD.ptr()), ECHO_HEAD.byte_length())
    var bbuf = raw_buf()
    while not raw_has(bbuf, "\r\n\r\n"):
        var r = __await b.stream.read_until(raw_room(bbuf), 4096, deadline)
        if not r.ok() or r.n == 0:
            break
        raw_commit(bbuf, r.n)
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return 3
    _ = __await c.stream.write_all(Int(NOWHERE_HEAD.ptr()), NOWHERE_HEAD.byte_length())
    var cbuf = raw_buf()
    while not raw_has(cbuf, "\r\n\r\n"):
        var r = __await c.stream.read_until(raw_room(cbuf), 4096, deadline)
        if not r.ok() or r.n == 0:
            break
        raw_commit(cbuf, r.n)
    _ = __await b.stream.write_all(Int(FIVE.ptr()), FIVE.byte_length())
    while True:
        var r = __await b.stream.read_until(raw_room(bbuf), 4096, deadline)
        if not r.ok() or r.n == 0:
            break
        raw_commit(bbuf, r.n)
    b.stream.close()
    note(dest, raw_take(bbuf))
    _ = __await c.stream.write_all(Int(FIVE.ptr()), FIVE.byte_length())
    while True:
        var r = __await c.stream.read_until(raw_room(cbuf), 4096, deadline)
        if not r.ok() or r.n == 0:
            break
        raw_commit(cbuf, r.n)
    c.stream.close()
    note(dest, raw_take(cbuf))
    return 0


def test_a_head_the_server_refuses_is_not_the_request_before_it() raises:
    """A head the server refuses itself asks no middleware anything, and
    isn't reported with the notes of the request before it on the
    connection. It was: that request's record went back for use a second
    time, two later requests were given the one record, and the first to
    have its body ran the handler found for the other."""
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    var client = TestClient(app^)
    var rt = Runtime()
    var out = List[String]()
    var code = rt.block_on(after_a_refused_head(client.port(), Int(Pointer(to=out))))
    _ = rt^
    _ = client^
    assert_equal(code, 0)
    assert_equal(len(out), 3)
    assert_true(out[0].startswith("HTTP/1.1 200 OK"), out[0])
    assert_true(out[0].find("HTTP/1.1 400 Bad Request") != -1, out[0])
    # Each of the two is answered by its own handler.
    assert_true(out[1].startswith("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK"), out[1])
    assert_true(out[1].endswith("\r\n\r\nabcde"), out[1])
    assert_true(out[2].startswith("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 404 "), out[2])


def test_stacks_within_stacks() raises:
    var inner = WithMiddleware(routes())
    inner.add(Tag("c", False, 0))
    inner.add(Tag("d", False, 0))
    var app = WithMiddleware(inner^)
    app.add(Tag("a", False, 0))
    app.add(Tag("b", False, 0))
    var client = TestClient(app^)
    var r = client.get("/hello")
    assert_equal(r.text(), "hello")
    assert_equal(joined(r.header_all("x-before")), "a,b,c,d")
    assert_equal(joined(r.header_all("x-head")), "d,c,b,a")
    var p = client.get("/pieces")
    assert_equal(p.text(), "one;two;")
    assert_equal(joined(p.header_all("x-before")), "a,b,c,d")
    assert_equal(joined(p.header_all("x-head")), "d,c,b,a")


def test_many_requests_use_their_records_again() raises:
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Waits("w", False))
    var client = TestClient(app^)
    for i in range(200):
        var r = client.get("/hello" if i % 2 == 0 else "/late")
        assert_equal(r.status, 200)
        assert_equal(joined(r.header_all("x-head")), "w,a")


# ------------------------------------------------------------- over HTTP/2


@no_inline
def note(dest: Int, var text: String):
    Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)[].append(text^)


@no_inline
def gather(s: Int, mut body: String):
    body += StringSlice(
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=h2_piece(s)), length=h2_piece_len(s)
        )
    )


@no_inline
def ask(pool: Int, port: Int, path: StringSpan) -> Int:
    var f = H2Fields()
    f.add(":method", "GET")
    f.add(":scheme", "http")
    f.add(":authority", String("127.0.0.1:", port))
    f.add(":path", path)
    return h2_request(pool, f^)


@no_inline
def answer(s: Int, n: Int, body: String) -> String:
    """`WAIT STATUS X-BEFORE X-HEAD BODY`, and the stream let go."""
    var text = String(n, " ", h2_status(s), " ", h2_head(s)[].get("x-before"), " ", h2_head(s)[].get("x-head"), " ", body)
    h2_release(s)
    return text^


__async def over_h2(port: Int, dest: Int) -> Int:
    var pool = h2_pool_new(H2Origin("127.0.0.1", port))
    for path in ["/hello", "/pieces", "/late", "/ticks"]:
        var s = ask(pool, port, path)
        var body = String()
        var code = __await H2Wait(s, H2_HEAD, now_ns() + 5_000_000_000)
        var n = 1 if code == 0 else code
        while n > 0:
            n = __await H2Wait(s, H2_NEXT, now_ns() + 5_000_000_000)
            if n > 0:
                gather(s, body)
        note(dest, answer(s, n, body))
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_the_hooks_over_http2() raises:
    """A buffered response, one sent in pieces and an async handler's
    buffered one, each on a stream of one HTTP/2 connection: `on_head`
    runs before each HEADERS frame."""
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    var server = HttpServer.start(app^, "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(over_h2(server.port(), Int(Pointer(to=out))))
    _ = rt^
    server.stop()
    _ = server.join()
    assert_equal(len(out), 4)
    assert_equal(out[0], "0 200 a a hello")
    assert_equal(out[1], "0 200 a a one;two;")
    assert_equal(out[2], "0 200 a a late")
    assert_equal(out[3], "0 200 a a start;tick;tick;tick;")


def test_a_streaming_handler_under_a_middleware_that_waits_over_http2() raises:
    """The same four on streams whose stack has a middleware that waits:
    the synchronous handler's producer is awaited by its stream's task."""
    var app = WithMiddleware(routes())
    app.add(Tag("a", False, 0))
    app.add(Waits("w", False))
    var server = HttpServer.start(app^, "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(over_h2(server.port(), Int(Pointer(to=out))))
    _ = rt^
    server.stop()
    _ = server.join()
    assert_equal(len(out), 4)
    assert_equal(out[0], "0 200 a w hello")
    assert_equal(out[1], "0 200 a w one;two;")
    assert_equal(out[2], "0 200 a w late")
    assert_equal(out[3], "0 200 a w start;tick;tick;tick;")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
