# HTTP/1.1 server behaviour over real sockets (Milestone 4).
# Clients are raw TCP so tests control exactly what goes on the wire.

from std.bit import pop_count
from std.ffi import external_call, c_int
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.sys import size_of
from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.time import sleep

from mojo_http.http import HttpServer, Request, Response, ServerConfig, Stream
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.parser import find_head_end
from mojo_http.http.server import Conn
from mojo_http.net import TcpStream, connect
from mojo_http.runtime import Channel, Runtime, now_ns, sleep_ms, spawn


# ------------------------------------------------------------ server side

__async def slow_ticker(s: Stream) -> Int:
    var i = 0
    while i < 4:
        var line = String("t", i, ";")
        if __await s.send(line) != 0:
            return 1
        _ = __await sleep_ms(50)
        i += 1
    return 0


__async def endless(s: Stream) -> Int:
    # Streams until the client disappears (or the server stops).
    while True:
        if __await s.send("data;") != 0:
            return 1
        _ = __await sleep_ms(5)


def cpus_allowed() -> Int:
    """The CPUs this thread may run on; 1 where the kernel has no such mask."""
    comptime if CompilationTarget.is_linux():
        var mask = List[UInt64](length=16, fill=0)
        if external_call["sched_getaffinity", c_int](0, 128, mask.unsafe_ptr()) != 0:
            return -1
        var n = 0
        for w in mask:
            n += Int(pop_count(w))
        _ = mask^  # alive through the call (rule 8)
        return n
    else:
        return 1


def first_cpu() -> Int:
    """The lowest-numbered CPU this thread may run on (Linux), else 0."""
    comptime if CompilationTarget.is_linux():
        var mask = List[UInt64](length=16, fill=0)
        if external_call["sched_getaffinity", c_int](0, 128, mask.unsafe_ptr()) != 0:
            return -1
        var cpu = -1
        for i in range(16):
            for bit in range(64):
                if cpu < 0 and (mask[i] >> UInt64(bit)) & 1 != 0:
                    cpu = 64 * i + bit
        _ = mask^  # alive through the call (rule 8)
        return cpu
    else:
        return 0


def handler(req: Request, res: Response):
    var path = req.path()
    if path == "/":
        res.header("Content-Type", "text/plain")
        res.text("Hello")
    elif path == "/cpus":
        res.text(String(cpus_allowed()))
    elif path == "/cpu":
        res.text(String(first_cpu()))
    elif path.startswith("/ints/"):
        req.add_param("n", path[byte=6:])
        res.text(
            String(
                req.query_int("a", 9), ",", req.query_int("b", 9), ",", req.query_int("c", 9), ",", req.query_int("d", 9), ",",
                req.param_int("n", 9), ",", req.body_int(9), ",", req.query_param("a"), ",",
            )
        )
    elif path == "/echo":
        res.write_bytes(req.body_bytes())
    elif path == "/query":
        res.text(req.query())
    elif path == "/header":
        res.text(req.header("x-test"))
    elif path == "/method":
        res.text(req.method())
    elif path == "/host":
        res.text(req.host())
    elif path == "/host-field":
        res.text(req.header("host"))
    elif path == "/big":
        var i = 0
        while i < 10_000:
            res.write("0123456789")
            i += 1
    elif path == "/large":
        var i = 0
        while i < 200_000:
            res.write("0123456789")
            i += 1
    elif path == "/vast":
        # More than a socket's buffers hold (16 MB): sending it waits for the reader.
        var i = 0
        while i < 1_600_000:
            res.write("0123456789")
            i += 1
    elif path == "/stream":
        res.text("head;")  # sent as the first piece
        res.stream[slow_ticker]()
    elif path == "/endless":
        res.stream[endless]()
    elif path == "/block":
        sleep(0.2)  # blocks the worker thread: lets input pile up meanwhile
        res.text("late")
    elif path == "/bad-header":
        res.header("X-Evil", "a\r\nInjected: yes")
        res.text("ok")
    else:
        res.status(404)
        res.text("missing")


def start_server(config: ServerConfig = ServerConfig.default()) raises -> HttpServer:
    return HttpServer.start(handler, "127.0.0.1", 0, workers=2, config=config)


# ------------------------------------------------------------ client side

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


@no_inline
def new_buf() -> Int:
    var p = Pointer[ByteBuf, MutUntrackedOrigin](unsafe_from_address=Int(alloc_buf()))
    return Int(p)


@no_inline
def alloc_buf() -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[ByteBuf](1)
    p.unsafe_write(ByteBuf(8192))
    return Int(p)


# Buffer operations are @no_inline helpers over a plain address: touching
# ByteBuf fields through a pointer on both sides of an await trips the
# pinned compiler's field-address lowering ("does not dominate").
@no_inline
def buf_room(addr: Int, n: Int) -> Int:
    """Reserve `n` bytes; return the write address."""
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
def buf_string(addr: Int) -> String:
    return BufPtr(unsafe_from_address=addr)[].to_string()


@no_inline
def buf_has_response(addr: Int, body_len: Int) -> Bool:
    var b = BufPtr(unsafe_from_address=addr)
    var end = find_head_end(b[].read_ptr(), b[].readable(), 0)
    return end > 0 and b[].readable() >= end + body_len


@no_inline
def buf_contains(addr: Int, text: StringSpan) -> Bool:
    return text in BufPtr(unsafe_from_address=addr)[].to_string()


@no_inline
def take_buf(addr: Int) -> String:
    var p = BufPtr(unsafe_from_address=addr)
    var s = p[].to_string()
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return s


