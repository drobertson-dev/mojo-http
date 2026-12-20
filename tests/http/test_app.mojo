# The application interface over HTTP/1.1 (Milestone 10): async handlers
# (responses after an await, streamed responses, bodies read as they
# arrive), the router, and graceful shutdown. Raw TCP clients, as in
# test_server.mojo.

from std.atomic import Atomic, Ordering
from std.os import remove
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.sys import CompilationTarget
from std.time import sleep

from mojo_http.http import (
    AccessLog,
    ProxyHeaders,
    App,
    Endpoint,
    ERR_BUSY,
    ERR_TOO_LARGE,
    HttpServer,
    Request,
    Response,
    ResponseInfo,
    Router,
    ServerConfig,
)
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.parser import find_head_end
from mojo_http.http.lifecycle import connection_share, grace_deadline_ns
from mojo_http.http.server import _buf, _conn
from mojo_http.net import connect
from mojo_http.platform.socket import format_ipv4
from mojo_http.runtime import Channel, Runtime, now_ns, sleep_ms, spawn


# ------------------------------------------------------------ server side


def index(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("index")


def show_peer(req: Request, res: Response):
    res.text(String(format_ipv4(req.peer_ip()), " ", req.peer_port()))


def show_user(req: Request, res: Response):
    res.text(String("user ", req.param("id")))


def put_user(req: Request, res: Response):
    res.text(String("put ", req.param("id"), " ", req.body()))


def show_post(req: Request, res: Response):
    res.text(String("user ", req.param("id"), " post ", req.param("post")))


__async def show_rest(req: Request, res: Response) -> Int:
    res.text(String("rest=", req.param("path")))
    return 0


def show_target(req: Request, res: Response):
    res.text(req.target())  # as sent: escapes kept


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
    var p = alloc(Layout[Int](length=2))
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
    dealloc(ThinAllocation(unsafe_owned_ptr=a).unsafe_with_layout(Layout[Int](length=2)))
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
        acc_add(acc, Int(req.chunk_bytes().unsafe_ptr()), n)


__async def echo_all(req: Request, res: Response) -> Int:
    var r = __await req.read_body()
    if r == -413:
        res.status(413)
        res.text("too large")
        return 0
    if r != 0:
        return 1
    res.write_bytes(req.body_bytes())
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


__async def nap(req: Request, res: Response) -> Int:
    """300 ms, then "rested"; nothing if the sleep was cut short."""
    var st = __await sleep_ms(300)
    res.text("rested")
    return 0 if st.ok() else 1


__async def forever(req: Request, res: Response) -> Int:
    var st = __await sleep_ms(30_000)
    res.text("woke")
    return 0 if st.ok() else 1


# Contract rules (docs/APP-CONTRACT.md) ------------------------------------


@no_inline
def query_cell(req: Request) -> Int:
    """The address passed as `?cell=N` (test plumbing)."""
    try:
        return Int(String(req.query())[byte=5:])
    except:
        return 0


@no_inline
def cell_put(cell: Int, i: Int, v: Int):
    Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)[unsafe_offset=i] = v


@no_inline
def probe_stale(cell: Int, req: Request, res: Response):
    """What a handle sees once its request is over."""
    var bits = 0
    if req.path().byte_length() == 0:
        bits |= 1
    if not req.is_live():
        bits |= 2
    if res.committed():
        bits |= 4
    if req.header("host").byte_length() == 0:
        bits |= 8
    res.text("must not reach anything")
    cell_put(cell, 0, bits)


__async def late_use(req: Request, res: Response, cell: Int) -> Int:
    _ = __await sleep_ms(80)  # the request is over; the connection serves the next
    probe_stale(cell, req, res)
    var sent = __await res.send("late")
    var got = __await req.read()
    cell_put(cell, 1, sent)
    cell_put(cell, 2, got)
    var t0 = now_ns()
    var st = __await req.context().sleep_ms(1000)  # must not wait at all
    cell_put(cell, 3, 1 if not st.ok() and now_ns() - t0 < 50_000_000 else 0)
    return 0


__async def stale(req: Request, res: Response) -> Int:
    spawn(late_use(req, res, query_cell(req))).detach()
    res.text("started")
    return 0


__async def second_reader(req: Request) -> Int:
    _ = __await sleep_ms(20)
    return __await req.read()


__async def busy_read(req: Request, res: Response) -> Int:
    var j = spawn(second_reader(req))
    var n = __await req.read()
    var other = __await j^.join()
    res.text(String(n, " ", other))
    return 0


__async def commit_rules(req: Request, res: Response) -> Int:
    res.status(201)
    res.header("X-A", "1")
    res.header("Transfer-Encoding", "gzip")  # the server's own: refused
    res.header("Connection", "upgrade")
    res.text("pre;")
    var before = res.committed()
    if __await res.send("") != 0:
        return 1
    res.status(500)
    res.header("X-B", "2")
    res.text("replaced")
    res.write("appended")
    var after = res.committed()
    if __await res.send(String("post;", before, ";", after)) != 0:
        return 1
    return 0


def too_big(req: Request, res: Response):
    var block = List[UInt8](length=1 << 20, fill=97)
    for _ in range(65):
        res.write_bytes(Span(block))


__async def ctx_sleep(req: Request, res: Response) -> Int:
    var cx = req.context()
    var t0 = cx.now_ns()
    var st = __await cx.sleep_ms(30)
    res.text(String(st.ok(), " ", (cx.now_ns() - t0) // 1_000_000 >= 25, " ", cx.cancelled()))
    return 0


def field_rules(req: Request, res: Response):
    res.header("X-Tab", "a\tb")  # HTAB is allowed
    res.header("X-Ctl", "a\x01b")  # the rest are refused: a control byte,
    res.header("X-Del", "a\x7fb")  # DEL,
    res.header("X Bad", "1")  # a name that isn't a token,
    res.header("X-Split", "a\r\nX-Evil: 1")  # response splitting
    res.text("fields")


def literal_fields(req: Request, res: Response):
    # More literal fields than a worker remembers at once, with ones it refuses
    # among them.
    res.header("X-One", "1")
    res.header("X-Two", "2")
    res.header("Content-Length", "999")  # the server's own
    res.header("X-Three", "3")
    res.header("X-Split", "a\r\nX-Evil: 1")
    res.header("X-Four", "4")
    res.header("X-Five", "5")
    res.header("X-Six", "6")
    res.header("X-One", "uno")  # the name again, with another value
    res.text("literal")


def no_body(req: Request, res: Response):
    var q = req.query()
    res.status(304 if q == "304" else 204)
    res.text("dropped")  # never sent: 204 and 304 have no body


def bytes_info(req: Request, res: Response):
    res.header("X-Len", String(req.body_len()))
    res.header("X-Text-Len", String(req.body().byte_length()))
    res.write_bytes(req.body_bytes())


@no_inline
def flood_block() -> Int:
    var m = alloc(Layout[UInt8](length=65536))
    for i in range(65536):
        m.unsafe_ptr()[unsafe_offset=i] = 120
    return Int(m^.unsafe_leak())


@no_inline
def free_block(addr: Int):
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[UInt8](length=65536)))


__async def flood(req: Request, res: Response) -> Int:
    """Sends until a send fails; records why."""
    var cell = query_cell(req)
    var block = flood_block()
    while True:
        var r = __await res.send_bytes(block, 65536)
        if r != 0:
            free_block(block)
            cell_put(cell, 0, r)
            return 1


__async def declared(req: Request, res: Response) -> Int:
    """A 10-byte body declared up front: ?exact sends it, ?short stops at
    5, ?long tries an 11th byte (refused)."""
    res.content_length(10)
    if __await res.send("01234") != 0:
        return 1
    if req.query() == "short":
        return 0
    if __await res.send("56789") != 0:
        return 1
    if req.query() == "long":
        return 0 if __await res.send("X") == ERR_TOO_LARGE else 1
    return 0


__async def declared_edges(req: Request, res: Response) -> Int:
    """?overflow: a first send whose buffered prefix already exceeds the
    declared length is refused, nothing committed, and the handler answers
    within it. ?zero: an empty body declared. ?late: content_length after
    commitment changes nothing. ?mismatch: a buffered body contradicting
    the declared length becomes a 500."""
    var q = req.query()
    if q == "overflow":
        res.content_length(1)
        res.write("ab")
        var r = __await res.send("")
        res.header("X-Send", String(r))
        res.text("a")
        return 0
    if q == "zero":
        res.content_length(0)
        return 0 if __await res.send("") == 0 else 1
    if q == "late":
        res.content_length(10)
        if __await res.send("01234") != 0:
            return 1
        res.content_length(5)  # committed: no effect
        return 0 if __await res.send("56789") == 0 else 1
    res.content_length(10)
    res.text("short")
    return 0


