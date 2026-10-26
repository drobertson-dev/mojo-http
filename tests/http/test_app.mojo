# The application interface over HTTP/1.1 (Milestone 10): async handlers
# (responses after an await, streamed responses, bodies read as they
# arrive), the router, and graceful shutdown. Raw TCP clients, as in
# test_server.mojo.

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.time import sleep

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.parser import find_head_end
from mojo_http.net import connect
from mojo_http.runtime import Channel, Runtime, now_ns, sleep_ms, spawn


# ------------------------------------------------------------ server side


def index(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("index")


def show_user(req: Request, res: Response):
    res.text(String("user ", req.param("id")))


def put_user(req: Request, res: Response):
    res.text(String("put ", req.param("id"), " ", req.body()))


def show_post(req: Request, res: Response):
    res.text(String("user ", req.param("id"), " post ", req.param("post")))


__async def show_rest(req: Request, res: Response) -> Int:
    res.text(String("rest=", req.param("path")))
    return 0


__async def later(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(30)
    res.header("Content-Type", "text/plain")
    res.text(String("later ", req.path()))
    return 0


__async def parts(req: Request, res: Response) -> Int:
    res.header("X-Kind", "parts")
    res.text("p0;")  # goes out with the head, as the first piece
    var i = 1
    while i < 4:
        if __await res.send(String("p", i, ";")) != 0:
            return 1
        _ = __await sleep_ms(10)
        i += 1
    return 0


@no_inline
def new_acc() -> Int:
    var p = alloc(Layout[Int](count=2))
    p.unsafe_ptr()[unsafe_offset=0] = 0
    p.unsafe_ptr()[unsafe_offset=1] = 0
    return Int(p^.unsafe_leak())


@no_inline
def acc_add(acc: Int, p: Int, n: Int):
    var a = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=acc)
    var b = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
    var h = a[unsafe_offset=1]
    for i in range(n):
        h = (h * 131 + Int(b[unsafe_offset=i])) & 0xFFFFFFFFFFFF
    a[unsafe_offset=1] = h
    a[] += n


@no_inline
def acc_take(acc: Int) -> String:
    var a = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=acc)
    var s = String(a[], " ", a[unsafe_offset=1])
    dealloc(ThinAllocation(unsafe_owned_ptr=a).unsafe_with_layout(Layout[Int](count=2)))
    return s


def expected_acc(body: String) -> String:
    var acc = new_acc()
    acc_add(acc, Int(body.unsafe_ptr()), body.byte_length())
    return acc_take(acc)


@no_inline
def finish_count(res: Response, acc: Int, code: Int):
    res.text(String(acc_take(acc), " ", code))


__async def count_body(req: Request, res: Response) -> Int:
    """Reads the body piece by piece: its length, a hash, and the code that
    ended the reading (0: the end of the body)."""
    var acc = new_acc()
    while True:
        var n = __await req.read()
        if n <= 0:
            finish_count(res, acc, n)
            return 0
        acc_add(acc, Int(req.chunk().unsafe_ptr()), n)


__async def echo_all(req: Request, res: Response) -> Int:
    var r = __await req.read_body()
    if r == -413:
        res.status(413)
        res.text("too large")
        return 0
    if r != 0:
        return 1
    res.text(req.body())
    return 0


__async def ignore_body(req: Request, res: Response) -> Int:
    res.text("ignored")
    return 0


