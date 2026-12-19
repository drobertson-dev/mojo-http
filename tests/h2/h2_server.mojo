# HTTP/2 test server for tests/h2/h2_check.py and scripts/h2-check.sh:
# HTTP/2 on, short timeouts, and pages that exercise the parts of the server
# a client can't reach through hello_server; async handlers under /a/.
#
#   h2_server PORT [CERT.pem KEY.pem]

from std.ffi import _Global
from std.os import abort
from std.sys import argv

from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.grpc import GRPC_INVALID_ARGUMENT, GrpcCall, GrpcStream, ProtoWriter
from mojo_http.http import ERR_TOO_LARGE, HttpServer, Request, Response, Router, ServerConfig, Static, Stream
from mojo_http.runtime import now_ns, sleep_ms

comptime PATTERN = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ+/"
"""64 bytes; /big and /stream bodies repeat it."""


def query_int(req: Request, key: StringSpan, default: Int) -> Int:
    """`key=N` from the query string."""
    var q = String(req.query())
    for part in q.split("&"):
        var kv = String(part)
        var eq = kv.find("=").or_else(-1)
        if eq > 0 and String(kv[byte=:eq]) == key:
            try:
                return Int(String(kv[byte = eq + 1 :]))
            except:
                return default
    return default


def query_str(req: Request, key: StringSpan) -> String:
    var q = String(req.query())
    for part in q.split("&"):
        var kv = String(part)
        var eq = kv.find("=").or_else(-1)
        if eq > 0 and String(kv[byte=:eq]) == key:
            return String(kv[byte = eq + 1 :])
    return String()


def write_pattern(res: Response, n: Int):
    var left = n
    while left > 0:
        var k = min(left, 64)
        res.write_bytes(Int(PATTERN.ptr()), k)
        left -= k


__async def fast(s: Stream) -> Int:
    """`n` chunks of `size` bytes, as fast as the stream takes them."""
    var req = s.request()
    var n = query_int(req, "n", 10)
    var size = query_int(req, "size", 1000)
    var chunk = String()
    for i in range(size):
        chunk += PATTERN[byte = i % 64]
    var i = 0
    while i < n:
        if __await s.send(chunk) != 0:
            return 1
        i += 1
    return 0


__async def slow(s: Stream) -> Int:
    """A line every 50 ms until the stream fails (reset, closing)."""
    var i = 0
    while True:
        if __await s.send(String("line ", i, "\n")) != 0:
            return 1
        _ = __await sleep_ms(50)
        i += 1


__async def burst(s: Stream) -> Int:
    """`n` bytes at once, nothing for `quiet` ms, then a last line: an event
    stream whose first event is larger than the client's window."""
    var req = s.request()
    var n = query_int(req, "n", 70000)
    var first = String()
    for i in range(n):
        first += PATTERN[byte = i % 64]
    if __await s.send(first) != 0:
        return 1
    _ = __await sleep_ms(query_int(req, "quiet", 2500))
    if __await s.send("end\n") != 0:
        return 1
    return 0


def hex_of(b: Span[UInt8, _]) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for x in b:
        out += digits[byte = Int(x >> 4) : Int(x >> 4) + 1]
        out += digits[byte = Int(x & 15) : Int(x & 15) + 1]
    return out^


def unhex(c: UInt8) -> UInt8:
    return c - 48 if c <= 57 else c - 87