__async def exchange(
    port: Int, req: String, chunk: Int, delay_ms: Int, deadline_ms: Int, half_close: Bool
) -> String:
    """Send `req` (in `chunk`-byte pieces, `delay_ms` apart), optionally
    shut down the sending side, then read until the server closes or the
    deadline passes."""
    # Take the String's address/length before the first await: reading its
    # fields after a suspension trips the pinned compiler's field-address
    # lowering. (`req` is borrowed from block_on's caller, so it stays alive.)
    var p = Int(req.unsafe_ptr())
    var n = req.byte_length()
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    var sent = 0
    while sent < n:
        var k = chunk if chunk < n - sent else n - sent
        _ = __await c.stream.write_all(p + sent, k)
        sent += k
        if delay_ms > 0:
            _ = __await sleep_ms(delay_ms)
    if half_close:
        c.stream.shutdown_write()
    var buf = alloc_buf()
    var deadline = now_ns() + deadline_ms * 1_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def run_exchange(
    port: Int,
    req: String,
    chunk: Int = 1 << 30,
    delay_ms: Int = 0,
    deadline_ms: Int = 3000,
    half_close: Bool = False,
) -> String:
    var rt = Runtime()
    return rt.block_on(exchange(port, req, chunk, delay_ms, deadline_ms, half_close))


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


# ------------------------------------------------------------------ tests

def test_get_and_close() raises:
    var server = start_server()
    var resp = run_exchange(server.port(), "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 200 OK\r\n"), resp)
    assert_true("Content-Length: 5\r\n" in resp, resp)
    assert_true("Connection: close\r\n" in resp, resp)
    assert_true("\r\nDate: " in resp, resp)
    assert_equal(body_of(resp), "Hello")