__async def fail_early(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(1)
    return 1


__async def fail_mid(req: Request, res: Response) -> Int:
    _ = __await res.send("partial;")
    return 1


__async def sleepy(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(300)
    res.text("slept")
    return 0


__async def forever(req: Request, res: Response) -> Int:
    var st = __await sleep_ms(30_000)
    res.text("woke")
    return 0 if st.ok() else 1


def build_app() -> Router:
    var r = Router()
    r.get("/", index)
    r.get("/users/:id", show_user)
    r.put("/users/:id", put_user)
    r.get("/users/:id/posts/:post", show_post)
    r.get[show_rest]("/files/*path")
    r.get[later]("/later")
    r.get[parts]("/parts")
    r.post[count_body]("/count")
    r.post[echo_all]("/echo")
    r.post[ignore_body]("/ignore")
    r.get[fail_early]("/fail")
    r.get[fail_mid]("/fail-mid")
    r.get[sleepy]("/sleepy")
    r.get[forever]("/forever")
    return r^


def start_app(workers: Int = 2) raises -> HttpServer:
    var cfg = ServerConfig.default()
    cfg.max_body = 64 * 1024
    return HttpServer.start(build_app(), "127.0.0.1", 0, workers=workers, config=cfg)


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
def buf_contains(addr: Int, text: StringSpan) -> Bool:
    return BufPtr(unsafe_from_address=addr)[].to_string().find(text) != -1


@no_inline
def buf_count(addr: Int, text: StringSpan) -> Int:
    return count(BufPtr(unsafe_from_address=addr)[].to_string(), text)


@no_inline
def take_buf(addr: Int) -> String:
    var p = BufPtr(unsafe_from_address=addr)
    var s = p[].to_string()
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return s


__async def exchange(port: Int, p: Int, n: Int, deadline_ms: Int) -> String:
    """Send the `n` request bytes at `p` (which must outlive the task), then
    read until the server closes or the deadline."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(p, n)
    var buf = alloc_buf()
    var deadline = now_ns() + deadline_ms * 1_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def run_exchange(port: Int, req: String, deadline_ms: Int = 3000) -> String:
    var rt = Runtime()
    var s = rt.block_on(exchange(port, Int(req.unsafe_ptr()), req.byte_length(), deadline_ms))
    _ = req
    return s


comptime SLEEPY = "GET /sleepy HTTP/1.1\r\nHost: t\r\n\r\n"
comptime SLEEPY_CLOSE = "GET /sleepy HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
comptime INDEX = "GET / HTTP/1.1\r\nHost: t\r\n\r\n"
comptime FOREVER = "GET /forever HTTP/1.1\r\nHost: t\r\n\r\n"


def count(s: String, sub: StringSpan) -> Int:
    var n = 0
    var i = s.find(sub)
    while i != -1:
        n += 1
        i = s.find(sub, i + 1)
    return n


def body_of(resp: String) -> String:
    var i = resp.find("\r\n\r\n")
    if i < 0:
        return "NO-BODY"
    return String(resp[byte = i + 4 :])


def dechunk(body: String) -> String:
    """Decode a chunked body; "UNTERMINATED:..." without the last chunk."""
    var out = String()
    var i = 0
    while True:
        var eol = body.find("\r\n", i)
        if eol < 0:
            return String("UNTERMINATED:", out)
        var size = 0
        var j = i
        while j < eol:
            var c = Int(body.as_bytes()[j])
            size = size * 16 + (c - 48 if c <= 57 else (c | 32) - 87)
            j += 1
        if size == 0:
            return out
        out += String(body[byte = eol + 2 : eol + 2 + size])
        i = eol + 2 + size + 2


def pattern(n: Int) -> String:
    var s = String()
    var i = 0
    while i < n:
        s += "0123456789abcdefghijklmnopqrstuvwxyz"[byte = i % 36]
        i += 1
    return s


def chunked(body: String, piece: Int) -> String:
    var out = String()
    var i = 0
    var n = body.byte_length()
    while i < n:
        var k = min(piece, n - i)
        out += hex(k)[byte=2:]
        out += ";ext=1\r\n"
        out += String(body[byte = i : i + k])
        out += "\r\n"
        i += k
    out += "0\r\nX-Trailer: t\r\n\r\n"
    return out


# ------------------------------------------------------------------ tests


def test_async_response_after_await() raises:
    var server = start_app()
    var req = String("GET /later HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "GET /later?x HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 2, resp)
    assert_equal(count(resp, "Content-Length: 12\r\n"), 2, resp)
    assert_equal(count(resp, "later /later"), 2, resp)


def test_async_streamed_response_then_keepalive() raises:
    var server = start_app()
    var req = String("GET /parts HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    var second = resp.find("HTTP/1.1 200 OK", 10)
    assert_true(second > 0, resp)
    var first = String(resp[byte=:second])
    assert_true(first.find("Transfer-Encoding: chunked\r\n") != -1, first)
    assert_true(first.find("X-Kind: parts\r\n") != -1, first)
    assert_true(first.find("Content-Length") == -1, first)
    assert_equal(dechunk(body_of(first)), "p0;p1;p2;p3;")
    assert_true(resp.endswith("index"), resp)


def test_async_reads_body_beyond_max_body() raises:
    # 1 MB, sixteen times max_body: streamed, never buffered whole.
    var server = start_app()
    var body = pattern(1_000_000)
    var req = String("POST /count HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: 1000000\r\n\r\n") + body
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 200 OK"), String(resp[byte = 0 : min(200, resp.byte_length())]))
    assert_equal(body_of(resp), String(expected_acc(body), " 0"))


def test_async_reads_chunked_body() raises:
    var server = start_app()
    var body = pattern(300_000)
    var req = String("POST /count HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n") + chunked(body, 7000)
    req += "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 2, String(resp[byte = 0 : min(300, resp.byte_length())]))
    assert_true(resp.find(String(expected_acc(body), " 0")) != -1, resp)
    assert_true(resp.endswith("index"), resp)


def test_read_body_within_and_over_max_body() raises:
    var server = start_app()
    var small = pattern(1000)
    var ok = run_exchange(
        server.port(), String("POST /echo HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: 1000\r\n\r\n") + small
    )
    var big = pattern(100_000)
    var over = run_exchange(
        server.port(), String("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 100000\r\n\r\n") + big
    )
    var big_chunked = run_exchange(
        server.port(), String("POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n") + chunked(big, 9000)
    )
    server.stop()
    _ = server.join()
    assert_equal(body_of(ok), small)
    assert_true(over.startswith("HTTP/1.1 413 "), over)
    assert_true(over.find("Connection: close\r\n") != -1, over)
    assert_true(big_chunked.startswith("HTTP/1.1 413 "), String(big_chunked[byte = 0 : min(200, big_chunked.byte_length())]))


def test_unread_body_skipped_or_closed() raises:
    var server = start_app()
    # A small body arrives with its head: skipped, the connection goes on.
    var req = String("POST /ignore HTTP/1.1\r\nHost: t\r\nContent-Length: 100\r\n\r\n") + pattern(100)
    req += "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var kept = run_exchange(server.port(), req)
    # A body still on its way when the handler returns: the response closes
    # the connection (after a lingering read, so it isn't reset).
    var closed = run_exchange(
        server.port(), String("POST /ignore HTTP/1.1\r\nHost: t\r\nContent-Length: 200000\r\n\r\n") + pattern(200_000)
    )
    server.stop()
    _ = server.join()
    assert_equal(count(kept, "HTTP/1.1 200 OK"), 2, kept)
    assert_true(kept.endswith("index"), kept)
    assert_true(closed.startswith("HTTP/1.1 200 OK"), closed)
    assert_true(closed.find("Connection: close\r\n") != -1, closed)
    assert_equal(body_of(closed), "ignored")


def test_handler_failures() raises:
    var server = start_app()
    var early = run_exchange(server.port(), "GET /fail HTTP/1.1\r\nHost: t\r\n\r\n")
    var mid = run_exchange(server.port(), "GET /fail-mid HTTP/1.1\r\nHost: t\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(early.startswith("HTTP/1.1 500 "), early)
    assert_true(early.find("Connection: close\r\n") != -1, early)
    assert_true(mid.startswith("HTTP/1.1 200 OK"), mid)
    # The body is cut off: no last chunk, and the connection closed.
    assert_equal(dechunk(body_of(mid)), "UNTERMINATED:partial;")


__async def expect_client(port: Int) -> String:
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    var head = "POST /count HTTP/1.1\r\nHost: t\r\nConnection: close\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n"
    _ = __await c.stream.write_all(Int(head.unsafe_ptr()), head.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 2_000_000_000
    while not buf_contains(buf, "100 Continue\r\n\r\n"):
        var w = buf_room(buf, 1024)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return String("NO-CONTINUE:", take_buf(buf))
        buf_commit(buf, r.n)
    var body = "hello"
    _ = __await c.stream.write_all(Int(body.unsafe_ptr()), 5)
    while True:
        var w = buf_room(buf, 1024)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def test_expect_continue_on_first_read() raises:
    var server = start_app()
    var rt = Runtime()
    var resp = rt.block_on(expect_client(server.port()))
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK"), resp)
    assert_true(resp.endswith(String(expected_acc("hello"), " 0")), resp)


def test_head_of_streamed_response() raises:
    var server = start_app()
    var req = String("HEAD /parts HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 2, resp)
    var second = resp.find("HTTP/1.1 200 OK", 10)
    var first = String(resp[byte=:second])
    assert_true(first.endswith("\r\n\r\n"), first)  # no body at all
    assert_true(first.find("p0;") == -1, first)
    assert_true(resp.endswith("index"), resp)


def test_router() raises:
    var server = start_app()
    var p = server.port()
    var user = run_exchange(p, "GET /users/42 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var post = run_exchange(p, "GET /users/42/posts/7?q=1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var rest = run_exchange(p, "GET /files/a/b/c.txt HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var rest_empty = run_exchange(p, "GET /files/ HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var put = run_exchange(p, "PUT /users/9 HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: 3\r\n\r\nabc")
    var wrong = run_exchange(p, "DELETE /users/1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var missing = run_exchange(p, "GET /nope HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var empty_param = run_exchange(p, "GET /users/ HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var head = run_exchange(p, "HEAD /users/5 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_equal(body_of(user), "user 42")
    assert_equal(body_of(post), "user 42 post 7")
    assert_equal(body_of(rest), "rest=a/b/c.txt")
    assert_equal(body_of(rest_empty), "rest=")
    assert_equal(body_of(put), "put 9 abc")
    assert_true(wrong.startswith("HTTP/1.1 405 "), wrong)
    assert_true(wrong.find("Allow: GET, PUT\r\n") != -1, wrong)
    assert_true(missing.startswith("HTTP/1.1 404 "), missing)
    assert_true(empty_param.startswith("HTTP/1.1 404 "), empty_param)
    assert_true(head.startswith("HTTP/1.1 200 OK"), head)
    assert_true(head.find("Content-Length: 6\r\n") != -1, head)
    assert_true(head.endswith("\r\n\r\n"), head)


__async def fast_client(port: Int, requests: Int) -> Int:
    """`requests` keep-alive GET / on one connection: how many succeeded."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    var buf = alloc_buf()
    var ok = 0
    var i = 0
    while i < requests:
        _ = __await c.stream.write_all(Int(INDEX.ptr()), INDEX.byte_length())
        var complete = False
        while not complete:
            var w = buf_room(buf, 1024)
            var r = __await c.stream.read(w, buf_writable(buf))
            if not r.ok() or r.n == 0:
                c.stream.close()
                _ = take_buf(buf)
                return ok
            buf_commit(buf, r.n)
            complete = buf_count(buf, "index") > i
        ok += 1
        i += 1
    c.stream.close()
    _ = take_buf(buf)
    return ok


__async def slow_and_fast(port: Int) -> Int:
    var slow = spawn(exchange(port, Int(SLEEPY_CLOSE.ptr()), SLEEPY_CLOSE.byte_length(), 3000))
    _ = __await sleep_ms(20)
    var t0 = now_ns()
    var ok = __await spawn(fast_client(port, 20)).join()
    var ms = (now_ns() - t0) // 1_000_000
    var s = __await slow^.join()
    if not s.endswith("slept"):
        return -1
    return ok * 10_000 + ms


def test_async_handler_does_not_block_its_worker() raises:
    var server = start_app(workers=1)
    var rt = Runtime()
    var r = rt.block_on(slow_and_fast(server.port()))
    server.stop()
    _ = server.join()
    assert_equal(r // 10_000, 20, String(r))
    assert_true(r % 10_000 < 200, String("fast requests took ", r % 10_000, " ms"))


__async def idle_client(port: Int, ch: Channel[Int]) -> Int:
    """One request, then idle on the keep-alive connection: the time (ms)
    at which the server closed it."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    var req = "GET / HTTP/1.1\r\nHost: t\r\n\r\n"
    _ = __await c.stream.write_all(Int(req.unsafe_ptr()), req.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 5_000_000_000
    var answered = False
    while True:
        var w = buf_room(buf, 1024)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            _ = take_buf(buf)
            return now_ns() // 1_000_000
        buf_commit(buf, r.n)
        if not answered and buf_contains(buf, "index"):
            answered = True
            _ = ch.try_send(1)


@no_inline
def shutdown_server(addr: Int, grace_ms: Int):
    Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=addr)[].shutdown(grace_ms)


__async def shutdown_scenario(server: Int, port: Int, grace_ms: Int) -> String:
    """An idle keep-alive connection and a request in progress when the
    shutdown starts: "<ms until the idle one closed>|<ms until the slow
    response ended>|<the slow response>"."""
    var ready = Channel[Int].create(4)
    var idle = spawn(idle_client(port, ready))
    _ = __await ready.ready()
    _ = ready.pop()
    var slow = spawn(exchange(port, Int(SLEEPY.ptr()), SLEEPY.byte_length(), 5000))
    _ = __await sleep_ms(50)  # /sleepy is in its handler now
    var t0 = now_ns() // 1_000_000
    shutdown_server(server, grace_ms)
    var closed_at = __await idle^.join()
    var s = __await slow^.join()
    var done = now_ns() // 1_000_000
    ready.free()
    return String(closed_at - t0, "|", done - t0, "|", s)


def test_graceful_shutdown() raises:
    var server = start_app(workers=2)
    var port = server.port()
    var rt = Runtime()
    var r = rt.block_on(shutdown_scenario(Int(Pointer(to=server)), port, 2000))
    _ = server.join()
    var refused = run_exchange(port, "GET / HTTP/1.1\r\nHost: t\r\n\r\n", 500)
    var parts = r.split("|")
    var idle_ms = Int(parts[0])
    var slow_ms = Int(parts[1])
    var slow = String(parts[2])
    assert_true(idle_ms >= 0 and idle_ms < 200, r)  # closed at once
    assert_true(slow_ms >= 150 and slow_ms < 1000, r)  # finished, not cut off
    assert_true(slow.startswith("HTTP/1.1 200 OK"), slow)
    assert_true(slow.find("Connection: close\r\n") != -1, slow)
    assert_true(slow.endswith("slept"), slow)
    assert_equal(refused, "CONNECT-FAILED")


__async def grace_scenario(server: Int, port: Int) -> String:
    var slow = spawn(exchange(port, Int(FOREVER.ptr()), FOREVER.byte_length(), 5000))
    _ = __await sleep_ms(50)
    var t0 = now_ns() // 1_000_000
    shutdown_server(server, 200)
    var s = __await slow^.join()
    return String(now_ns() // 1_000_000 - t0, "|", s)


def test_shutdown_cancels_after_grace() raises:
    var server = start_app(workers=1)
    var rt = Runtime()
    var r = rt.block_on(grace_scenario(Int(Pointer(to=server)), server.port()))
    var t0 = now_ns_outside()
    _ = server.join()
    var join_ms = (now_ns_outside() - t0) // 1_000_000
    var bar = r.find("|")
    var ms = Int(String(r[byte=:bar]))
    var resp = String(r[byte = bar + 1 :])
    assert_true(ms >= 150 and ms < 1500, r)
    # The handler was cancelled: it returned nonzero, so a 500 (or nothing,
    # if the connection was already closing).
    assert_true(resp == "" or resp.startswith("HTTP/1.1 500 "), resp)
    assert_true(join_ms < 1000, String(join_ms))


def now_ns_outside() -> Int:
    from std.time import monotonic

    return monotonic()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