def handle(req: Request, res: Response):
    var path = req.path()
    if path == "/hv":
        # The shared header-value cases: X-V's byte view, text view, presence.
        res.text(String(hex_of(req.header_bytes("x-v")), "|", hex_of(req.header("x-v").as_bytes()), "|", req.has_header("x-v")))
    elif path == "/rv":
        # A response field X-V with the query's hex as its value.
        var q = req.query().as_bytes()
        var v = List[UInt8]()
        for k in range(0, len(q) - 1, 2):
            v.append(unhex(q[k]) * 16 + unhex(q[k + 1]))
        res.header_bytes("X-V", v)
        res.text("rv")
    elif req.header("x-views").byte_length() > 0:
        res.text(String(path, "|", req.query()))  # the target-form cases
    elif path == "/":
        res.header("Content-Type", "text/plain")
        res.text("Hello, World!")
    elif path == "/echo":
        res.header("Content-Type", "application/octet-stream")
        res.header("X-Body-Len", String(req.body_len()))
        res.write_bytes(req.body_bytes())
    elif path == "/big":
        write_pattern(res, query_int(req, "n", 100000))
    elif path == "/tagged":
        res.header("X-Tag", query_str(req, "tag"))
        write_pattern(res, query_int(req, "n", 1))
    elif path == "/headers":
        var n = query_int(req, "n", 10)
        var value = String()
        for i in range(100):
            value += PATTERN[byte = i % 64]
        for i in range(n):
            res.header(String("X-H-", i), value)
        res.text("headers")
    elif path == "/req-header":
        res.text(req.header(query_str(req, "name")))
    elif path == "/status":
        res.status(query_int(req, "code", 200))
        res.text("s")
    elif path == "/conn-headers":
        res.header("Connection", "keep-alive")
        res.header("Keep-Alive", "timeout=5")
        res.header("Transfer-Encoding", "chunked")
        res.header("Upgrade", "h2c")
        res.header("Proxy-Connection", "close")
        res.header("X-Mixed-Case", "  padded value  ")
        res.text("ok")
    elif path == "/stream":
        res.stream[fast]()
    elif path == "/slow":
        res.stream[slow]()
    elif path == "/burst":
        res.stream[burst]()
    elif path == "/cookie":
        res.header("Set-Cookie", "session=s3cr3t")
        res.text("c")
    elif path == "/close":
        res.close_connection()
        res.text("bye")
    elif path == "/info":
        res.text(
            String(
                "h2=",
                req.is_http2(),
                " method=",
                req.method(),
                " target=",
                req.target(),
                " body=",
                req.body_len(),
                " headers=",
                req.header_count(),
            )
        )
    elif path.startswith("/target/"):
        res.text(req.target())  # as sent: escapes kept
    else:
        res.status(404)
        res.text("not found\n")


# Async handlers (under /a/): bodies read as they arrive, responses sent in
# pieces.


@no_inline
def new_acc() -> Int:
    var p = alloc(Layout[Int](length=2))
    p.unsafe_ptr()[unsafe_offset=0] = 0
    p.unsafe_ptr()[unsafe_offset=1] = 0
    return Int(p^.unsafe_leak())


@no_inline
def acc_add(acc: Int, p: Int, n: Int):
    """Length and a hash of the bytes (h2_check.py computes the same)."""
    var a = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=acc)
    var b = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
    var h = a[unsafe_offset=1]
    for i in range(n):
        h = (h * 131 + Int(b[unsafe_offset=i])) & 0xFFFFFFFFFFFF
    a[unsafe_offset=1] = h
    a[] += n


@no_inline
def finish_count(res: Response, acc: Int, code: Int):
    var a = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=acc)
    res.text(String(a[], " ", a[unsafe_offset=1], " ", code))
    dealloc(ThinAllocation(unsafe_owned_ptr=a).unsafe_with_layout(Layout[Int](length=2)))


__async def count_body(req: Request, res: Response) -> Int:
    var acc = new_acc()
    while True:
        var n = __await req.read()
        if n <= 0:
            finish_count(res, acc, n)
            return 0
        acc_add(acc, Int(req.chunk_bytes().unsafe_ptr()), n)


__async def slow_count(req: Request, res: Response) -> Int:
    """Reads nothing for 500 ms, then counts the body."""
    _ = __await sleep_ms(500)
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


__async def duplex(req: Request, res: Response) -> Int:
    """Sends each piece of the body back as it arrives."""
    while True:
        var n = __await req.read()
        if n < 0:
            return 1
        if n == 0:
            return 0
        if __await res.send_bytes(req.chunk_bytes()) != 0:
            return 1


__async def parts(req: Request, res: Response) -> Int:
    res.text("p0;")
    var i = 1
    while i < 4:
        if __await res.send(String("p", i, ";")) != 0:
            return 1
        _ = __await sleep_ms(10)
        i += 1
    return 0