def test_a_worker_for_each_cpu_keeps_to_one() raises:
    var cpus = cpus_allowed()
    var server = HttpServer.start(handler, "127.0.0.1", 0, workers=cpus)
    var resp = run_exchange(server.port(), "GET /cpus HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_equal(body_of(resp), "1")


def cpus_answering(port: Int, asks: Int) raises -> Int:
    """How many different CPUs the workers that answer `asks` connections, one
    after another and a little apart, are kept on."""
    var seen = List[Int]()
    for _ in range(asks):
        var cpu = atol(body_of(run_exchange(port, "GET /cpu HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")))
        if cpu not in seen:
            seen.append(cpu)
        sleep(0.003)
    return len(seen)


def test_pinned_workers_share_a_core_while_idle_and_spread_when_busy() raises:
    # runtime/share.mojo. `core_sharing` is 1 while they share, plus twice the
    # times they have changed over.
    var cpus = cpus_allowed()
    var server = HttpServer.start(handler, "127.0.0.1", 0, workers=cpus)
    var p = server.port()
    comptime if not CompilationTarget.is_linux():
        assert_equal(server.core_sharing(), -1)
        server.stop()
        _ = server.join()
        return
    if cpus < 2:
        server.stop()
        _ = server.join()
        return
    assert_equal(server.core_sharing(), 0)
    assert_true(cpus_answering(p, 60) > 1)
    # A trickle of requests: after half a second of it they share the first CPUs.
    var tries = 0
    while server.core_sharing() != 3 and tries < 100:
        _ = cpus_answering(p, 10)
        tries += 1
    assert_equal(server.core_sharing(), 3)
    assert_equal(cpus_answering(p, 60), 1)
    # A hundred clients at once: each worker gets its own back.
    var rt = Runtime()
    var served = rt.block_on(many_keepalive(p, 100, 60))
    var state = server.core_sharing()
    var spread_on = cpus_answering(p, 60)
    server.stop()
    _ = server.join()
    assert_equal(served, 100 * 60)
    assert_equal(state, 4)
    assert_true(spread_on > 1)
    # Told not to, they keep their own CPUs through the same trickle.
    var config = ServerConfig.default()
    config.share_idle_core = False
    server = HttpServer.start(handler, "127.0.0.1", 0, workers=cpus, config=config)
    var on = 0
    for _ in range(25):
        on = max(on, cpus_answering(server.port(), 10))
    state = server.core_sharing()
    server.stop()
    _ = server.join()
    assert_equal(state, 0)
    assert_true(on > 1)


def test_workers_move_freely_when_asked_or_not_one_per_cpu() raises:
    var cpus = cpus_allowed()
    var config = ServerConfig.default()
    config.pin_workers = False
    var server = HttpServer.start(handler, "127.0.0.1", 0, workers=cpus, config=config)
    var resp = run_exchange(server.port(), "GET /cpus HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_equal(body_of(resp), String(cpus))
    server = HttpServer.start(handler, "127.0.0.1", 0, workers=cpus + 1)
    resp = run_exchange(server.port(), "GET /cpus HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_equal(body_of(resp), String(cpus))


def test_the_date_header_can_be_turned_off() raises:
    var config = ServerConfig.default()
    var on = start_server(config)
    var with_date = run_exchange(on.port(), "GET /query?x HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    on.stop()
    _ = on.join()
    assert_true("\r\nDate: " in with_date, with_date)
    config.date_header = False
    var off = start_server(config)
    var ok = run_exchange(off.port(), "GET /query?x HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var missing = run_exchange(off.port(), "GET /no-such-path HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    off.stop()
    _ = off.join()
    assert_true(ok.startswith("HTTP/1.1 200 OK\r\n"), ok)
    assert_true("Date: " not in ok, ok)
    assert_true(missing.startswith("HTTP/1.1 404 "), missing)
    assert_true("Date: " not in missing, missing)


def test_query_path_and_body_integers() raises:
    var server = start_server()
    assert_equal(body_of(run_exchange(server.port(), "GET /ints/7?a=13&b=-42&c=x&a=20&d HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")), "20,-42,9,9,7,9,20,")
    assert_equal(body_of(run_exchange(server.port(), "GET /ints/z?ab=1&b=2 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")), "9,2,9,9,9,9,,")
    assert_equal(
        body_of(run_exchange(server.port(), "POST /ints/1?a=1234567890123456789 HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\nConnection: close\r\n\r\n 37\r\n")),
        "9,9,9,9,1,37,1234567890123456789,",
    )
    server.stop()
    _ = server.join()


def test_pipelined_requests_in_order() raises:
    var server = start_server()
    var req = String()
    req += "GET /query?one HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /query?two HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /query?three HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 3)
    var a = resp.find("one").or_else(-1)
    var b = resp.find("two").or_else(-1)
    var c = resp.find("three").or_else(-1)
    assert_true(a != -1 and a < b and b < c, resp)


def in_order(resp: String, markers: List[String]) -> Bool:
    var at = 0
    for m in markers:
        var i = resp.find(m, at).or_else(-1)
        if i == -1:
            return False
        at = i + m.byte_length()
    return True


def test_many_pipelined_requests_in_order() raises:
    # Enough responses to pass the coalescing limit and the per-task budget
    # while responses are pending.
    var server = start_server()
    var req = String()
    var markers = List[String]()
    for i in range(1000):
        var m = String("q", i, "z")
        req += String("GET /query?", m, " HTTP/1.1\r\nHost: t\r\n")
        if i == 999:
            req += "Connection: close\r\n"
        req += "\r\n"
        markers.append(m^)
    var resp = run_exchange(server.port(), req, deadline_ms=10_000)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 1000)
    assert_true(in_order(resp, markers), "responses out of order")


comptime HALF_CLOSE_REQS = "GET /query?one HTTP/1.1\r\nHost: t\r\n\r\nGET /query?two HTTP/1.1\r\nHost: t\r\n\r\nGET /query?three HTTP/1.1\r\nHost: t\r\n\r\nGET /query?four HTTP/1.1\r\nHo"
comptime BLOCK_REQ = "GET /block HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"


__async def half_close_client(port: Int) -> String:
    """Three keep-alive requests, a truncated fourth and a FIN, sent while
    the only worker is busy, so the server reads them and the EOF together."""
    var b = __await connect("127.0.0.1", port, attempts=5)
    _ = __await sleep_ms(20)  # accepted
    var a = __await connect("127.0.0.1", port, attempts=5)
    _ = __await sleep_ms(20)
    _ = __await a.stream.write_all(Int(BLOCK_REQ.ptr()), BLOCK_REQ.byte_length())
    _ = __await sleep_ms(50)  # the worker is now inside the 200 ms handler
    _ = __await b.stream.write_all(Int(HALF_CLOSE_REQS.ptr()), HALF_CLOSE_REQS.byte_length())
    b.stream.shutdown_write()
    a.stream.close()  # its response doesn't matter
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await b.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            b.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def test_pipelined_then_half_close_answers_everything() raises:
    # The client gives up halfway through a fourth request: the three
    # complete ones read with it are still answered before the server closes.
    var server = HttpServer.start(handler, "127.0.0.1", 0, workers=1)
    var rt = Runtime()
    var resp = rt.block_on(half_close_client(server.port()))
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 3)
    var markers = List[String]()
    markers.append("one")
    markers.append("two")
    markers.append("three")
    assert_true(in_order(resp, markers), resp)


comptime SPLIT_PART1 = "GET /query?first HTTP/1.1\r\nHost: t\r\n\r\nGET /query?sec"
comptime SPLIT_PART2 = "ond HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"


__async def split_pipeline_client(port: Int) -> String:
    """Request 1 plus half of request 2; the rest only after response 1."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(Int(SPLIT_PART1.ptr()), SPLIT_PART1.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 1_000_000_000
    while not buf_has_response(buf, 5):
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return "NO-FIRST-RESPONSE: " + take_buf(buf)
        buf_commit(buf, r.n)
    _ = __await c.stream.write_all(Int(SPLIT_PART2.ptr()), SPLIT_PART2.byte_length())
    var deadline2 = now_ns() + 2_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline2)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def test_pending_response_sent_before_waiting_for_input() raises:
    # A response held back for coalescing must not wait for the next
    # request's missing bytes: the client sends those only after reading it.
    var server = start_server()
    var rt = Runtime()
    var resp = rt.block_on(split_pipeline_client(server.port()))
    server.stop()
    _ = server.join()
    assert_false(resp.startswith("NO-FIRST-RESPONSE"), resp)
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 2)
    assert_true(resp.find("first").or_else(-1) < resp.find("second").or_else(-1), resp)


comptime PIPE_EXPECT = "GET /query?one HTTP/1.1\r\nHost: t\r\n\r\nPOST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n"


__async def pipelined_expect_client(port: Int) -> String:
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(Int(PIPE_EXPECT.ptr()), PIPE_EXPECT.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 2_000_000_000
    while not buf_contains(buf, "100 Continue\r\n\r\n"):
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return "NO-100: " + take_buf(buf)
        buf_commit(buf, r.n)
    _ = __await c.stream.write_all(Int(EXPECT_BODY.ptr()), 5)
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def test_pipelined_expect_100_continue_after_pending_response() raises:
    var server = start_server()
    var rt = Runtime()
    var resp = rt.block_on(pipelined_expect_client(server.port()))
    server.stop()
    _ = server.join()
    assert_false(resp.startswith("NO-100"), resp)
    var markers = List[String]()
    markers.append("\r\n\r\none")
    markers.append("HTTP/1.1 100 Continue\r\n\r\n")
    markers.append("\r\n\r\nhello")
    assert_true(in_order(resp, markers), resp)


def test_pipelined_around_streams() raises:
    var server = start_server()
    var req = String()
    req += "GET / HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /stream HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "HEAD /stream HTTP/1.1\r\nHost: t\r\n\r\n"
    req += "GET /query?after HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 4)
    var markers = List[String]()
    markers.append("Hello")
    markers.append("head;")
    markers.append("t3;")
    markers.append("0\r\n\r\n")
    markers.append("HTTP/1.1 200 OK")  # the HEAD response: headers only
    markers.append("Transfer-Encoding: chunked\r\n")
    markers.append("after")
    assert_true(in_order(resp, markers), resp)
    assert_equal(count(resp, "head;"), 1)  # no body for HEAD
    assert_true(resp.endswith("after"), resp)


def test_request_delivered_byte_by_byte() raises:
    var server = start_server()
    var resp = run_exchange(
        server.port(),
        "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world",
        chunk=1,
        delay_ms=1,
    )
    server.stop()
    _ = server.join()
    assert_equal(body_of(resp), "hello world")


def test_post_content_length_and_chunked() raises:
    var server = start_server()
    var r1 = run_exchange(server.port(), "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbody")
    var r2 = run_exchange(
        server.port(),
        "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\nabc\r\n4;ext=1\r\ndefg\r\n0\r\nX-Checksum: x\r\n\r\n",
        chunk=5,
    )
    # A framing field as a trailer is refused (RFC 9110 6.5.1).
    var r3 = run_exchange(
        server.port(),
        "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\nabc\r\n0\r\nContent-Length: 3\r\n\r\n",
    )
    # So is a folded trailer line: a server refuses folds (RFC 9112 5.2).
    var r4 = run_exchange(
        server.port(),
        "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\nabc\r\n0\r\nX-A: 1\r\n folded\r\n\r\n",
    )
    server.stop()
    _ = server.join()
    assert_equal(body_of(r1), "body")
    assert_equal(body_of(r2), "abcdefg")
    assert_true(r3.startswith("HTTP/1.1 400 "), r3)
    assert_true(r4.startswith("HTTP/1.1 400 "), r4)
    assert_true("Content-Length: 7\r\n" in r2, r2)


def test_chunked_then_pipelined_request() raises:
    var server = start_server()
    var req = String("POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n")
    req += "GET /method HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 2)
    assert_true("\r\n\r\nhi" in resp, resp)
    assert_true(resp.endswith("GET"), resp)


comptime EXPECT_HEAD = "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n"
comptime EXPECT_BODY = "hello"


__async def expect_continue_client(port: Int) -> String:
    var c = __await connect("127.0.0.1", port, attempts=5)
    _ = __await c.stream.write_all(Int(EXPECT_HEAD.ptr()), EXPECT_HEAD.byte_length())
    var buf = alloc_buf()
    var w0 = buf_room(buf, 1024)
    var r = __await c.stream.read_until(w0, 1024, now_ns() + 2_000_000_000)
    buf_commit(buf, r.n)
    var interim = buf_string(buf)
    if not interim.startswith("HTTP/1.1 100 Continue\r\n\r\n"):
        c.stream.close()
        return "NO-100: " + interim
    _ = __await c.stream.write_all(Int(EXPECT_BODY.ptr()), 5)
    buf_clear(buf)
    while True:
        var w = buf_room(buf, 4096)
        var rr = __await c.stream.read_until(w, buf_writable(buf), now_ns() + 2_000_000_000)
        if not rr.ok() or rr.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, rr.n)


def test_expect_100_continue() raises:
    var server = start_server()
    var rt = Runtime()
    var resp = rt.block_on(expect_continue_client(server.port()))
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 200 OK"), resp)
    assert_equal(body_of(resp), "hello")


def test_malformed_and_smuggling_rejected() raises:
    var server = start_server()
    var p = server.port()
    var bad_colon = run_exchange(p, "GET / HTTP/1.1\r\nHost : t\r\n\r\n")
    var cl_te = run_exchange(p, "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
    var no_host = run_exchange(p, "GET / HTTP/1.1\r\n\r\n")
    var v2 = run_exchange(p, "GET / HTTP/2.0\r\nHost: t\r\n\r\n")
    var gzip_te = run_exchange(p, "POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: gzip, chunked\r\n\r\n")
    var comma_te = run_exchange(
        p, "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: , chunked\r\nContent-Length: 23\r\n\r\nD\r\nhello-bananas\r\n0\r\n\r\n"
    )
    var bare_ext = run_exchange(p, "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n5;\r\nhello\r\n0\r\n\r\n")
    var ws_size = run_exchange(p, "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n5 \r\nhello\r\n0\r\n\r\n")
    var good_ext = run_exchange(
        p, "POST /echo HTTP/1.1\r\nHost: t\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n5 ; a=\"b c\"\r\nhello\r\n0\r\n\r\n"
    )
    server.stop()
    _ = server.join()
    assert_true(bad_colon.startswith("HTTP/1.1 400 "), bad_colon)
    assert_true("Connection: close" in bad_colon, bad_colon)
    assert_true(cl_te.startswith("HTTP/1.1 400 "), cl_te)
    assert_true(no_host.startswith("HTTP/1.1 400 "), no_host)
    assert_true(v2.startswith("HTTP/1.1 505 "), v2)
    assert_true(gzip_te.startswith("HTTP/1.1 501 "), gzip_te)
    # What two parsers could frame differently is refused, not guessed at.
    assert_true(comma_te.startswith("HTTP/1.1 400 "), comma_te)
    assert_true(bare_ext.startswith("HTTP/1.1 400 "), bare_ext)
    assert_true(ws_size.startswith("HTTP/1.1 400 "), ws_size)
    assert_equal(body_of(good_ext), "hello")


def test_empty_lines_before_a_request_line_are_skipped() raises:
    var server = start_server()
    var p = server.port()
    var one = run_exchange(p, "\r\nGET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    # One line, not a run of them: a second is no request, as it never was.
    var two = run_exchange(p, "\r\n\r\nGET /method HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    # After a body, between two requests of one connection, in one write.
    var between = run_exchange(
        p,
        "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 2\r\n\r\nhi\r\nGET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n",
    )
    var bare_lf = run_exchange(p, "\nGET / HTTP/1.1\r\nHost: t\r\n\r\n")
    var bare_cr = run_exchange(p, "\r\rGET / HTTP/1.1\r\nHost: t\r\n\r\n")
    var then_lf = run_exchange(p, "\r\n\nGET / HTTP/1.1\r\nHost: t\r\n\r\n")
    # The cleartext HTTP/2 preface is the connection's first bytes or it is not one.
    var preface = run_exchange(p, "\r\nPRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_equal(body_of(one), "Hello")
    assert_true(two.startswith("HTTP/1.1 400 "), two)
    assert_true("\r\n\r\nhiHTTP/1.1 200 OK" in between, between)
    assert_true(between.endswith("Hello"), between)
    assert_true(bare_lf.startswith("HTTP/1.1 400 "), bare_lf)
    assert_true(bare_cr.startswith("HTTP/1.1 400 "), bare_cr)
    assert_true(then_lf.startswith("HTTP/1.1 400 "), then_lf)
    assert_true(preface.startswith("HTTP/1.1 "), preface)  # an HTTP/1.1 refusal, not HTTP/2 frames


def test_the_host_of_a_request() raises:
    var server = start_server()
    var p = server.port()
    var plain = run_exchange(p, "GET /host HTTP/1.1\r\nHost: c.example:81\r\nConnection: close\r\n\r\n")
    # An absolute-form target carries the host, and the Host field gives way to it.
    var absolute = run_exchange(p, "GET http://a.example:8080/host HTTP/1.1\r\nHost: b.example\r\nConnection: close\r\n\r\n")
    # The Host field beside such a target is ignored for it, whatever it holds: the field
    # itself reads as the target's authority, so nothing is told a host that went unjudged.
    var field = run_exchange(p, "GET http://a.example:8080/host-field HTTP/1.1\r\nHost: b.example\r\nConnection: close\r\n\r\n")
    var field_empty = run_exchange(p, "GET http://a.example/host-field HTTP/1.1\r\nHost: \r\nConnection: close\r\n\r\n")
    var field_plain = run_exchange(p, "GET /host-field HTTP/1.1\r\nHost: c.example\r\nConnection: close\r\n\r\n")
    # The target's authority is a host and a port, as a Host field is.
    var two_ports = run_exchange(p, "GET http://a.example:80:b.example/host HTTP/1.1\r\nHost: \r\n\r\n")
    var no_name = run_exchange(p, "GET http://:80/host HTTP/1.1\r\nHost: \r\n\r\n")
    var bad_literal = run_exchange(p, "GET http://[zz]/host HTTP/1.1\r\nHost: \r\n\r\n")
    var literal = run_exchange(p, "GET http://[::1]:8080/host HTTP/1.1\r\nHost: \r\nConnection: close\r\n\r\n")
    var empty_beside = run_exchange(p, "GET https://a.example/host?x=1 HTTP/1.1\r\nHost: \r\nConnection: close\r\n\r\n")
    var no_path = run_exchange(p, "GET http://a.example HTTP/1.1\r\nHost:\r\nConnection: close\r\n\r\n")
    # Elsewhere an empty Host names nothing, and one that isn't a host is refused wherever it is.
    var empty_alone = run_exchange(p, "GET /host HTTP/1.1\r\nHost: \r\n\r\n")
    var bad_beside = run_exchange(p, "GET http://a.example/host HTTP/1.1\r\nHost: a b\r\n\r\n")
    var missing_beside = run_exchange(p, "GET http://a.example/host HTTP/1.1\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_equal(body_of(plain), "c.example:81")
    assert_equal(body_of(absolute), "a.example:8080")
    assert_equal(body_of(field), "a.example:8080")
    assert_equal(body_of(field_empty), "a.example")
    assert_equal(body_of(field_plain), "c.example")
    assert_true(two_ports.startswith("HTTP/1.1 400 "), two_ports)
    assert_true(no_name.startswith("HTTP/1.1 400 "), no_name)
    assert_true(bad_literal.startswith("HTTP/1.1 400 "), bad_literal)
    assert_equal(body_of(literal), "[::1]:8080")
    assert_equal(body_of(empty_beside), "a.example")
    assert_equal(body_of(no_path), "Hello")
    assert_true(empty_alone.startswith("HTTP/1.1 400 "), empty_alone)
    assert_true(bad_beside.startswith("HTTP/1.1 400 "), bad_beside)
    assert_true(missing_beside.startswith("HTTP/1.1 400 "), missing_beside)


def test_limits() raises:
    var cfg = ServerConfig.default()
    cfg.max_body = 100
    cfg.max_head = 1024
    var server = start_server(cfg)
    var p = server.port()
    var too_big = run_exchange(p, "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 101\r\n\r\n")
    var huge_head = String("GET / HTTP/1.1\r\nHost: t\r\nX-Pad: ")
    var i = 0
    while i < 2000:
        huge_head += "a"
        i += 1
    huge_head += "\r\n\r\n"
    var r431 = run_exchange(p, huge_head)
    var chunk_big = run_exchange(
        p, "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n65\r\n"
    )
    server.stop()
    _ = server.join()
    assert_true(too_big.startswith("HTTP/1.1 413 "), too_big)
    assert_true(r431.startswith("HTTP/1.1 431 "), r431)
    assert_true(chunk_big.startswith("HTTP/1.1 413 "), chunk_big)


def test_close_waits_for_unread_input() raises:
    # A response that closes the connection while the client is still
    # sending: closing with that input unread makes the kernel reset the
    # connection, and the reset throws away whatever of the response is
    # still in our send buffer (the client wasn't reading yet). The server
    # must half-close and drain first. Here a 2 MB response with
    # Connection: close, then a 413 for a declared 600 kB body, each with
    # 64 kB more sent behind the head: more than the server's first read
    # takes, little enough that the client's write completes before it
    # reads (more would deadlock the test, both sides writing).
    var cfg = ServerConfig.default()
    cfg.max_body = 100
    var server = start_server(cfg)
    var p = server.port()
    var junk = String()
    var i = 0
    while i < 6_400:
        junk += "0123456789"
        i += 1
    var closing = String("GET /large HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n") + junk
    var upload = String("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 600000\r\n\r\n") + junk
    var results = List[String]()
    for _ in range(3):
        results.append(run_exchange(p, closing))
        results.append(run_exchange(p, upload))
    server.stop()
    _ = server.join()
    for k in range(len(results)):
        var r = results[k]
        var head = String(r[byte = 0 : min(60, r.byte_length())])
        if k % 2 == 0:
            assert_true(r.startswith("HTTP/1.1 200 "), String(k, ": ", head))
            assert_equal(body_of(r).byte_length(), 2_000_000, String(k))
        else:
            assert_true(r.startswith("HTTP/1.1 413 "), String(k, ": ", head))


def test_http10_and_head() raises:
    var server = start_server()
    var p = server.port()
    var r10 = run_exchange(p, "GET / HTTP/1.0\r\n\r\n")
    var head = run_exchange(p, "HEAD / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(r10.startswith("HTTP/1.1 200 OK"), r10)
    assert_true("Connection: close" in r10, r10)
    assert_equal(body_of(r10), "Hello")
    assert_true("Content-Length: 5\r\n" in head, head)
    assert_equal(body_of(head), "")


def test_response_splitting_blocked_and_404() raises:
    var server = start_server()
    var p = server.port()
    var evil = run_exchange(p, "GET /bad-header HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var missing = run_exchange(p, "GET /nope HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true("Injected" not in evil, evil)
    assert_equal(body_of(evil), "ok")
    assert_true(missing.startswith("HTTP/1.1 404 Not Found"), missing)


def test_pipelined_mix_of_requests_in_any_pieces() raises:
    """Requests behind one another stay where they arrived (the read cursor moves,
    the bytes don't) until one needs more of the buffer. Each must still see its
    own head and body, however the batch arrives."""
    var batch = String(
        "GET /query?a=1 HTTP/1.1\r\nHost: t\r\n\r\n"
        "GET /header HTTP/1.1\r\nHost: t\r\nX-Test: second\r\n\r\n"
        "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\n\r\nhello"
        "GET /query?b=22 HTTP/1.1\r\nHost: t\r\n\r\n"
        "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n"
        "GET /method HTTP/1.1\r\nHost: t\r\n\r\n"
        "GET /query?c=333 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    )
    var server = start_server()
    var p = server.port()
    var results = List[String]()
    for chunk in [1 << 30, 200, 61, 7, 1]:
        results.append(run_exchange(p, batch, chunk=chunk))
    server.stop()
    _ = server.join()
    for r in results:
        var at = 0
        for want in ["a=1", "second", "hello", "b=22", "abc", "GET", "c=333"]:
            var head_end = r.find("\r\n\r\n", at).or_else(-1)
            assert_true(head_end >= 0, r)
            var n_at = r.find("Content-Length: ", at).or_else(-1)
            assert_true(n_at >= 0 and n_at < head_end, r)
            var n_end = r.find("\r\n", n_at).or_else(-1)
            var n = atol(r[byte = n_at + 16 : n_end])
            assert_equal(String(r[byte = head_end + 4 : head_end + 4 + n]), want)
            at = head_end + 4 + n
        assert_equal(at, r.byte_length())


def test_large_response() raises:
    var server = start_server()
    var resp = run_exchange(server.port(), "GET /big HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true("Content-Length: 100000\r\n" in resp)
    assert_equal(body_of(resp).byte_length(), 100_000)


def test_idle_and_slow_request_timeouts() raises:
    var cfg = ServerConfig.default()
    cfg.idle_timeout_ms = 100
    cfg.request_timeout_ms = 150
    var server = start_server(cfg)
    var p = server.port()
    var t0 = now_ns_outside()
    var idle = run_exchange(p, "", deadline_ms=2000)
    var idle_ms = (now_ns_outside() - t0) // 1_000_000
    var slow = run_exchange(p, "GET / HTTP/1.1\r\nHo", deadline_ms=2000)
    server.stop()
    _ = server.join()
    # Idle: closed quietly after ~100 ms (no response bytes).
    assert_equal(idle, "")
    assert_true(idle_ms >= 90 and idle_ms < 1500, String("idle close after ", idle_ms, " ms"))
    # Partial head: 408 after the request timeout.
    assert_true(slow.startswith("HTTP/1.1 408 "), slow)


__async def unhurried(port: Int, req: String, before_ms: Int, between_ms: Int) -> Int:
    """Connect, send `req` after `before_ms`, start reading `between_ms` after
    that, and read until the server closes: the bytes of the response's body,
    or less than none if the response's head never came whole (-1) or wasn't
    a 200 (-2)."""
    var p = Int(req.unsafe_ptr())
    var n = req.byte_length()
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -3
    _ = __await sleep_ms(before_ms)
    _ = __await c.stream.write_all(p, n)
    _ = __await sleep_ms(between_ms)
    var buf = alloc_buf()
    var deadline = now_ns() + 60_000_000_000
    var head = -1
    var body = 0
    while True:
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            break
        if head >= 0:
            body += r.n  # counted, not kept
            continue
        buf_commit(buf, r.n)
        var text = buf_string(buf)
        var end = text.find("\r\n\r\n").or_else(-1)
        if end >= 0:
            head = 0 if text.startswith("HTTP/1.1 200 ") else -2
            body = text.byte_length() - end - 4
    c.stream.close()
    _ = take_buf(buf)
    return body if head == 0 else head


def _unhurried(config: ServerConfig, path: StringSpan, before_ms: Int, between_ms: Int) raises -> Int:
    var server = start_server(config)
    var rt = Runtime()
    var req = String("GET ", path, " HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var got = rt.block_on(unhurried(server.port(), req, before_ms, between_ms))
    server.stop()
    _ = server.join()
    return got


def test_a_timeout_too_long_for_the_clock_is_no_timeout() raises:
    # A timeout written very large, to mean never, is one that doesn't come.
    # (In nanoseconds each of these figures used to wrap round to nothing, or to
    # a millisecond or two less: a time already past, so the first wait that
    # had the timeout on it failed at once.) What shows it is what the client
    # is answered, not how long anything took.
    for ms in [Int.max, 1 << 58, Int.max - 1]:
        # A connection that sends nothing at first is kept, and answered when it does.
        var idle = ServerConfig.default()
        idle.idle_timeout_ms = ms
        assert_equal(_unhurried(idle, "/", 100, 0), 5, String("idle_timeout_ms ", ms))
        # A response its reader is slow to take is sent whole.
        var write = ServerConfig.default()
        write.write_timeout_ms = ms
        assert_equal(_unhurried(write, "/vast", 0, 100), 16_000_000, String("write_timeout_ms ", ms))
        # A request that comes in pieces is waited for.
        var slow = ServerConfig.default()
        slow.request_timeout_ms = ms
        var server = start_server(slow)
        var resp = run_exchange(server.port(), "GET /query?whole HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n", chunk=7, delay_ms=5)
        server.stop()
        _ = server.join()
        assert_true(resp.startswith("HTTP/1.1 200 ") and resp.endswith("whole"), String("request_timeout_ms ", ms, ": ", resp))


def now_ns_outside() -> Int:
    from std.time import monotonic

    return monotonic()


comptime KEEPALIVE_REQ = "GET / HTTP/1.1\r\nHost: t\r\n\r\n"


__async def keepalive_client(port: Int, requests: Int, results: Channel[Int]):
    var c = __await connect("127.0.0.1", port, attempts=20)
    if not c.ok():
        _ = results.try_send(-1)
        return
    var buf = alloc_buf()
    var ok = 0
    var i = 0
    while i < requests:
        _ = __await c.stream.write_all(Int(KEEPALIVE_REQ.ptr()), KEEPALIVE_REQ.byte_length())
        # Read one complete response (head + 5-byte body).
        var complete = False
        var failed = False
        while not complete and not failed:
            var w = buf_room(buf, 1024)
            var r = __await c.stream.read(w, buf_writable(buf))
            if not r.ok() or r.n == 0:
                failed = True
            else:
                buf_commit(buf, r.n)
                complete = buf_has_response(buf, 5)
        if complete:
            ok += 1
        buf_clear(buf)
        i += 1
    c.stream.close()
    _ = take_buf(buf)
    _ = results.try_send(ok)


__async def many_keepalive(port: Int, clients: Int, requests: Int) -> Int:
    var results = Channel[Int].create(clients)
    var i = 0
    while i < clients:
        spawn(keepalive_client(port, requests, results)).detach()
        i += 1
    var total = 0
    var k = 0
    while k < clients:
        _ = __await results.ready()
        total += results.pop()
        k += 1
    results.free()
    return total


def test_many_concurrent_keepalive_clients() raises:
    var server = start_server()
    var rt = Runtime()
    var served = rt.block_on(many_keepalive(server.port(), 100, 20))
    server.stop()
    _ = server.join()
    assert_equal(served, 100 * 20)


def dechunk(body: String) -> String:
    """Decode a chunked body (test helper; assumes well-formed input)."""
    var out = String()
    var i = 0
    while True:
        var eol = body.find("\r\n", i).or_else(-1)
        if eol < 0:
            return "BAD-CHUNKING"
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


def test_streaming_response_chunked() raises:
    var server = start_server()
    var t0 = now_ns_outside()
    var resp = run_exchange(server.port(), "GET /stream HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var ms = (now_ns_outside() - t0) // 1_000_000
    server.stop()
    _ = server.join()
    assert_true("Transfer-Encoding: chunked\r\n" in resp, resp)
    assert_true("Content-Length" not in resp, resp)
    assert_equal(dechunk(body_of(resp)), "head;t0;t1;t2;t3;")
    assert_true(ms >= 150, String("stream took only ", ms, " ms"))


def test_keepalive_continues_after_stream() raises:
    var server = start_server()
    var req = String("GET /stream HTTP/1.1\r\nHost: t\r\n\r\n")
    req += "GET /method HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    var resp = run_exchange(server.port(), req)
    server.stop()
    _ = server.join()
    assert_equal(count(resp, "HTTP/1.1 200 OK"), 2)
    assert_true("0\r\n\r\nHTTP/1.1 200 OK" in resp, resp)
    assert_true(resp.endswith("GET"), resp)


def test_streaming_http10_close_delimited() raises:
    var server = start_server()
    var resp = run_exchange(server.port(), "GET /stream HTTP/1.0\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true("Transfer-Encoding" not in resp, resp)
    assert_true("Connection: close" in resp, resp)
    assert_equal(body_of(resp), "head;t0;t1;t2;t3;")


__async def stream_and_fast_requests(port: Int) -> Int:
    # One slow stream in flight while 50 ordinary requests go through.
    var results = Channel[Int].create(64)
    spawn(keepalive_client(port, 50, results)).detach()
    var t0 = now_ns()
    _ = __await results.ready()
    var fast = results.pop()
    var fast_ms = (now_ns() - t0) // 1_000_000
    results.free()
    return fast * 10_000 + fast_ms


__async def slow_stream_client(port: Int) -> Int:
    var c = __await connect("127.0.0.1", port, attempts=5)
    var req = "GET /stream HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    _ = __await c.stream.write_all(Int(req.unsafe_ptr()), req.byte_length())
    _ = __await sleep_ms(1000)
    c.stream.close()
    return 0


__async def stream_isolation(port: Int) -> Int:
    var slow = spawn(slow_stream_client(port))
    _ = __await sleep_ms(20)  # the stream is now in flight
    var r = __await spawn(stream_and_fast_requests(port)).join()
    _ = __await slow^.join()
    return r


def test_other_connections_served_during_stream() raises:
    var server = HttpServer.start(handler, "127.0.0.1", 0, workers=1)
    var rt = Runtime()
    var r = rt.block_on(stream_isolation(server.port()))
    server.stop()
    _ = server.join()
    assert_equal(r // 10_000, 50)  # all 50 fast requests answered
    assert_true(r % 10_000 < 150, String("fast requests took ", r % 10_000, " ms"))


__async def disconnect_mid_stream(port: Int) -> Int:
    var c = __await connect("127.0.0.1", port, attempts=5)
    var req = "GET /endless HTTP/1.1\r\nHost: t\r\n\r\n"
    _ = __await c.stream.write_all(Int(req.unsafe_ptr()), req.byte_length())
    _ = __await sleep_ms(50)
    c.stream.close()  # client goes away while the producer is streaming
    _ = __await sleep_ms(100)
    # The server must still be healthy.
    var c2 = __await connect("127.0.0.1", port, attempts=5)
    var req2 = "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"
    _ = __await c2.stream.write_all(Int(req2.unsafe_ptr()), req2.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 2_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c2.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c2.stream.close()
            var s = take_buf(buf)
            return 1 if s.startswith("HTTP/1.1 200 OK") else 0
        buf_commit(buf, r.n)


def test_client_disconnect_mid_stream() raises:
    var server = HttpServer.start(handler, "127.0.0.1", 0, workers=1)
    var rt = Runtime()
    var ok = rt.block_on(disconnect_mid_stream(server.port()))
    server.stop()  # also exercises stopping with producers running/finished
    _ = server.join()
    assert_equal(ok, 1)


@no_inline
def conn_layout() -> String:
    """Where the parts of a connection's record begin, and its size:
    `response flags last-flag decoder rest size`, in bytes. (Addresses in
    memory that is never read or written.)"""
    var p = unsafe_alloc[Conn](1)
    var base = Int(p)
    var text = String(
        Int(Pointer(to=p[].status)) - base,
        " ",
        Int(Pointer(to=p[].keep_alive)) - base,
        " ",
        Int(Pointer(to=p[].shut)) - base,
        " ",
        Int(Pointer(to=p[].dec)) - base,
        " ",
        Int(Pointer(to=p[].peer)) - base,
        " ",
        size_of[Conn](),
    )
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Conn].single()))
    return text^


def test_the_connections_record_is_laid_out_as_measured() raises:
    # `Conn` is laid out by use: what every request touches first and
    # together, the flags in one place, what few requests need last
    # (bench/README.md, "The connection's record"). Its layout is measured,
    # not obvious: one Bool put among the flags ran 3% lower on
    # baseline-h2c at 4,096 connections than the same Bool at the record's
    # end (bench/README.md, 2026-11-19). So a new field goes at the end.
    # If one has to go earlier, measure (baseline-h2c and async at
    # thousands of connections), and then change these numbers.
    assert_equal(conn_layout(), "472 608 632 640 728 880", "Conn's layout changed: see the comment above this line")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