def build_app() -> Router:
    var r = Router()
    r.get("/", index)
    r.get("/users/:id", show_user)
    r.get("/peer", show_peer)
    r.put("/users/:id", put_user)
    r.get("/users/:id/posts/:post", show_post)
    r.get[show_rest]("/files/*path")
    r.get("/target/*rest", show_target)
    r.get[later]("/later")
    r.get[parts]("/parts")
    r.post[count_body]("/count")
    r.post[echo_all]("/echo")
    r.post[ignore_body]("/ignore")
    r.get[fail_early]("/fail")
    r.get[fail_mid]("/fail-mid")
    r.get[sleepy]("/sleepy")
    r.get[forever]("/forever")
    r.get[nap]("/nap")
    r.get[stale]("/stale")
    r.post[busy_read]("/busy")
    r.get[commit_rules]("/commit")
    r.get("/too-big", too_big)
    r.get[ctx_sleep]("/ctx")
    r.post("/bytes", bytes_info)
    r.get[flood]("/flood")
    r.get[declared]("/declared")
    r.get[declared_edges]("/declared-edges")
    r.get("/no-body", no_body)
    r.get("/field-rules", field_rules)
    r.get("/literal-fields", literal_fields)
    return r^


def start_app(workers: Int = 2, shutdown_grace_ms: Int = 0) raises -> HttpServer:
    var cfg = ServerConfig.default()
    cfg.max_body = 64 * 1024
    if shutdown_grace_ms > 0:
        cfg.shutdown_grace_ms = shutdown_grace_ms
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
def buf_clear(addr: Int):
    BufPtr(unsafe_from_address=addr)[].clear()


@no_inline
def buf_contains(addr: Int, text: StringSpan) -> Bool:
    return text in BufPtr(unsafe_from_address=addr)[].to_string()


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
comptime NAP = "GET /nap HTTP/1.1\r\nHost: t\r\n\r\n"


def count(s: String, sub: StringSpan) -> Int:
    var n = 0
    var i = s.find(sub).or_else(-1)
    while i != -1:
        n += 1
        i = s.find(sub, i + 1).or_else(-1)
    return n


def body_of(resp: String) -> String:
    var i = resp.find("\r\n\r\n").or_else(-1)
    if i < 0:
        return "NO-BODY"
    return String(resp[byte = i + 4 :])


def dechunk(body: String) -> String:
    """Decode a chunked body; "UNTERMINATED:..." without the last chunk."""
    var out = String()
    var i = 0
    while True:
        var eol = body.find("\r\n", i).or_else(-1)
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