__async def later(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(30)
    res.text("later")
    return 0


__async def fail(req: Request, res: Response) -> Int:
    return 1


__async def fail_mid(req: Request, res: Response) -> Int:
    _ = __await res.send("partial;")
    return 1


__async def declared(req: Request, res: Response) -> Int:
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


__async def ws_route(req: Request, res: Response) -> Int:
    """A WebSocket route reached over HTTP/2: `accept` sets a 400."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    return 1


__async def declared_edges(req: Request, res: Response) -> Int:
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
    res.content_length(10)
    res.text("short")
    return 0


def with_trailers(req: Request, res: Response):
    """/t/body: a body and two trailers; ?empty: no body, the trailers."""
    res.header("Content-Type", "text/plain")
    if not (req.query() == "empty"):
        res.text("trailed body")
    res.trailer("x-checksum", "abc123")
    res.trailer("x-count", "2")
    res.trailer("content-type", "refused")  # not a trailer field


__async def stream_trailers(req: Request, res: Response) -> Int:
    """/a/t/stream: three pieces sent, then trailers."""
    var i = 0
    while i < 3:
        if __await res.send(String("piece", i, ";")) != 0:
            return 1
        i += 1
    res.trailer("x-pieces", "3")
    return 0


def get_sum(req: Request, res: Response):
    """The benchmark's GetSum: SumRequest{a=1, b=2} to SumReply{result=1}."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    var r = call.reader()
    var a = 0
    var b = 0
    while r.next():
        if r.field == 1:
            a = r.int32()
        elif r.field == 2:
            b = r.int32()
    if r.bad:
        call.fail(GRPC_INVALID_ARGUMENT, "malformed SumRequest")
        return
    var w = ProtoWriter()
    w.int32(1, a + b)
    call.reply(w)


def grpc_fail(req: Request, res: Response):
    """The test.Check/Fail method: INVALID_ARGUMENT, its message %-encoded."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    call.fail(GRPC_INVALID_ARGUMENT, "bad input: 100% ünïcode")


def grpc_echo(req: Request, res: Response):
    """The test.Check/Echo method: the message back, and a metadata value
    as a response field; `x-compress` chooses the reply's coding."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    res.header("x-seen", String(call.metadata("x-tag")))
    var want = call.metadata("x-compress")
    if want.byte_length() > 0:
        call.compress_replies(want)  # gzip, deflate or identity
    call.reply_bytes(call.message())


__async def grpc_count(req: Request, res: Response) -> Int:
    """The test.Check/Count method, server streaming: Num{n} to n replies Num{1..n}."""
    var call = GrpcStream(req, res)
    if not call.ok():
        return 0
    if __await call.recv() != 1:
        return 0
    var r = call.reader()
    var n = 0
    while r.next():
        if r.field == 1:
            n = r.int32()
    var i = 1
    while i <= n:
        var w = ProtoWriter()
        w.int32(1, i)
        if __await call.send(w) != 0:
            return 1
        i += 1
    call.finish()
    return 0


__async def grpc_total(req: Request, res: Response) -> Int:
    """The test.Check/Total method, client streaming: the sum of Num{n}s, one reply."""
    var call = GrpcStream(req, res)
    if not call.ok():
        return 0
    var total = 0
    while True:
        var got = __await call.recv()
        if got != 1:
            if got < 0:
                return 0
            break
        var r = call.reader()
        while r.next():
            if r.field == 1:
                total += r.int32()
    var w = ProtoWriter()
    w.int32(1, total)
    if __await call.send(w) != 0:
        return 1
    call.finish()
    return 0


__async def grpc_chat(req: Request, res: Response) -> Int:
    """The test.Check/Chat method, bidirectional: each message back as it comes."""
    var call = GrpcStream(req, res)
    if not call.ok():
        return 0
    while True:
        var got = __await call.recv()
        if got != 1:
            if got < 0:
                return 0
            break
        if __await call.send_bytes(call.message()) != 0:
            return 1
    call.finish()
    return 0


__async def grpc_slow(req: Request, res: Response) -> Int:
    """The test.Check/Slow method, server streaming: Num{i} every 100 ms, ten of them
    (a client's deadline cuts it short)."""
    var call = GrpcStream(req, res)
    if not call.ok():
        return 0
    if __await call.recv() != 1:
        return 0
    var i = 1
    while i <= 10:
        _ = __await req.context().sleep_ms(100)
        var w = ProtoWriter()
        w.int32(1, i)
        if __await call.send(w) != 0:
            return 1
        i += 1
    call.finish()
    return 0


def _no_stops() -> List[Int]:
    return List[Int](length=4, fill=0)


@no_inline
def stops() -> Pointer[List[Int], MutUntrackedOrigin]:
    """What became of the calls that sleep: 0, slept through; 1, woken
    early (cancelled); 2, how long the last one cancelled had slept, ms."""
    try:
        return _Global["h2_server.stops", _no_stops].get_or_create_ptr()
    except:
        abort("no record")


@no_inline
def slept(code: Int, since: Int):
    var s = stops()
    if code == 0:
        s[][0] += 1
    else:
        s[][1] += 1
        s[][2] = (now_ns() - since) // 1_000_000


@no_inline
def num_of(call: GrpcCall) -> Int:
    var r = call.reader()
    var n = 0
    while r.next():
        if r.field == 1:
            n = r.int64()
    return n


__async def grpc_sleep(req: Request, res: Response) -> Int:
    """The test.Check/Sleep method, unary and async: sleep Num{ms} (the
    runtime's own sleep, which knows nothing of the call), then Num{1}."""
    if __await req.read_body() != 0:
        return 1
    var call = GrpcCall(req, res)
    if not call.ok():
        return 0
    var since = now_ns()
    var st = __await sleep_ms(num_of(call))
    slept(st.code, since)
    var w = ProtoWriter()
    w.int64(1, 1)
    call.reply(w)
    return st.code


__async def grpc_drip(req: Request, res: Response) -> Int:
    """The test.Check/Drip method, server streaming: Num{i} every 100 ms for five
    seconds, by the runtime's own sleep."""
    var call = GrpcStream(req, res)
    if not call.ok():
        return 0
    if __await call.recv() != 1:
        return 0
    var since = now_ns()
    var i = 1
    var code = 0
    while i <= 50 and code == 0:
        var w = ProtoWriter()
        w.int32(1, i)
        _ = __await call.send(w)
        var st = __await sleep_ms(100)
        code = st.code
        i += 1
    slept(code, since)
    call.finish()
    return code


__async def grpc_burst(req: Request, res: Response) -> Int:
    """The test.Check/Burst method, server streaming: a message of Num{n}
    bytes (field 2), nothing for 2.5 s, then Num{1}."""
    var call = GrpcStream(req, res)
    if not call.ok():
        return 0
    if __await call.recv() != 1:
        return 0
    var r = call.reader()
    var n = 0
    while r.next():
        if r.field == 1:
            n = r.int32()
    var first = String()
    for i in range(n):
        first += PATTERN[byte = i % 64]
    var w = ProtoWriter()
    w.string(2, first)
    if __await call.send(w) != 0:
        return 1
    var st = __await sleep_ms(2500)
    if st.code != 0:
        return st.code
    var last = ProtoWriter()
    last.int32(1, 1)
    if __await call.send(last) != 0:
        return 1
    call.finish()
    return 0


def grpc_stops(req: Request, res: Response):
    """The test.Check/Stops method: Num{slept through}, then field 2 woken early, 3
    the last such one's milliseconds."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    var s = stops()
    var w = ProtoWriter()
    w.put_varint(1, s[][0])
    w.put_varint(2, s[][1])
    w.put_varint(3, s[][2])
    call.reply(w)


def grpc_deadline(req: Request, res: Response):
    """The test.Check/Deadline method: the milliseconds the call's grpc-timeout leaves
    (Num{ms}), or -1 without one."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    var left = -1
    if call.deadline_ns() != 0:
        left = (call.deadline_ns() - req.context().now_ns()) // 1_000_000
    var w = ProtoWriter()
    w.int64(1, left)
    call.reply(w)


def app() -> Router:
    var r = Router()
    r.get("/t/body", with_trailers)
    r.get[stream_trailers]("/a/t/stream")
    r.post("/benchmark.BenchmarkService/GetSum", get_sum)
    r.post("/test.Check/Fail", grpc_fail)
    r.post("/test.Check/Echo", grpc_echo)
    r.post("/test.Check/Deadline", grpc_deadline)
    r.post[grpc_count]("/test.Check/Count")
    r.post[grpc_total]("/test.Check/Total")
    r.post[grpc_chat]("/test.Check/Chat")
    r.post[grpc_slow]("/test.Check/Slow")
    r.post[grpc_sleep]("/test.Check/Sleep")
    r.post[grpc_drip]("/test.Check/Drip")
    r.post[grpc_burst]("/test.Check/Burst")
    r.post("/test.Check/Stops", grpc_stops)
    r.post[count_body]("/a/count")
    r.post[slow_count]("/a/slow-count")
    r.post[echo_all]("/a/echo")
    r.post[duplex]("/a/duplex")
    r.get[parts]("/a/parts")
    r.get[later]("/a/later")
    r.get[fail]("/a/fail")
    r.get[fail_mid]("/a/fail-mid")
    r.get[declared]("/a/declared")
    r.get[declared_edges]("/a/declared-edges")
    r.get[ws_route]("/a/ws")
    r.fallback(handle)
    return r^


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var port = Int(String(args[1])) if len(args) > 1 else 18560
    var config = ServerConfig.default()
    config.h2 = True
    config.idle_timeout_ms = 2000
    config.request_timeout_ms = 1500
    config.write_timeout_ms = 1500
    # A fifth argument, `h3`: HTTP/3 too, on the same port over UDP (the
    # gRPC routes over HTTP/3: scripts/h3-grpc-ws-check.sh).
    config.h3 = len(args) > 4 and String(args[4]) == "h3"
    var server: HttpServer
    if len(args) > 3:
        server = HttpServer.start_tls(
            Static(app(), "tests/h2/data", prefix="/s/"), "127.0.0.1", port, read_file(args[2]), read_file(args[3]), 1, config
        )
    else:
        server = HttpServer.start(Static(app(), "tests/h2/data", prefix="/s/"), "127.0.0.1", port, 1, config)
    print("h2_server listening on port", server.port(), flush=True)
    _ = server.join()