def test_pipelined_params_and_async_handlers() raises:
    """Route parameters and async handlers on requests that arrive behind others,
    with the read cursor away from the buffer's start."""
    var server = start_app()
    var req = String("GET /users/7 HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "GET /users/8/posts/9 HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /later HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /users/10 HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 6\r\n\r\npayloa"
    req += "GET /users/11 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 6, resp)
    var at = 0
    for want in ["user 7", "user 8 post 9", "later /later", "user 10", "payloa", "user 11"]:
        var i = resp.find(want, at).or_else(-1)
        assert_true(i >= 0, String("missing ", want, " in ", resp))
        at = i + want.byte_length()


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
    var second = resp.find("HTTP/1.1 200 OK", 10).or_else(-1)
    assert_true(second > 0, resp)
    var first = String(resp[byte=:second])
    assert_true("Transfer-Encoding: chunked\r\n" in first, first)
    assert_true("X-Kind: parts\r\n" in first, first)
    assert_true("Content-Length" not in first, first)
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
    assert_true(String(expected_acc(body), " 0") in resp, resp)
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
    assert_true("Connection: close\r\n" in over, over)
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
    assert_true("Connection: close\r\n" in closed, closed)
    assert_equal(body_of(closed), "ignored")


def test_handler_failures() raises:
    var server = start_app()
    var early = run_exchange(server.port(), "GET /fail HTTP/1.1\r\nHost: t\r\n\r\n")
    var mid = run_exchange(server.port(), "GET /fail-mid HTTP/1.1\r\nHost: t\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(early.startswith("HTTP/1.1 500 "), early)
    assert_true("Connection: close\r\n" in early, early)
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
    var second = resp.find("HTTP/1.1 200 OK", 10).or_else(-1)
    var first = String(resp[byte=:second])
    assert_true(first.endswith("\r\n\r\n"), first)  # no body at all
    assert_true("p0;" not in first, first)
    assert_true(resp.endswith("index"), resp)


def name_only(req: Request, res: Response):
    res.text(String("name ", req.param("name")))


def test_options_star_asks_no_route() raises:
    # "*" is no path: a pattern one segment long is not matched against it.
    var r = Router()
    r.get("/:name", name_only)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var p = server.port()
    var star = run_exchange(p, "OPTIONS * HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var named = run_exchange(p, "GET /x HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(star.startswith("HTTP/1.1 204 "), star)
    assert_true("Allow: GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS\r\n" in star, star)
    assert_equal(body_of(named), "name x")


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
    # A method HTTP doesn't define and no route takes is not implemented, on
    # a path the router knows; on one it doesn't, the path is the answer.
    var unknown = run_exchange(p, "FOOBAR /users/1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var unknown_nowhere = run_exchange(p, "FOOBAR /nope HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var trace = run_exchange(p, "TRACE /users/1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var star = run_exchange(p, "OPTIONS * HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var options = run_exchange(p, "OPTIONS /users/1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var connect_star = run_exchange(p, "CONNECT * HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(unknown.startswith("HTTP/1.1 501 "), unknown)
    assert_true("Allow:" not in unknown, unknown)
    assert_true(unknown_nowhere.startswith("HTTP/1.1 404 "), unknown_nowhere)
    assert_true(trace.startswith("HTTP/1.1 405 "), trace)  # known to HTTP, not taken here
    assert_true(star.startswith("HTTP/1.1 204 "), star)
    assert_true("Allow: GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS\r\n" in star, star)
    assert_true(options.startswith("HTTP/1.1 405 "), options)
    assert_true(" 204 " not in connect_star and " 200 " not in connect_star, connect_star)  # never a 2xx to CONNECT
    assert_equal(body_of(user), "user 42")
    assert_equal(body_of(post), "user 42 post 7")
    assert_equal(body_of(rest), "rest=a/b/c.txt")
    assert_equal(body_of(rest_empty), "rest=")
    assert_equal(body_of(put), "put 9 abc")
    assert_true(wrong.startswith("HTTP/1.1 405 "), wrong)
    assert_true("Allow: GET, HEAD, PUT\r\n" in wrong, wrong)  # a GET route answers HEAD
    assert_true(missing.startswith("HTTP/1.1 404 "), missing)
    assert_true(empty_param.startswith("HTTP/1.1 404 "), empty_param)
    assert_true(head.startswith("HTTP/1.1 200 OK"), head)
    assert_true("Content-Length: 6\r\n" in head, head)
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
    """`grace_ms` -1: the server's own setting."""
    if grace_ms < 0:
        Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=addr)[].shutdown()
    else:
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


struct WhichWorker(App):
    """Answers with the worker that took the connection."""

    var id: String

    def __init__(out self):
        self.id = String()

    def start(mut self, worker: Int):
        self.id = String("worker=", worker)

    def endpoint(mut self, req: Request) -> Endpoint:
        req.add_param("*worker", self.id)
        return Endpoint.call(answer_worker)


def answer_worker(req: Request, res: Response):
    res.text(req.param("*worker"))


comptime WHICH = "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"


@no_inline
def worker_bit(resp: String) -> Int:
    var at = resp.find("worker=").or_else(-1)
    if at < 0:
        return 0
    return 1 << (Int(resp.as_bytes()[at + 7]) - 48)


__async def which_workers(port: Int, n: Int) -> Int:
    """`n` connections one after another: the set of workers that took
    them, one bit each."""
    var mask = 0
    var i = 0
    while i < n:
        var r = __await spawn(exchange(port, Int(WHICH.ptr()), WHICH.byte_length(), 3000)).join()
        mask |= worker_bit(r)
        i += 1
    return mask


def test_workers_share_new_connections() raises:
    # On Linux each worker has its own SO_REUSEPORT socket, and the kernel
    # spreads connections between them by their addresses, even when they
    # arrive one at a time. (A shared socket goes to whichever worker
    # wakes first, which may be the same one every time.)
    var server = HttpServer.start(WhichWorker(), "127.0.0.1", 0, workers=4)
    var rt = Runtime()
    var mask = rt.block_on(which_workers(server.port(), 64))
    server.stop()
    _ = server.join()
    var busy = 0
    for k in range(4):
        busy += (mask >> k) & 1
    comptime if CompilationTarget.is_linux():
        assert_true(busy >= 3, String("workers that took connections: ", busy, " (mask ", mask, ")"))
    else:
        assert_true(busy >= 1, String("mask ", mask))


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
    assert_true("Connection: close\r\n" in slow, slow)
    assert_true(slow.endswith("slept"), slow)
    assert_equal(refused, "CONNECT-FAILED")


__async def grace_scenario(server: Int, port: Int, grace_ms: Int = 200) -> String:
    var slow = spawn(exchange(port, Int(FOREVER.ptr()), FOREVER.byte_length(), 5000))
    _ = __await sleep_ms(50)
    var t0 = now_ns() // 1_000_000
    shutdown_server(server, grace_ms)
    var s = __await slow^.join()
    return String(now_ns() // 1_000_000 - t0, "|", s)


def test_shutdown_cancels_after_grace() raises:
    var server = start_app(workers=1)
    var rt = Runtime()
    var r = rt.block_on(grace_scenario(Int(Pointer(to=server)), server.port()))
    var t0 = now_ns_outside()
    _ = server.join()
    var join_ms = (now_ns_outside() - t0) // 1_000_000
    var bar = r.find("|").or_else(-1)
    var ms = Int(String(r[byte=:bar]))
    var resp = String(r[byte = bar + 1 :])
    assert_true(ms >= 150 and ms < 1500, r)
    # The handler was cancelled: the connection just closes (no 500 for a
    # failure the cancellation caused).
    assert_equal(resp, "")
    assert_true(join_ms < 1000, String(join_ms))


__async def settings_grace_scenario(server: Int, port: Int) -> String:
    """A request in its handler (/nap, with 250 ms to go) when a shutdown
    with no figure starts: what it was answered, nothing if it was cancelled."""
    var slow = spawn(exchange(port, Int(NAP.ptr()), NAP.byte_length(), 5000))
    _ = __await sleep_ms(50)
    shutdown_server(server, -1)
    return __await slow^.join()


def _answer_under_grace(shutdown_grace_ms: Int) raises -> String:
    var cfg = ServerConfig.default()
    cfg.max_body = 64 * 1024
    cfg.shutdown_grace_ms = shutdown_grace_ms
    var server = HttpServer.start(build_app(), "127.0.0.1", 0, workers=1, config=cfg)
    var rt = Runtime()
    var r = rt.block_on(settings_grace_scenario(Int(Pointer(to=server)), server.port()))
    _ = server.join()
    return r


def test_shutdown_takes_its_grace_from_the_settings() raises:
    # A shutdown given no figure waits `shutdown_grace_ms`. What shows it is
    # what a request in its handler is answered, not how long the stop took:
    # a grace the handler fits in lets it answer, one it doesn't cancels it,
    # and the default (10 s) would have let both.
    assert_equal(ServerConfig.default().shutdown_grace_ms, 10_000)
    assert_true(_answer_under_grace(5_000).endswith("rested"))
    assert_equal(_answer_under_grace(20), "")  # cancelled, not answered


def test_a_grace_of_any_length() raises:
    # No grace, or less, ends at once; a grace has no most, and one that the
    # clock can't count is no deadline, not one already past.
    var now = 5_000_000_000
    var never = 1 << 62
    assert_equal(grace_deadline_ns(now, 0), now)
    assert_equal(grace_deadline_ns(now, -1), now)
    assert_equal(grace_deadline_ns(now, Int.min), now)
    assert_equal(grace_deadline_ns(now, 1), now + 1_000_000)
    assert_equal(grace_deadline_ns(now, 10_000), now + 10_000_000_000)
    assert_equal(grace_deadline_ns(now, 1_000_000_000_000), now + 1_000_000_000_000_000_000)
    var later = 0
    for ms in [4_611_686_018_421, 4_611_686_018_422, 4_611_686_018_428, 9_223_372_036_853, 9_223_372_036_854, 9_000_000_000_000_000, Int.max - 1, Int.max]:
        var d = grace_deadline_ns(now, ms)
        assert_true(d <= never, String(ms))
        if d > now + 1_000_000_000_000_000_000:
            later += 1
    assert_equal(later, 8)
    assert_equal(grace_deadline_ns(now, Int.max), never)
    assert_equal(grace_deadline_ns(never - 1, 1), never)
    # And through a server: a request in its handler when a stop with such
    # a grace begins is answered; with no grace it is cancelled.
    assert_true(_answer_under_grace(9_000_000_000_000_000).endswith("rested"))
    assert_true(_answer_under_grace(Int.max).endswith("rested"))
    assert_equal(_answer_under_grace(0), "")
    assert_equal(_answer_under_grace(-1), "")


def test_stale_handles_fail_safely() raises:
    # A handle kept past its request, used while the same connection serves
    # the next one: empty views, refused changes, ERR_CLOSED.
    var server = start_app(workers=1)
    var cell = alloc(Layout[Int](length=4))
    for i in range(4):
        cell.unsafe_ptr()[unsafe_offset=i] = 99
    var addr = Int(cell.unsafe_ptr())
    var req = String("GET /stale?cell=", addr, " HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "GET /sleepy HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    var bits = cell.unsafe_ptr()[unsafe_offset=0]
    var sent = cell.unsafe_ptr()[unsafe_offset=1]
    var got = cell.unsafe_ptr()[unsafe_offset=2]
    var slept = cell.unsafe_ptr()[unsafe_offset=3]
    dealloc(cell^)
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 2, resp)
    assert_true("must not reach" not in resp, resp)
    assert_true(resp.endswith("slept"), resp)
    assert_equal(bits, 15)
    assert_equal(sent, -2)  # ERR_CLOSED
    assert_equal(got, -2)
    assert_equal(slept, 1)  # a stale context's sleep: CANCELLED at once


__async def head_then_body(port: Int, head: Int, hn: Int, body: Int, bn: Int, delay_ms: Int, piece: Int) -> String:
    """Send the head, then the body `piece` bytes at a time, `delay_ms`
    apart (the first after `delay_ms`); read until the server closes."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(head, hn)
    var sent = 0
    while sent < bn:
        _ = __await sleep_ms(delay_ms)
        var k = min(piece, bn - sent)
        _ = __await c.stream.write_all(body + sent, k)
        sent += k
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def run_head_then_body(port: Int, head: String, body: String, delay_ms: Int, piece: Int) -> String:
    var rt = Runtime()
    var s = rt.block_on(
        head_then_body(
            port, Int(head.unsafe_ptr()), head.byte_length(), Int(body.unsafe_ptr()), body.byte_length(), delay_ms, piece
        )
    )
    _ = head
    _ = body
    return s


def test_concurrent_reads_rejected() raises:
    var server = start_app()
    var resp = run_head_then_body(
        server.port(), "POST /busy HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: 5\r\n\r\n", "hello", 150, 5
    )
    server.stop()
    _ = server.join()
    assert_equal(body_of(resp), String("5 ", ERR_BUSY))


def test_commitment_rules() raises:
    var server = start_app()
    var resp = run_exchange(server.port(), "GET /commit HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var big = run_exchange(server.port(), "GET /too-big HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 201 "), resp)
    assert_true("X-A: 1\r\n" in resp, resp)
    assert_true("X-B" not in resp, resp)
    assert_equal(count(resp, "Transfer-Encoding"), 1, resp)  # ours: chunked
    assert_true("upgrade" not in resp and "gzip" not in resp, resp)
    assert_equal(dechunk(body_of(resp)), "pre;post;False;True")
    assert_true(big.startswith("HTTP/1.1 500 "), String(big[byte = 0 : min(100, big.byte_length())]))


def test_request_context() raises:
    var server = start_app()
    var resp = run_exchange(server.port(), "GET /ctx HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_equal(body_of(resp), "True True False")


def raw_request(head: String, body: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    for b in head.as_bytes():
        out.append(b)
    for b in body:
        out.append(b)
    return out^


def sandwich(prefix: String, mid: List[UInt8], suffix: String) -> List[UInt8]:
    var out = raw_request(prefix, mid)
    for b in suffix.as_bytes():
        out.append(b)
    return out^


def run_raw(port: Int, req: List[UInt8]) -> String:
    var rt = Runtime()
    var s = rt.block_on(exchange(port, Int(req.unsafe_ptr()), len(req), 3000))
    _ = req
    return s


def test_bodies_are_bytes_and_heads_are_text() raises:
    # Field values are bytes too (test_header_values has the cases); the
    # target is ASCII.
    var server = start_app()
    var p = server.port()
    var bin: List[UInt8] = [0xFF, 0x00, 0x61]
    var e_acute: List[UInt8] = [0xC3, 0xA9]
    var overlong: List[UInt8] = [0xC0, 0xAF]
    var tail = String(" HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var head = String("GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\nX-V: ")
    var bytes = run_raw(p, raw_request("POST /bytes HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: 3\r\n\r\n", bin))
    var bad_target = run_raw(p, sandwich("GET /caf", e_acute, tail))  # raw UTF-8: percent-encode it
    var good_target = run_raw(p, sandwich("GET /caf%C3%A9", List[UInt8](), tail))
    var obs_field = run_raw(p, sandwich(head, overlong, "\r\n\r\n"))
    var good_field = run_raw(p, sandwich(head, e_acute, "\r\n\r\n"))
    server.stop()
    _ = server.join()
    assert_true("X-Len: 3\r\n" in bytes, bytes)
    assert_true("X-Text-Len: 0\r\n" in bytes, bytes)
    var raw = bytes.as_bytes()
    var n = len(raw)
    assert_true(n >= 3 and raw[n - 3] == 0xFF and raw[n - 2] == 0x00 and raw[n - 1] == 0x61, bytes)
    assert_true(bad_target.startswith("HTTP/1.1 400 "), bad_target)
    assert_true(good_target.startswith("HTTP/1.1 404 "), good_target)  # parsed, no such route
    assert_true(obs_field.startswith("HTTP/1.1 200 "), obs_field)  # not UTF-8: kept as bytes
    assert_true(good_field.startswith("HTTP/1.1 200 "), good_field)


def _hex_digit(c: UInt8) -> Int:
    return Int(c) - 48 if c <= 57 else Int(c) - 87


def test_request_targets() raises:
    # The shared target cases (tests/compat/request-targets.json): ASCII
    # path and query, valid percent triplets; anything else is a 400.
    var text: String
    with open("tests/compat/request-targets.json", "r") as f:
        text = f.read()
    var b = text.as_bytes()
    var server = start_app()
    var p = server.port()
    var cases = 0
    var at = 0
    while True:
        var name_at = text.find('"name": "', at).or_else(-1)
        if name_at < 0:
            break
        var name = String(text[byte = name_at + 9 : text.find('"', name_at + 9).or_else(-1)])
        var i = text.find('"target_hex": "', name_at).or_else(-1) + 15
        var target = List[UInt8]()
        var echo = String()
        while b[i] != 34:
            var v = UInt8(_hex_digit(b[i]) * 16 + _hex_digit(b[i + 1]))
            target.append(v)
            echo += chr(Int(v))
            i += 2
        var a = text.find('"accepted": ', i).or_else(-1)
        var accepted = b[a + 12] == 116  # "t"rue
        var resp = run_raw(p, sandwich("GET ", target, " HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"))
        if accepted:
            assert_true(resp.startswith("HTTP/1.1 200 ") and body_of(resp) == echo, String(name, ": ", resp))
        else:
            assert_true(resp.startswith("HTTP/1.1 400 "), String(name, ": ", resp))
        cases += 1
        at = i
    server.stop()
    _ = server.join()
    assert_equal(cases, 19)


struct ShowViews(App):
    """Answers every request with its path and query views."""

    def __init__(out self):
        pass

    def endpoint(mut self, req: Request) -> Endpoint:
        return Endpoint.call(show_views)


def show_views(req: Request, res: Response):
    res.text(String(req.path(), "|", req.query()))


def _json_text(text: String, key: String, at: Int) -> String:
    """The string after `"key": ` from `at`, or "null"."""
    var i = text.find(String('"', key, '": '), at).or_else(-1) + key.byte_length() + 4
    if text.as_bytes()[i] != 34:
        return "null"
    return String(text[byte = i + 1 : text.find('"', i + 1).or_else(-1)])


def test_response_field_rules() raises:
    # Names are tokens; values are visible ASCII, SP, HTAB and obs-text.
    var server = start_app()
    var resp = run_exchange(server.port(), "GET /field-rules HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 200 ") and "\r\nX-Tab: a\tb\r\n" in resp, resp)
    assert_true("X-Ctl" not in resp and "X-Del" not in resp and "X Bad" not in resp and "X-Evil" not in resp, resp)


def test_literal_fields_are_judged_alike_every_time() raises:
    # A worker judges a field written out in the program once and remembers it
    # (`Response.header`): the fifth response has what the first had, in order,
    # and what was refused the first time is refused each time.
    var server = start_app()
    var one = "GET /literal-fields HTTP/1.1\r\nHost: t\r\n\r\n"
    var last = "GET /literal-fields HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), one + one + one + one + last)
    server.stop()
    _ = server.join()
    var fields = "X-One: 1\r\nX-Two: 2\r\nX-Three: 3\r\nX-Four: 4\r\nX-Five: 5\r\nX-Six: 6\r\nX-One: uno\r\n"
    assert_equal(resp.count("HTTP/1.1 200 "), 5, resp)
    assert_equal(resp.count(fields), 5, resp)
    assert_equal(resp.count("Content-Length: 7\r\n"), 5, resp)
    assert_true("999" not in resp and "X-Split" not in resp and "X-Evil" not in resp, resp)


def hex_of(b: Span[UInt8, _]) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for x in b:
        out += digits[byte = Int(x >> 4) : Int(x >> 4) + 1]
        out += digits[byte = Int(x & 15) : Int(x & 15) + 1]
    return out^


struct HeaderViews(App):
    """X-V's views (`/hv`), or a response field X-V set from the query's hex
    with `header_bytes` (`/rv?HEX`)."""

    def __init__(out self):
        pass

    def endpoint(mut self, req: Request) -> Endpoint:
        return Endpoint.call(header_views)


def header_views(req: Request, res: Response):
    if req.path() == "/rv":
        var q = req.query().as_bytes()
        var v = List[UInt8]()
        for k in range(0, len(q) - 1, 2):
            v.append(UInt8(_hex_digit(q[k]) * 16 + _hex_digit(q[k + 1])))
        res.header_bytes("X-V", v)
        res.text("rv")
        return
    res.text(String(hex_of(req.header_bytes("x-v")), "|", hex_of(req.header("x-v").as_bytes()), "|", req.has_header("x-v")))


def test_header_values() raises:
    # The shared header-value cases (tests/compat/header-values.json): obs-text
    # kept as bytes, the text view empty unless UTF-8, other controls a 400;
    # response values sent as given, or refused.
    var text: String
    with open("tests/compat/header-values.json", "r") as f:
        text = f.read()
    var server = HttpServer.start(HeaderViews(), "127.0.0.1", 0, workers=1)
    var p = server.port()
    var cases = 0
    var at = text.find('"cases"').or_else(-1)
    var end = text.find('"response_cases"').or_else(-1)
    while True:
        var name_at = text.find('"name": "', at).or_else(-1)
        if name_at < 0 or name_at > end:
            break
        var name = _json_text(text, "name", name_at)
        var value = List[UInt8]()
        var hx = _json_text(text, "value_hex", name_at).as_bytes()
        for k in range(0, len(hx) - 1, 2):
            value.append(UInt8(_hex_digit(hx[k]) * 16 + _hex_digit(hx[k + 1])))
        var a = text.find('"h1_accepted": ', name_at).or_else(-1)
        var resp = run_raw(p, sandwich("GET /hv HTTP/1.1\r\nHost: t\r\nX-V:", value, "\r\nConnection: close\r\n\r\n"))
        if text.as_bytes()[a + 15] == 116:  # "t"rue
            var bytes_hex = _json_text(text, "bytes_hex", name_at)
            var t = text.find('"text": ', name_at).or_else(-1) + 8
            var text_hex = bytes_hex if text.as_bytes()[t] != 110 else String()  # "n"ull: empty
            var want = String(bytes_hex, "|", text_hex, "|True")
            assert_true(resp.startswith("HTTP/1.1 200 ") and body_of(resp) == want, String(name, ": ", want, " ", resp))
        else:
            assert_true(resp.startswith("HTTP/1.1 400 "), String(name, ": ", resp))
        cases += 1
        at = a
    var sent = 0
    while True:
        var name_at = text.find('"name": "', at).or_else(-1)
        if name_at < 0:
            break
        var name = _json_text(text, "name", name_at)
        var hx = _json_text(text, "value_hex", name_at)
        var resp = run_exchange(p, String("GET /rv?", hx, " HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"))
        var head = resp.as_bytes()
        var field = String("\r\nX-V: ").as_bytes()
        var found = -1
        for k in range(len(head) - len(field)):
            var same = True
            for j in range(len(field)):
                if head[k + j] != field[j]:
                    same = False
                    break
            if same:
                found = k + len(field)
                break
        var got = List[UInt8]()
        if found >= 0:
            while head[found] != 13:
                got.append(head[found])
                found += 1
        var s_at = text.find('"sent": ', name_at).or_else(-1) + 8
        if text.as_bytes()[s_at] == 116:  # "t"rue
            assert_equal(hex_of(got), hx, name)
            sent += 1
        else:
            assert_true(found < 0 and "X-Evil" not in resp, String(name, ": ", resp))
        at = s_at
    server.stop()
    _ = server.join()
    assert_equal(cases, 14)
    assert_equal(sent, 3)


def test_request_target_forms() raises:
    # The shared target-form cases (tests/compat/request-target-forms.json):
    # absolute-form's path follows the authority ("/" when there is none),
    # "*" is OPTIONS's only, and the rest is a 400.
    var text: String
    with open("tests/compat/request-target-forms.json", "r") as f:
        text = f.read()
    var b = text.as_bytes()
    var server = HttpServer.start(ShowViews(), "127.0.0.1", 0, workers=1)
    var p = server.port()
    var cases = 0
    var at = 0
    while True:
        var name_at = text.find('"name": "', at).or_else(-1)
        if name_at < 0:
            break
        var name = _json_text(text, "name", name_at)
        var method = _json_text(text, "method", name_at)
        var i = text.find('"target_hex": "', name_at).or_else(-1) + 15
        var target = List[UInt8]()
        while b[i] != 34:
            target.append(UInt8(_hex_digit(b[i]) * 16 + _hex_digit(b[i + 1])))
            i += 2
        var a = text.find('"h1_accepted": ', i).or_else(-1)
        var resp = run_raw(p, sandwich(method + " ", target, " HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"))
        if b[a + 15] == 116:  # "t"rue
            var views = String(_json_text(text, "path", i), "|", _json_text(text, "query", i))
            assert_true(resp.startswith("HTTP/1.1 200 ") and body_of(resp) == views, String(name, ": ", resp))
        else:
            assert_true(resp.startswith("HTTP/1.1 400 "), String(name, ": ", resp))
        cases += 1
        at = a
    # CONNECT's authority-form has neither path nor query.
    var connect = run_exchange(p, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_equal(cases, 12)
    assert_true(connect.startswith("HTTP/1.1 200 ") and body_of(connect) == "|", connect)


def test_body_idle_timeout_and_deadline() raises:
    var cfg = ServerConfig.default()
    cfg.body_idle_timeout_ms = 200
    var idle_server = HttpServer.start(build_app(), "127.0.0.1", 0, workers=1, config=cfg)
    # Five of ten bytes, then nothing: the read gives up after 200 ms.
    var t0 = now_ns_outside()
    var stalled = run_head_then_body(
        idle_server.port(), "POST /count HTTP/1.1\r\nHost: t\r\nContent-Length: 10\r\n\r\nabcde", "", 0, 1
    )
    var stalled_ms = (now_ns_outside() - t0) // 1_000_000
    # A body trickling in a byte every 100 ms keeps the idle timer happy.
    var slow = run_head_then_body(
        idle_server.port(), "POST /count HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: 6\r\n\r\n", "abcdef", 100, 1
    )
    idle_server.stop()
    _ = idle_server.join()
    cfg.body_idle_timeout_ms = 1000
    cfg.body_deadline_ms = 300
    var deadline_server = HttpServer.start(build_app(), "127.0.0.1", 0, workers=1, config=cfg)
    var cut = run_head_then_body(
        deadline_server.port(), "POST /count HTTP/1.1\r\nHost: t\r\nContent-Length: 10\r\n\r\n", "abcdefghij", 100, 1
    )
    deadline_server.stop()
    _ = deadline_server.join()
    assert_equal(body_of(stalled), String(expected_acc("abcde"), " -3"))  # ERR_TIMED_OUT
    assert_true(stalled_ms >= 150 and stalled_ms < 1500, String(stalled_ms))
    assert_equal(body_of(slow), String(expected_acc("abcdef"), " 0"))
    var b = body_of(cut)
    assert_true(b.endswith(" -3") and not b.startswith("10 "), cut)


struct WorkerApp(App):
    """Worker-local state: its worker's name (set in `start`), and a shared
    counter of `stop` calls."""

    var name: String
    var stops: Int

    def __init__(out self, stops: Int):
        self.name = String()
        self.stops = stops

    def endpoint(mut self, req: Request) -> Endpoint:
        req.add_param("worker", self.name)
        return Endpoint.call(which_worker)

    def start(mut self, worker: Int):
        self.name = String("w", worker)

    def stop(mut self):
        _ = Pointer[Atomic[Int], MutUntrackedOrigin](unsafe_from_address=self.stops)[].fetch_add(1)


def which_worker(req: Request, res: Response):
    res.text(req.param("worker"))


def test_worker_local_applications() raises:
    var mem = alloc(Layout[Atomic[Int]].single())
    mem.unsafe_ptr().unsafe_write(Atomic[Int](0))
    var stops = mem^.unsafe_leak()
    var addr = Int(stops)
    var server = HttpServer.start(WorkerApp(addr), "127.0.0.1", 0, workers=2)
    var names = List[String]()
    for _ in range(12):
        names.append(body_of(run_exchange(server.port(), "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")))
    server.stop()
    _ = server.join()
    var stopped = stops[].load()
    stops.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=stops).unsafe_with_layout(Layout[Atomic[Int]].single()))
    for k in range(len(names)):
        assert_true(names[k] == "w0" or names[k] == "w1", names[k])
    assert_equal(stopped, 2)


__async def no_reader(port: Int, req: Int, n: Int) -> Int:
    """Sends a request, never reads the response."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    _ = __await c.stream.write_all(req, n)
    _ = __await sleep_ms(1500)
    c.stream.close()
    return 0


__async def blocked_send_scenario(server: Int, port: Int, req: Int, n: Int) -> Int:
    var client = spawn(no_reader(port, req, n))
    _ = __await sleep_ms(200)  # the send is blocked by now
    shutdown_server(server, 200)
    return __await client^.join()


def test_cancel_during_blocked_send() raises:
    var server = start_app(workers=1)
    var cell = alloc(Layout[Int](length=1))
    cell.unsafe_ptr()[unsafe_offset=0] = 99
    var req = String("GET /flood?cell=", Int(cell.unsafe_ptr()), " HTTP/1.1\r\nHost: t\r\n\r\n")
    var rt = Runtime()
    _ = rt.block_on(blocked_send_scenario(Int(Pointer(to=server)), server.port(), Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    _ = server.join()
    var why = cell.unsafe_ptr()[unsafe_offset=0]
    dealloc(cell^)
    assert_equal(why, -1)  # ERR_CANCELLED: the grace period ended mid-send


comptime PART1 = "GET /sleepy HTTP/1.1\r\nHost: t\r\n"
comptime PART2 = "\r\n"
comptime PIPELINED = "GET /sleepy HTTP/1.1\r\nHost: t\r\n\r\nGET / HTTP/1.1\r\nHost: t\r\n\r\nGET / HTTP/1.1\r\nHost: t\r\n\r\n"


__async def partial_head_client(port: Int) -> String:
    """Half a head before the shutdown, the rest after it."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(Int(PART1.ptr()), PART1.byte_length())
    _ = __await sleep_ms(150)
    _ = __await c.stream.write_all(Int(PART2.ptr()), PART2.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


__async def late_request_client(port: Int) -> String:
    """A request answered before the shutdown, then another sent after it
    on the same (by then idle) connection: what came after the first."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(Int(INDEX.ptr()), INDEX.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while not buf_contains(buf, "index"):
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return String("EARLY-CLOSE:", take_buf(buf))
        buf_commit(buf, r.n)
    buf_clear(buf)
    _ = __await sleep_ms(150)
    _ = __await c.stream.write_all(Int(INDEX.ptr()), INDEX.byte_length())
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


__async def admission_scenario(server: Int, port: Int) -> String:
    var partial = spawn(partial_head_client(port))
    var piped = spawn(exchange(port, Int(PIPELINED.ptr()), PIPELINED.byte_length(), 3000))
    var late = spawn(late_request_client(port))
    _ = __await sleep_ms(50)
    shutdown_server(server, 2000)
    var a = __await partial^.join()
    var b = __await piped^.join()
    var c = __await late^.join()
    return String(a, "|||", b, "|||", c)


def test_shutdown_admission_boundary() raises:
    # Admitted: a head partly read when the drain is noticed, and the first
    # of several pipelined requests (the rest are dropped). Not admitted: a
    # request sent on an idle connection after the drain closed it.
    var server = start_app(workers=1)
    var rt = Runtime()
    var r = rt.block_on(admission_scenario(Int(Pointer(to=server)), server.port()))
    _ = server.join()
    var parts = r.split("|||")
    var partial = String(parts[0])
    var piped = String(parts[1])
    var late = String(parts[2])
    assert_true(partial.startswith("HTTP/1.1 200 OK") and partial.endswith("slept"), partial)
    assert_true("Connection: close\r\n" in partial, partial)
    assert_equal(count(piped, "HTTP/1.1 "), 1, piped)
    assert_true(piped.endswith("slept") and "Connection: close\r\n" in piped, piped)
    assert_true("HTTP/1.1" not in late, late)


__async def repeated_shutdown(server: Int, port: Int, first_ms: Int, second_ms: Int) -> Int:
    """A request that never finishes; two shutdown calls 50 ms apart: how
    long (ms) until its connection closed."""
    var slow = spawn(exchange(port, Int(FOREVER.ptr()), FOREVER.byte_length(), 8000))
    _ = __await sleep_ms(50)
    var t0 = now_ns()
    shutdown_server(server, first_ms)
    _ = __await sleep_ms(50)
    shutdown_server(server, second_ms)
    _ = __await slow^.join()
    return (now_ns() - t0) // 1_000_000


def test_repeated_shutdown_only_shortens() raises:
    var server = start_app(workers=2)
    var rt = Runtime()
    var shortened = rt.block_on(repeated_shutdown(Int(Pointer(to=server)), server.port(), 5000, 200))
    _ = server.join()
    var server2 = start_app(workers=2)
    var rt2 = Runtime()
    var kept = rt2.block_on(repeated_shutdown(Int(Pointer(to=server2)), server2.port(), 200, 5000))
    _ = server2.join()
    # 5 s, then 200 ms 50 ms later: cancelled ~250 ms after the first call.
    assert_true(shortened >= 200 and shortened < 1500, String(shortened))
    # 200 ms, then 5 s: the first deadline stands.
    assert_true(kept >= 150 and kept < 1500, String(kept))


struct Recording(App):
    """The test app, recording what `on_response` sees (one worker)."""

    var router: Router
    var sink: Int
    """A List[String] on the heap."""

    def __init__(out self, sink: Int):
        self.router = build_app()
        self.sink = sink

    def endpoint(mut self, req: Request) -> Endpoint:
        return self.router.endpoint(req)

    def on_response(mut self, req: Request, info: ResponseInfo):
        Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=self.sink)[].append(
            String(req.method(), " ", req.path(), " ", info.status, " ", info.body_bytes, " ", info.complete)
        )


def test_response_hook_and_stats() raises:
    var mem = alloc(Layout[List[String]].single())
    mem.unsafe_ptr().unsafe_write(List[String]())
    var sink = mem^.unsafe_leak()
    var addr = Int(sink)
    var server = HttpServer.start(Recording(addr), "127.0.0.1", 0, workers=1)
    var p = server.port()
    _ = run_exchange(p, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "GET /nope HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "GET /parts HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "GET /fail HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "GET /fail-mid HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "BLAH\r\n\r\n")
    # A method, then a bad target: still no views, nor an earlier request's.
    _ = run_exchange(p, "GET /a#b HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "GET / HTTP/1.1\r\nHost: t\r\n\r\nGET /a#b HTTP/1.1\r\nHost: t\r\n\r\n")
    sleep(0.1)
    var st = server.stats()
    server.stop()
    _ = server.join()
    var lines = sink[].copy()
    sink.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=sink).unsafe_with_layout(Layout[List[String]].single()))
    var all = String()
    for k in range(len(lines)):
        all += lines[k] + "\n"
    assert_equal(
        all,
        "GET / 200 5 True\nGET /nope 404 14 True\nGET /parts 200 12 True\nGET /fail 500 26 True\n"
        + "GET /fail-mid 200 8 False\n  400 16 True\n  400 16 True\nGET / 200 5 True\n  400 16 True\n",
    )
    assert_equal(st.accepted, 8, String(st))
    assert_equal(st.connections, 0, String(st))
    assert_equal(st.requests, 9, String(st))
    assert_equal(st.s2xx, 3, String(st))
    assert_equal(st.s4xx, 4, String(st))
    assert_equal(st.s5xx, 1, String(st))
    assert_equal(st.aborted, 1, String(st))


struct Reporting(App):
    """The test app, leaving a note on every request it is asked about and
    recording what each report carries: the status, the path, a path
    parameter and the note (one worker)."""

    var router: Router
    var sink: Int
    """A List[String] on the heap."""

    def __init__(out self, sink: Int):
        self.router = build_app()
        self.sink = sink

    def endpoint(mut self, req: Request) -> Endpoint:
        var e = self.router.endpoint(req)
        req._note("probe", 41, 1)
        return e

    def on_response(mut self, req: Request, info: ResponseInfo):
        var a = 0
        var b = 0
        var noted = req._noted("probe", 0, a, b)
        Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=self.sink)[].append(
            String(info.status, " path=", req.path(), " id=", req.param("id"), " note=", noted, " ", a)
        )


def reports(request: String) raises -> String:
    """What `on_response` recorded for the bytes of one connection."""
    var mem = alloc(Layout[List[String]].single())
    mem.unsafe_ptr().unsafe_write(List[String]())
    var sink = mem^.unsafe_leak()
    var server = HttpServer.start(Reporting(Int(sink)), "127.0.0.1", 0, workers=1)
    _ = run_exchange(server.port(), request, 5000)
    server.stop()
    _ = server.join()
    var all = String()
    for k in range(len(sink[])):
        all += sink[][k] + "\n"
    sink.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=sink).unsafe_with_layout(Layout[List[String]].single()))
    return all


comptime USER_7 = "GET /users/7 HTTP/1.1\r\nHost: t\r\n\r\n"
comptime REPORT_7 = "200 path=/users/7 id=7 note=True 41\n"
comptime NOTHING_NOTED = " path= id= note=False 0\n"


def test_a_refused_head_is_reported_with_no_notes() raises:
    # A head the server refuses before it asks the application anything is
    # reported with no path, no parameter and no note, whatever the request
    # before it on the connection left: each kind of refusal.
    assert_equal(reports(String(USER_7) + "NOT A REQUEST\r\n\r\n"), String(REPORT_7) + "400" + NOTHING_NOTED)
    assert_equal(reports(String(USER_7) + "GET / HTTP/9.9\r\nHost: t\r\n\r\n"), String(REPORT_7) + "505" + NOTHING_NOTED)
    assert_equal(reports(String(USER_7) + "GET / HTTP/1.1\r\n\r\n"), String(REPORT_7) + "400" + NOTHING_NOTED)
    assert_equal(
        reports(String(USER_7) + "POST /users/7 HTTP/1.1\r\nHost: t\r\nContent-Length: 1\r\nExpect: 200-ok\r\n\r\n"),
        String(REPORT_7) + "417" + NOTHING_NOTED,
    )
    assert_equal(
        reports(String(USER_7) + "GET / HTTP/1.1\r\nHost: t\r\nX-Big: " + "a" * 200000 + "\r\n\r\n"),
        String(REPORT_7) + "431" + NOTHING_NOTED,
    )


def test_a_request_is_reported_with_its_own_notes() raises:
    # Two requests on a connection: the second's report has one note and
    # its own parameter, not the first's as well.
    assert_equal(
        reports(String(USER_7) + "GET /users/8 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"),
        String(REPORT_7) + "200 path=/users/8 id=8 note=True 41\n",
    )


def test_access_log() raises:
    var path = String("/tmp/mojo-http-access-test.log")
    try:
        remove(path)
    except:
        pass
    var server = HttpServer.start(AccessLog(build_app(), path), "127.0.0.1", 0, workers=1)
    _ = run_exchange(server.port(), "GET /users/7?x=1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(server.port(), "POST /count HTTP/1.0\r\nContent-Length: 3\r\n\r\nabc")
    server.shutdown(grace_ms=1000)
    _ = server.join()
    var text: String
    with open(path, "r") as f:
        text = f.read()
    var lines = text.split("\n")
    # The client first: the TCP peer's address and port.
    assert_true(String(lines[0]).startswith("127.0.0.1:"), text)
    assert_true(" GET /users/7?x=1 HTTP/1.1 200 6B " in String(lines[0]), text)
    assert_true(String(lines[0]).endswith("ms"), text)
    assert_true(" POST /count HTTP/1.0 200 " in String(lines[1]), text)


def test_access_log_forwarded() raises:
    """With the peer trusted, the client a proxy forwarded; else the peer."""
    var path = String("/tmp/mojo-http-access-forwarded.log")
    try:
        remove(path)
    except:
        pass
    var server = HttpServer.start(
        AccessLog(build_app(), path, flush_bytes=0, proxy=ProxyHeaders("127.0.0.1")), "127.0.0.1", 0, workers=1
    )
    _ = run_exchange(
        server.port(), "GET / HTTP/1.1\r\nHost: t\r\nX-Forwarded-For: 198.51.100.1, 203.0.113.7\r\nConnection: close\r\n\r\n"
    )
    _ = run_exchange(server.port(), "GET / HTTP/1.1\r\nHost: t\r\nX-Forwarded-For: junk\r\nConnection: close\r\n\r\n")
    # flush_bytes=0: each line is written once the server is done with its
    # request (which can be just after the client has the response), not
    # at the stop.
    var text = String()
    var deadline = now_ns_outside() + 3_000_000_000
    while text.count("\n") < 2 and now_ns_outside() < deadline:
        sleep(0.01)
        with open(path, "r") as f:
            text = f.read()
    server.shutdown(grace_ms=1000)
    _ = server.join()
    var lines = text.split("\n")
    assert_true(String(lines[0]).startswith("203.0.113.7 GET / HTTP/1.1 200 "), text)
    assert_true(String(lines[1]).startswith("127.0.0.1:"), text)


__async def leaver(port: Int, req: Int, n: Int) -> Int:
    """Send a request, then close the connection 100 ms later, while its
    handler still works: the client leaves."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    _ = __await c.stream.write_all(req, n)
    _ = __await sleep_ms(100)
    c.stream.close()
    return 0


def test_client_leaving_cancels_the_handler() raises:
    """A client that closes its connection while an async handler works
    (here a 30 s sleep) cancels it: the stop that follows needn't wait out
    its grace period for it."""
    var server = start_app(workers=1)
    var req = String("GET /forever HTTP/1.1\r\nHost: t\r\n\r\n")
    var rt = Runtime()
    _ = rt.block_on(leaver(server.port(), Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    sleep(0.2)
    var t0 = now_ns_outside()
    server.shutdown(grace_ms=5000)
    _ = server.join()
    var waited_ms = (now_ns_outside() - t0) // 1_000_000
    assert_true(waited_ms < 2000, String("the stop waited ", waited_ms, " ms for a handler whose client left"))


def test_peer_address() raises:
    var server = start_app()
    var got = run_exchange(server.port(), "GET /peer HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.shutdown(grace_ms=1000)
    _ = server.join()
    var body = String(got.split("\r\n\r\n")[1])
    assert_true(body.startswith("127.0.0.1 "), got)
    assert_true(Int(String(body.split(" ")[1])) > 0, got)


__async def holder(port: Int) -> Int:
    """One keep-alive request, then keeps the connection for 300 ms."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    _ = __await c.stream.write_all(Int(INDEX.ptr()), INDEX.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while not buf_contains(buf, "index"):
        var w = buf_room(buf, 1024)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            break
        buf_commit(buf, r.n)
    _ = take_buf(buf)
    _ = __await sleep_ms(300)
    c.stream.close()
    return 0


comptime INDEX_CLOSE = "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"


__async def capped_scenario(port: Int) -> String:
    var first = spawn(holder(port))
    _ = __await sleep_ms(50)  # the first holds the only connection now
    var t0 = now_ns()
    var r = __await spawn(exchange(port, Int(INDEX_CLOSE.ptr()), INDEX_CLOSE.byte_length(), 3000)).join()
    var ms = (now_ns() - t0) // 1_000_000
    _ = __await first^.join()
    return String(ms, "|", r)


def test_max_connections() raises:
    var cfg = ServerConfig.default()
    cfg.max_connections = 1
    var server = HttpServer.start(build_app(), "127.0.0.1", 0, workers=1, config=cfg)
    var rt = Runtime()
    var r = rt.block_on(capped_scenario(server.port()))
    server.stop()
    _ = server.join()
    var bar = r.find("|").or_else(-1)
    var ms = Int(String(r[byte=:bar]))
    var resp = String(r[byte = bar + 1 :])
    # The second connection waited in the backlog until the first closed.
    assert_true(resp.startswith("HTTP/1.1 200 OK") and resp.endswith("index"), resp)
    assert_true(ms >= 200, String(ms))


def _get_a(req: Request, res: Response):
    res.text("get a")


def _post_a(req: Request, res: Response):
    res.text("post a")


def _put_a(req: Request, res: Response):
    res.text("put a")


def _item(req: Request, res: Response):
    res.text(req.param("id"))


def _number(req: Request, res: Response):
    res.text(req.param_int("n") * 2)


def _pair(req: Request, res: Response):
    res.text(String(req.param("a"), "+", req.param("b")))


def _triple(req: Request, res: Response):
    res.text(String(req.param("a"), "+", req.param("b"), "+", req.param("c")))


def _rest(req: Request, res: Response):
    res.text(String("[", req.param("rest"), "]"))


def _where(req: Request, res: Response):
    res.text(String(req.path(), "|", req.query(), "|", req.query(), "|", req.query_param("a"), "|", req.path()))


def _answers(resp: String) raises -> List[String]:
    """The bodies of pipelined responses (each has a Content-Length)."""
    var out = List[String]()
    var at = 0
    while True:
        var h = resp.find("Content-Length: ", at).or_else(-1)
        if h < 0:
            return out^
        var e = resp.find("\r\n", h).or_else(-1)
        var n = Int(String(resp[byte = h + 16 : e]))
        var b = resp.find("\r\n\r\n", e).or_else(-1) + 4
        out.append(String(resp[byte = b : b + n]))
        at = b + n


def test_router_preserves_registration_order() raises:
    # The literal and wildcard chains interleave. The fallback, a
    # parameter and a rest can all have the same first segment.
    var r = Router()
    r.get("/fixed", _get_a)
    r.get("/a/*rest", _rest)
    r.get("/:id", _item)
    r.get("/other", _put_a)
    r.get("/:a/p/:b", _pair)
    r.get("/other/p/y", _put_a)
    r.get("/other/*rest", _rest)
    r.get("/*rest", _post_a)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var req = String()
    for path in ["/fixed", "/other", "/a", "/a/b", "/other/p/y", "/other/z", "/", "/else/y"]:
        req += String("GET ", path, " HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "GET /fixed HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    var got = _answers(resp)
    var want: List[String] = ["get a", "other", "[]", "[b]", "other+y", "[z]", "post a", "post a", "get a"]
    assert_equal(got, want)


def test_router_failed_capture_is_local_to_the_candidate() raises:
    var r = Router()
    r.get("/api/:a/:b/last", _pair)
    r.post("/api/:a/:b/show", _pair)
    r.get("/api/:b/:a/show", _pair)
    r.get("/api/:b/*rest", _pair)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var req = String()
    for path in ["/api/one/two/show", "/api/one/two/last", "/api/one/two", "/api/one//show"]:
        req += String("GET ", path, " HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "POST /api/red/blue/show HTTP/1.1\r\nHost: t\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    var want: List[String] = ["two+one", "one+two", "+one", "+one", "red+blue"]
    assert_equal(_answers(resp), want)


def test_router_literal_runs() raises:
    var r = Router()
    r.get("/a/b/:a/x/y/:b", _pair)
    r.get("/a/b/:id/x/y/", _item)
    r.get("/a/b//:a/c//d/:b", _pair)
    r.get("/foo/bar/:id/x/y/*rest", _rest)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var req = String("GET /a/b/left/x/y/right HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "GET /a/b/12/x/y/ HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /a/b//p/c//d/q HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /foo/bar/z/x/y/u/v HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /a/b/l/x/y/r HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    var want: List[String] = ["left+right", "12", "p+q", "[u/v]", "l+r"]
    assert_equal(_answers(resp), want)


def test_router_repeated_paths_and_parameters() raises:
    var r = Router()
    r.get("/a", _get_a)
    r.post("/a", _post_a)
    r.put("/a", _put_a)
    r.get("/items/:id", _item)
    r.get("/twice/:n", _number)
    r.get("/where", _where)
    r.get("/u/:a/p/:b", _pair)
    r.get("/t/:a/:b/:c", _triple)
    r.get("/f/*rest", _rest)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var req = String()
    var want = List[String]()
    for _ in range(2):
        for i in range(6):
            req += "GET /a HTTP/1.1\r\nHost: t\r\n\r\n"
            want.append("get a")
            req += "POST /a HTTP/1.1\r\nHost: t\r\nContent-Length: 0\r\n\r\n"
            want.append("post a")
            req += "PUT /a HTTP/1.1\r\nHost: t\r\nContent-Length: 0\r\n\r\n"
            want.append("put a")
            req += String("GET /items/", i, " HTTP/1.1\r\nHost: t\r\n\r\n")
            want.append(String(i))
            # Parameters of different lengths, including a rest segment.
            req += String("GET /u/x", i, "/p/y", i * 7, " HTTP/1.1\r\nHost: t\r\n\r\n")
            want.append(String("x", i, "+y", i * 7))
            req += String("GET /t/", i, "/bb/c", i, " HTTP/1.1\r\nHost: t\r\n\r\n")
            want.append(String(i, "+bb+c", i))
            req += String("GET /f/d", i, "/e HTTP/1.1\r\nHost: t\r\n\r\n")
            want.append(String("[d", i, "/e]"))
        # Repeated route with a different parameter each time.
        for i in range(40):
            req += String("GET /twice/", i, " HTTP/1.1\r\nHost: t\r\n\r\n")
            want.append(String(i * 2))
    req += "GET /where?a=1&b=2&a=3 HTTP/1.1\r\nHost: t\r\n\r\n"
    want.append("/where|a=1&b=2&a=3|a=1&b=2&a=3|3|/where")
    req += "GET http://t/where?a=4 HTTP/1.1\r\nHost: t\r\n\r\n"
    want.append("/where|a=4|a=4|4|/where")
    req += "GET /where HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    want.append("/where||||/where")
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    var got = _answers(resp)
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_max_connections_shared_exactly() raises:
    for pair in [(1, 1), (2, 2), (5, 2), (100, 32), (32, 32), (33, 32), (1000, 7)]:
        var cap = pair[0]
        var workers = pair[1]
        var total = 0
        for w in range(workers):
            var share = connection_share(cap, workers, w)
            assert_true(share == cap // workers or share == cap // workers + 1)
            assert_true(share >= 1)
            total += share
        assert_equal(total, cap)


def test_max_connections_fewer_than_workers_refused() raises:
    var cfg = ServerConfig.default()
    cfg.max_connections = 1
    var refused = False
    try:
        var server = HttpServer.start(build_app(), "127.0.0.1", 0, workers=2, config=cfg)
        server.stop()
        _ = server.join()
    except e:
        refused = "max_connections" in String(e)
    assert_true(refused)


def body_capacity(req: Request, res: Response):
    var c = _conn(req._c())
    res.text(String(_buf(c[].body_buf)[].cap if c[].body_buf != 0 else -1))


__async def large_post_then_ask(port: Int, post: String) -> String:
    """A large body read by an async handler, the answer read in full, a pause in which the
    connection is idle, then a small request on the same connection."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(Int(post.unsafe_ptr()), post.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while not buf_contains(buf, "the end"):
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            break
        buf_commit(buf, r.n)
    _ = take_buf(buf)
    _ = __await sleep_ms(50)
    var ask = String("GET /capacity HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = __await c.stream.write_all(Int(ask.unsafe_ptr()), ask.byte_length())
    var got = alloc_buf()
    while True:
        var w = buf_room(got, 4096)
        var r = __await c.stream.read_until(w, buf_writable(got), deadline)
        if not r.ok() or r.n == 0:
            break
        buf_commit(got, r.n)
    c.stream.close()
    _ = ask^
    _ = post
    return take_buf(got)


def test_a_large_body_read_doesnt_stay_with_an_idle_connection() raises:
    var r = Router()
    r.post[echo_all]("/echo")
    r.get("/capacity", body_capacity)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var body = String("x") * 300_000 + "the end"
    var post = String("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: ", body.byte_length(), "\r\n\r\n", body)
    var rt = Runtime()
    var resp = rt.block_on(large_post_then_ask(server.port(), post))
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 200 OK"), resp)
    assert_true(resp.endswith("\r\n\r\n0"), resp)


def test_declared_content_length() raises:
    var server = start_app()
    var p = server.port()
    var exact = run_exchange(p, "GET /declared?exact HTTP/1.1\r\nHost: t\r\n\r\n" + INDEX_CLOSE)
    var long = run_exchange(p, "GET /declared?long HTTP/1.1\r\nHost: t\r\n\r\n" + INDEX_CLOSE)
    var short = run_exchange(p, "GET /declared?short HTTP/1.1\r\nHost: t\r\n\r\n" + INDEX_CLOSE)
    server.stop()
    _ = server.join()
    # Content-Length framing (no chunks), and keep-alive goes on.
    assert_true("Content-Length: 10\r\n" in exact and "Transfer-Encoding" not in exact, exact)
    assert_true("\r\n\r\n0123456789HTTP/1.1 200 OK" in exact and exact.endswith("index"), exact)
    assert_true("\r\n\r\n0123456789HTTP/1.1 200 OK" in long and long.endswith("index"), long)
    # Short: the 5 bytes, then the connection closes (no second response).
    assert_true(short.endswith("\r\n\r\n01234"), short)


def test_declared_length_edges() raises:
    var server = start_app()
    var p = server.port()
    var overflow = run_exchange(p, "GET /declared-edges?overflow HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var zero = run_exchange(p, "GET /declared-edges?zero HTTP/1.1\r\nHost: t\r\n\r\n" + INDEX_CLOSE)
    var late = run_exchange(p, "GET /declared-edges?late HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var mismatch = run_exchange(p, "GET /declared-edges?mismatch HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var head = run_exchange(p, "HEAD /declared?exact HTTP/1.1\r\nHost: t\r\n\r\n" + INDEX_CLOSE)
    server.stop()
    _ = server.join()
    # The refused first send committed nothing: the handler's later
    # fields and body went out, framed by what it declared.
    assert_true(String("X-Send: ", ERR_TOO_LARGE, "\r\n") in overflow, overflow)
    assert_true("Content-Length: 1\r\n" in overflow and body_of(overflow) == "a", overflow)
    assert_true("Content-Length: 0\r\n\r\nHTTP/1.1 200 OK" in zero and zero.endswith("index"), zero)
    assert_true("Content-Length: 10\r\n" in late and body_of(late) == "0123456789", late)
    assert_true(mismatch.startswith("HTTP/1.1 500 "), mismatch)
    assert_true("Content-Length: 10\r\n\r\nHTTP/1.1 200 OK" in head and head.endswith("index"), head)


comptime PARTIAL_HEAD = "GET /x HTTP/1.1\r\nHost"
comptime STALLED_BODY = "POST /count HTTP/1.1\r\nHost: t\r\nContent-Length: 10\r\n\r\nabcde"


__async def disconnecting_reader(port: Int, req: Int, n: Int) -> Int:
    """Sends a request, reads a little of the response, then leaves."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    _ = __await c.stream.write_all(req, n)
    var buf = alloc_buf()
    var w = buf_room(buf, 4096)
    _ = __await c.stream.read_until(w, buf_writable(buf), now_ns() + 2_000_000_000)
    _ = take_buf(buf)
    c.stream.close()
    return 0


__async def hook_paths(server: Int, port: Int, flood_req: Int, flood_n: Int) -> Int:
    _ = __await spawn(exchange(port, Int(PARTIAL_HEAD.ptr()), PARTIAL_HEAD.byte_length(), 3000)).join()
    _ = __await spawn(exchange(port, Int(STALLED_BODY.ptr()), STALLED_BODY.byte_length(), 3000)).join()
    _ = __await spawn(disconnecting_reader(port, flood_req, flood_n)).join()
    _ = __await sleep_ms(200)  # the flood handler notices
    var slow = spawn(exchange(port, Int(FOREVER.ptr()), FOREVER.byte_length(), 5000))
    _ = __await sleep_ms(50)
    shutdown_server(server, 200)
    _ = __await slow^.join()
    return 0


def test_response_hook_paths() raises:
    # Timeout, stalled body, disconnect and cancellation each reach the
    # hook exactly once, with the status and completion they ended in.
    var mem = alloc(Layout[List[String]].single())
    mem.unsafe_ptr().unsafe_write(List[String]())
    var sink = mem^.unsafe_leak()
    var cmem = alloc(Layout[Int](length=1))
    cmem.unsafe_ptr()[unsafe_offset=0] = 0
    var cell = cmem^.unsafe_leak()
    var cfg = ServerConfig.default()
    cfg.request_timeout_ms = 300
    cfg.body_idle_timeout_ms = 300
    var server = HttpServer.start(Recording(Int(sink)), "127.0.0.1", 0, workers=1, config=cfg)
    var flood = String("GET /flood?cell=", Int(cell), " HTTP/1.1\r\nHost: t\r\n\r\n")
    var rt = Runtime()
    _ = rt.block_on(hook_paths(Int(Pointer(to=server)), server.port(), Int(flood.unsafe_ptr()), flood.byte_length()))
    _ = flood
    _ = server.join()
    var lines = sink[].copy()
    sink.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=sink).unsafe_with_layout(Layout[List[String]].single()))
    dealloc(ThinAllocation(unsafe_owned_ptr=cell).unsafe_with_layout(Layout[Int](length=1)))
    var all = String()
    for k in range(len(lines)):
        all += lines[k] + "\n"
    assert_equal(len(lines), 4, all)
    assert_true("  408 " in all and "  408 0 False" not in all, all)  # the server's own 408: complete
    assert_true(String("POST /count 200 ") in all and " -3 True" not in all, all)
    var flood_line = String()
    var forever_line = String()
    for k in range(len(lines)):
        if lines[k].startswith("GET /flood "):
            flood_line = lines[k]
        if lines[k].startswith("GET /forever "):
            forever_line = lines[k]
    assert_true(flood_line.startswith("GET /flood 200 ") and flood_line.endswith(" False"), all)
    assert_equal(forever_line, "GET /forever 0 0 False")  # cancelled before any head


struct HookContract(App):
    """Records what `on_response` sees (one worker), and what a handle kept
    from the previous request's hook still sees."""

    var router: Router
    var sink: Int
    """A List[String] on the heap."""
    var kept: List[Request]

    def __init__(out self, sink: Int):
        self.router = build_app()
        self.sink = sink
        self.kept = List[Request]()

    def endpoint(mut self, req: Request) -> Endpoint:
        if len(self.kept) > 0:
            Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=self.sink)[].append(
                String("kept method=", self.kept[0].method().byte_length())
            )
        return self.router.endpoint(req)

    def on_response(mut self, req: Request, info: ResponseInfo):
        var line = String(req.method(), " ", req.path(), " ", info.status, " ", info.body_bytes, " ", info.complete)
        if info.status == 408:
            line += String(" from-first-byte=", info.duration_ns >= 250_000_000)
        Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=self.sink)[].append(line)
        self.kept.clear()
        self.kept.append(req)


def test_response_hook_contract() raises:
    # Section 5a's other claims: the core's own 413 has the accepted head's
    # views; HEAD, 204 and 304 bodies aren't counted; a handle kept from the
    # hook sees nothing once it has returned, the next request on the same
    # connection included; a rejected head's time runs from its first byte.
    var mem = alloc(Layout[List[String]].single())
    mem.unsafe_ptr().unsafe_write(List[String]())
    var sink = mem^.unsafe_leak()
    var cfg = ServerConfig.default()
    cfg.max_body = 1024
    cfg.request_timeout_ms = 300
    var server = HttpServer.start(HookContract(Int(sink)), "127.0.0.1", 0, workers=1, config=cfg)
    var p = server.port()
    _ = run_exchange(p, "POST /bytes HTTP/1.1\r\nHost: t\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "HEAD / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "GET /no-body HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "GET /no-body?304 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    _ = run_exchange(p, "GET / HTTP/1.1\r\nHost: t\r\n\r\nGET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var timed_out = run_exchange(p, "GET / HT")  # and nothing more: a 408 after 300 ms
    sleep(0.1)
    server.stop()
    _ = server.join()
    var lines = sink[].copy()
    sink.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=sink).unsafe_with_layout(Layout[List[String]].single()))
    var all = String()
    for k in range(len(lines)):
        all += lines[k] + "\n"
    assert_true(timed_out.startswith("HTTP/1.1 408 "), timed_out)
    # (The 413 lingers to drain the unread upload: the hook ran first, before
    # that reused the buffer its views are in.)
    assert_true(all.startswith("POST /bytes 413 22 True\nkept method=0\nHEAD / 200 0 True\n"), all)
    assert_true(
        all.endswith(
            "kept method=0\nGET /no-body 204 0 True\nkept method=0\nGET /no-body 304 0 True\n"
            + "kept method=0\nGET / 200 5 True\nkept method=0\nGET / 200 5 True\n  408 20 True from-first-byte=True\n"
        ),
        all,
    )


def now_ns_outside() -> Int:
    from std.time import monotonic

    return monotonic()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
