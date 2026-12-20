# HTTP/2 through the server, in process over real sockets: prior-knowledge
# (h2c) connections whose frames are built here with the HPACK encoder, and
# whose responses are read back with the decoder. The behaviour in detail
# (limits, timeouts, flow control, TLS) is checked by scripts/h2-check.sh.

from std.os import listdir, makedirs, remove, rmdir
from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_true, TestSuite

from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.h2.frame import (
    COMPRESSION_ERROR,
    CONTINUATION,
    FRAME_HEADER,
    DATA,
    FLAG_END_HEADERS,
    FLAG_END_STREAM,
    GOAWAY,
    HEADERS,
    PREFACE,
    RST_STREAM,
    SETTINGS,
    SETTINGS_INITIAL_WINDOW_SIZE,
    WINDOW_UPDATE,
    append_frame_header,
    frame_flags,
    frame_length,
    frame_stream,
    frame_type,
    u32,
)
from mojo_http.h2.server import _begin_block, _finish_block
from mojo_http.h2.hpack import HPACK_OK, HpackDecoder, HpackTables, encode_field
from mojo_http.compress import INFLATE_OK, Gzip
from mojo_http.http import Compress, HttpServer, Request, Response, Router, ServerConfig, Static, Stream
from mojo_http.http.buffer import ByteBuf, bytes_equal
from mojo_http.http.static import DEFAULT_CACHE_FILE_MAX
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms


def test_frame_header_writes_one_header() raises:
    # Headers at odd offsets, including a buffer that needs to grow.
    for n in [0, 1, 255, 256, 0x11017]:
        var b = ByteBuf(3)
        b.append_str("abc")
        append_frame_header(b, n, HEADERS, FLAG_END_HEADERS, 0xF1234567)
        assert_equal(b.readable(), 12)
        var p = b.read_ptr() + 3
        assert_equal(frame_length(p), n)
        assert_equal(frame_type(p), HEADERS)
        assert_equal(frame_flags(p), FLAG_END_HEADERS)
        assert_equal(u32(p + 5), 0x71234567)
        assert_true(b.writable() >= n)
        _ = b^


def test_header_block_growth_and_continuation() raises:
    # Start partway through a write queue. Both encoding and inserting
    # CONTINUATION headers may compact or grow the buffer.
    var data = List[UInt8](length=100000, fill=0)
    for i in range(len(data)):
        data[i] = UInt8(((i * 571) ^ (i >> 10)) & 255)
    var src = Int(data.unsafe_ptr())
    var sid = 1
    for limit in [16384, 32767]:
        for size in [0, 1, limit - 1, limit, limit + 1, limit * 2, limit * 2 + 1, limit * 3]:
            for cap in [0, 40, size + 19, size + 40, size + 128]:
                for end in [False, True]:
                    var out = ByteBuf(cap)
                    out.append(src, 31)
                    out.consume(21)
                    var start = _begin_block(out, sid, end)
                    out.append(src, size)
                    _finish_block(out, start, sid, limit)
                    assert_true(bytes_equal(out.read_ptr(), src + 21, 10))
                    out.consume(10)
                    var off = 0
                    while True:
                        var n = min(limit, size - off)
                        assert_true(out.readable() >= FRAME_HEADER + n)
                        var p = out.read_ptr()
                        assert_equal(frame_type(p), HEADERS if off == 0 else CONTINUATION)
                        assert_equal(frame_length(p), n)
                        assert_equal(frame_stream(p), sid)
                        var flags = FLAG_END_STREAM if off == 0 and end else 0
                        if off + n == size:
                            flags |= FLAG_END_HEADERS
                        assert_equal(frame_flags(p), flags)
                        assert_true(bytes_equal(p + FRAME_HEADER, src + off, n))
                        out.consume(FRAME_HEADER + n)
                        off += n
                        if off == size:
                            break
                    assert_equal(out.readable(), 0)
                    sid += 2
    _ = data^


# ------------------------------------------------------------ server side

__async def ticker(s: Stream) -> Int:
    var i = 0
    while i < 3:
        if __await s.send(String("t", i, ";")) != 0:
            return 1
        _ = __await sleep_ms(20)
        i += 1
    return 0


__async def endless(s: Stream) -> Int:
    while True:
        if __await s.send("data;") != 0:
            return 1
        _ = __await sleep_ms(5)


def handler(req: Request, res: Response):
    var path = req.path()
    if path == "/":
        res.header("Content-Type", "text/plain")
        res.text("Hello")
    elif path == "/echo":
        res.write_bytes(req.body_bytes())
    elif path == "/info":
        res.text(String(req.method(), " ", req.target(), " ", req.header("host"), " h2=", req.is_http2()))
    elif path == "/stream":
        res.text("head;")
        res.stream[ticker]()
    elif path == "/bye":
        res.close_connection()
        res.text("bye")
    elif path == "/large-field":
        res.header("X-Large", String("~") * 15000)
    elif path == "/endless":
        res.stream[endless]()
    else:
        res.status(404)
        res.text("missing")


__async def later(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(20)
    res.text(String("later ", req.path()))
    return 0


__async def parts(req: Request, res: Response) -> Int:
    res.text("p0;")
    var i = 1
    while i < 3:
        if __await res.send(String("p", i, ";")) != 0:
            return 1
        i += 1
    return 0


__async def echo_all(req: Request, res: Response) -> Int:
    if __await req.read_body() != 0:
        return 1
    res.text(String("all:", req.body()))
    return 0


__async def fail(req: Request, res: Response) -> Int:
    return 1


__async def sleepy(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(300)
    res.text("slept")
    return 0


__async def ws_echo(req: Request, res: Response) -> Int:
    """A WebSocket (RFC 8441 over HTTP/2): each message answered with what
    the request looked like."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    while True:
        var kind = __await ws.receive()
        if kind < 0:
            return 0
        if __await ws.send_text(ws_reply(req, ws.message())) != 0:
            return 0


@no_inline
def ws_reply(req: Request, msg: StringSpan) -> String:
    if msg == "big":
        return String("x") * 70000  # more than a default window
    return String("echo ", msg, " ", req.method(), " ", req.is_websocket())


__async def forever(req: Request, res: Response) -> Int:
    var st = __await sleep_ms(30_000)
    res.text("woke")
    return 0 if st.ok() else 1


def start_server(h1: Bool = True) raises -> HttpServer:
    var config = ServerConfig.default()
    config.h2 = True
    config.h1 = h1
    var app = Router()
    app.get[later]("/a/later")
    app.get[parts]("/a/parts")
    app.post[echo_all]("/a/echo")
    app.get[fail]("/a/fail")
    app.get[sleepy]("/a/sleepy")
    app.get[forever]("/a/forever")
    app.get[ws_echo]("/a/ws")
    app.fallback(handler)
    return HttpServer.start(app^, "127.0.0.1", 0, workers=1, config=config)


# ------------------------------------------------------------ client side

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


@no_inline
def new_buf() -> Int:
    var mem = alloc(Layout[ByteBuf].single())
    mem.unsafe_ptr().unsafe_write(ByteBuf(8192))
    return Int(mem^.unsafe_leak())


@no_inline
def free_buf(addr: Int):
    var p = BufPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[ByteBuf].single()))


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
def buf_ptr(addr: Int) -> Int:
    return BufPtr(unsafe_from_address=addr)[].read_ptr()


@no_inline
def buf_len(addr: Int) -> Int:
    return BufPtr(unsafe_from_address=addr)[].readable()


__async def h2_exchange(port: Int, req: Int, deadline_ms: Int, goaway: Bool) -> Int:
    """Send the bytes of buffer `req`, then (with `goaway`) a GOAWAY, as an
    HTTP/2 client says it's done: the server answers the streams and
    closes. (A half-close would say the client left: its handlers are
    cancelled.) Read until the server closes or the deadline: a buffer of
    what came back."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    var out = new_buf()
    if not c.ok():
        return out
    if goaway:
        var b = BufPtr(unsafe_from_address=req)
        append_frame_header(b[], 8, GOAWAY, 0, 0)
        for _ in range(8):
            b[].append_byte(0)  # last stream 0, NO_ERROR
    _ = __await c.stream.write_all(buf_ptr(req), buf_len(req))
    var deadline = now_ns() + deadline_ms * 1_000_000
    while True:
        var w = buf_room(out, 16384)
        var r = __await c.stream.read_until(w, buf_writable(out), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return out
        buf_commit(out, r.n)


__async def h2_exchange_later(port: Int, first: Int, second: Int, delay_ms: Int) -> Int:
    """As `h2_exchange`, the bytes in two writes `delay_ms` apart (a
    WebSocket's frames after its answer), then a GOAWAY."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    var out = new_buf()
    if not c.ok():
        return out
    var b = BufPtr(unsafe_from_address=second)
    append_frame_header(b[], 8, GOAWAY, 0, 0)
    for _ in range(8):
        b[].append_byte(0)  # last stream 0, NO_ERROR
    _ = __await c.stream.write_all(buf_ptr(first), buf_len(first))
    _ = __await sleep_ms(delay_ms)
    _ = __await c.stream.write_all(buf_ptr(second), buf_len(second))
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(out, 16384)
        var r = __await c.stream.read_until(w, buf_writable(out), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return out
        buf_commit(out, r.n)


__async def h2_exchange_steps(port: Int, steps: List[Int]) -> Int:
    """As `h2_exchange_later`, in any number of writes: `steps` holds a
    buffer and the milliseconds to wait after it, in turn. A GOAWAY goes
    with the last."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    var out = new_buf()
    if not c.ok():
        return out
    var b = BufPtr(unsafe_from_address=steps[len(steps) - 2])
    append_frame_header(b[], 8, GOAWAY, 0, 0)
    for _ in range(8):
        b[].append_byte(0)  # last stream 0, NO_ERROR
    for k in range(len(steps) // 2):
        _ = __await c.stream.write_all(buf_ptr(steps[2 * k]), buf_len(steps[2 * k]))
        if steps[2 * k + 1] > 0:
            _ = __await sleep_ms(steps[2 * k + 1])
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(out, 16384)
        var r = __await c.stream.read_until(w, buf_writable(out), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return out
        buf_commit(out, r.n)


def server_setting(addr: Int, id: Int) -> Int:
    """A setting from the server's SETTINGS frame, or -1."""
    var p = buf_ptr(addr)
    var end = p + buf_len(addr)
    while end - p >= 9:
        var n = frame_length(p)
        if frame_type(p) == SETTINGS and (frame_flags(p) & 1) == 0:
            var k = 0
            while k + 6 <= n:
                var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + 9 + k)
                if (Int(q[]) << 8 | Int(q[unsafe_offset=1])) == id:
                    return u32(p + 9 + k + 2)
                k += 6
        p += 9 + n
    return -1


def run(port: Int, req: Int, deadline_ms: Int = 3000, goaway: Bool = True) -> Int:
    var rt = Runtime()
    return rt.block_on(h2_exchange(port, req, deadline_ms, goaway))


struct Client(Movable):
    """Builds a client's bytes: the preface and SETTINGS, then requests."""

    var t: HpackTables
    var addr: Int

    def __init__(out self):
        self.t = HpackTables()
        self.addr = new_buf()
        var b = BufPtr(unsafe_from_address=self.addr)
        b[].append(Int(PREFACE.ptr()), 24)
        append_frame_header(b[], 0, SETTINGS, 0, 0)

    def request(mut self, sid: Int, method: StringSpan, path: StringSpan, body: StringSpan = "", accept_encoding: StringSpan = ""):
        var block = ByteBuf(256)
        self._field(block, ":method", method)
        self._field(block, ":scheme", "http")
        self._field(block, ":authority", "example.test")
        self._field(block, ":path", path)
        if accept_encoding.byte_length() > 0:
            self._field(block, "accept-encoding", accept_encoding)
        var b = BufPtr(unsafe_from_address=self.addr)
        var end = FLAG_END_STREAM if body.byte_length() == 0 else 0
        append_frame_header(b[], block.readable(), HEADERS, FLAG_END_HEADERS | end, sid)
        b[].append(block.read_ptr(), block.readable())
        _ = block^  # alive until the copy is made (runtime finding R3)
        if body.byte_length() > 0:
            append_frame_header(b[], body.byte_length(), DATA, FLAG_END_STREAM, sid)
            b[].append(Int(body.unsafe_ptr()), body.byte_length())

    def _field(self, mut block: ByteBuf, name: StringSpan, value: StringSpan):
        encode_field(
            block, self.t, Int(name.unsafe_ptr()), name.byte_length(), Int(value.unsafe_ptr()), value.byte_length()
        )


    def connect(mut self, sid: Int, path: StringSpan, protocol: StringSpan = "websocket"):
        """An extended CONNECT (RFC 8441), its stream left open."""
        var block = ByteBuf(256)
        self._field(block, ":method", "CONNECT")
        self._field(block, ":protocol", protocol)
        self._field(block, ":scheme", "http")
        self._field(block, ":authority", "example.test")
        self._field(block, ":path", path)
        self._field(block, "sec-websocket-version", "13")
        var b = BufPtr(unsafe_from_address=self.addr)
        append_frame_header(b[], block.readable(), HEADERS, FLAG_END_HEADERS, sid)
        b[].append(block.read_ptr(), block.readable())
        _ = block^  # alive until the copy is made (runtime finding R3)


@no_inline
def ws_data(addr: Int, sid: Int, op: Int, payload: StringSpan, end: Bool = False):
    """A DATA frame holding one masked WebSocket frame (a client's), its
    payload under 126 bytes."""
    var b = BufPtr(unsafe_from_address=addr)
    var n = payload.byte_length()
    append_frame_header(b[], n + 6, DATA, FLAG_END_STREAM if end else 0, sid)
    b[].append_byte(UInt8(0x80 | op))
    b[].append_byte(UInt8(0x80 | n))
    var key = [0x12, 0x34, 0x56, 0x78]
    for k in range(4):
        b[].append_byte(UInt8(key[k]))
    var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(payload.unsafe_ptr()))
    for i in range(n):
        b[].append_byte(q[unsafe_offset=i] ^ UInt8(key[i & 3]))


@no_inline
def ws_close(addr: Int, sid: Int, code: Int, end: Bool = False):
    """A DATA frame holding a masked close frame with `code`."""
    var b = BufPtr(unsafe_from_address=addr)
    append_frame_header(b[], 8, DATA, FLAG_END_STREAM if end else 0, sid)
    b[].append_byte(0x88)
    b[].append_byte(0x82)
    for _ in range(4):
        b[].append_byte(0)  # a zero mask
    b[].append_byte(UInt8(code >> 8))
    b[].append_byte(UInt8(code & 0xFF))


@fieldwise_init
struct Reply(Copyable, Movable):
    var status: String
    var fields: String
    """`name: value` lines."""
    var body: String
    var reset: Int
    var ended: Bool
    var raw: List[UInt8]
    """The body as bytes."""


def text(p: Int, n: Int) -> String:
    var out = String()
    var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
    for i in range(n):
        out += chr(Int(q[unsafe_offset=i]))
    return out^


def parse(addr: Int, sid: Int, mut goaway: Int) raises -> Reply:
    """The response on stream `sid` in the bytes the server sent; `goaway`
    gets the error code of a GOAWAY (-1 if none)."""
    var t = HpackTables()
    var d = HpackDecoder()
    var r = Reply(String(), String(), String(), -1, False, List[UInt8]())
    var p = buf_ptr(addr)
    var end = p + buf_len(addr)
    goaway = -1
    while end - p >= 9:
        var n = frame_length(p)
        assert_true(end - p >= 9 + n, "truncated frame")
        var kind = frame_type(p)
        var s = frame_stream(p)
        if kind == GOAWAY:
            goaway = u32(p + 9 + 4)
        if kind == HEADERS:
            assert_true((frame_flags(p) & FLAG_END_HEADERS) != 0)
            var out = ByteBuf(256)
            var fields = List[Int]()
            assert_equal(d.decode(t, p + 9, n, out, fields, 1 << 20), HPACK_OK)
            if s == sid:
                for k in range(len(fields) // 4):
                    var name = text(out.ptr() + fields[4 * k], fields[4 * k + 1])
                    var value = text(out.ptr() + fields[4 * k + 2], fields[4 * k + 3])
                    if name == ":status":
                        r.status = value
                    else:
                        r.fields += name + ": " + value + "\n"
            _ = out^
        if s == sid:
            if kind == DATA:
                r.body += text(p + 9, n)
                for k in range(n):
                    r.raw.append(UInt8(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + 9 + k)[]))
            if kind == RST_STREAM:
                r.reset = u32(p + 9)
            if (kind == DATA or kind == HEADERS) and (frame_flags(p) & FLAG_END_STREAM) != 0:
                r.ended = True
        p += 9 + n
    return r^


# ------------------------------------------------------------------ tests


def test_h2c_get() raises:
    var server = start_server()
    var c = Client()
    c.request(1, "GET", "/info?x=1")
    var resp = run(server.port(), c.addr)
    server.stop()
    _ = server.join()
    var goaway = 0
    var r = parse(resp, 1, goaway)
    assert_equal(r.status, "200")
    assert_equal(r.body, "GET /info?x=1 example.test h2=True")
    assert_true("content-length: 34\n" in r.fields, r.fields)
    assert_true("date: " in r.fields, r.fields)
    assert_true(r.ended)
    assert_equal(goaway, 0)  # the peer finished sending: GOAWAY(NO_ERROR)
    free_buf(c.addr)
    free_buf(resp)


def test_h2c_without_the_date_header() raises:
    var config = ServerConfig.default()
    config.h2 = True
    config.date_header = False
    var server = HttpServer.start(handler, "127.0.0.1", 0, workers=1, config=config)
    var c = Client()
    c.request(1, "GET", "/info?x=1")
    var resp = run(server.port(), c.addr)
    server.stop()
    _ = server.join()
    var goaway = 0
    var r = parse(resp, 1, goaway)
    assert_equal(r.status, "200")
    assert_true("content-length: 34\n" in r.fields, r.fields)
    assert_true("date" not in r.fields, r.fields)
    free_buf(c.addr)
    free_buf(resp)


def test_h2c_repeated_responses() raises:
    """One decoder reads the blocks in order as a client does. Repeated
    fields and changes to the dynamic table must both decode correctly."""
    var server = start_server()
    var c = Client()
    var paths = List[String]()
    for p in ["/info?x=1", "/info?x=1", "/info?x=1", "/", "/info?x=1", "/info?x=1", "/nothing", "/"]:
        paths.append(String(p))
    for k in range(len(paths)):
        c.request(1 + 2 * k, "GET", paths[k])
    var resp = run(server.port(), c.addr)
    server.stop()
    _ = server.join()
    var goaway = 0
    for k in range(len(paths)):
        var r = parse(resp, 1 + 2 * k, goaway)
        assert_true(r.ended, paths[k])
        assert_true("date: " in r.fields, r.fields)
        if paths[k] == "/info?x=1":
            assert_equal(r.status, "200")
            assert_equal(r.body, "GET /info?x=1 example.test h2=True")
            assert_true("content-length: 34\n" in r.fields, r.fields)
        elif paths[k] == "/":
            assert_equal(r.status, "200")
            assert_true("content-type: text/plain\n" in r.fields, r.fields)
        else:
            assert_equal(r.status, "404")
    free_buf(c.addr)
    free_buf(resp)


def _goaway_id(addr: Int) -> Int:
    var p = buf_ptr(addr)
    var end = p + buf_len(addr)
    while end - p >= 9:
        var n = frame_length(p)
        if n > end - p - 9:
            break
        if frame_type(p) == GOAWAY and n >= 8:
            return u32(p + 9) & 0x7FFFFFFF
        p += 9 + n
    return -1


def test_h2_requests_after_a_close_are_not_admitted() raises:
    for by_policy in [False, True]:
        var cfg = ServerConfig.default()
        cfg.h2 = True
        cfg.max_requests_per_conn = 2 if by_policy else 0
        var server = HttpServer.start(handler, "127.0.0.1", 0, workers=1, config=cfg)
        var c = Client()
        c.request(1, "GET", "/")
        c.request(3, "GET", "/" if by_policy else "/bye")
        c.request(5, "GET", "/")
        var resp = run(server.port(), c.addr, goaway=False)
        var st = server.stats()
        server.stop()
        _ = server.join()
        var error = -1
        assert_equal(_goaway_id(resp), 3)
        assert_equal(parse(resp, 1, error).body, "Hello")
        assert_equal(parse(resp, 3, error).body, "Hello" if by_policy else "bye")
        assert_equal(parse(resp, 5, error).status, "")
        assert_equal(error, 0)
        assert_equal(st.requests, 2)
        free_buf(c.addr)
        free_buf(resp)


def test_h2_header_error_follows_earlier_requests() raises:
    var server = start_server()
    var c = Client()
    c.request(1, "HEAD", "/")
    var b = BufPtr(unsafe_from_address=c.addr)
    append_frame_header(b[], 1, HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 3)
    b[].append_byte(0x80)  # indexed field, index zero
    c.request(5, "GET", "/")
    var resp = run(server.port(), c.addr, goaway=False)
    server.stop()
    _ = server.join()
    var error = -1
    var first = parse(resp, 1, error)
    assert_true(first.ended)
    assert_equal(first.status, "200")
    assert_equal(error, COMPRESSION_ERROR)
    assert_equal(parse(resp, 5, error).status, "")
    free_buf(c.addr)
    free_buf(resp)


def test_h2_complete_requests_resume_after_a_write() raises:
    # Enough output to stop reading halfway through the requests. Each
    # stream ends with its response head so its slot can be swept at once.
    var server = start_server()
    var c = Client()
    for i in range(28):
        c.request(1 + 2 * i, "HEAD", "/large-field")
    c.request(57, "GET", "/")
    var resp = run(server.port(), c.addr, deadline_ms=10000)
    var st = server.stats()
    server.stop()
    _ = server.join()
    assert_equal(st.requests, 29)
    var p = buf_ptr(resp)
    var end = p + buf_len(resp)
    var sid = 1
    while end - p >= 9:
        var n = frame_length(p)
        assert_true(n <= end - p - 9)
        if frame_type(p) == HEADERS:
            assert_equal(frame_stream(p), sid)
            if sid < 57:
                assert_true(n >= 15000)
                assert_true((frame_flags(p) & FLAG_END_STREAM) != 0)
            sid += 2
        p += 9 + n
    assert_equal(sid, 59)
    var error = -1
    assert_equal(parse(resp, 57, error).body, "Hello")
    free_buf(c.addr)
    free_buf(resp)


def test_h2c_data_finds_each_stream_across_gaps_and_slot_reuse() raises:
    var server = start_server()
    var c = Client()
    var b = BufPtr(unsafe_from_address=c.addr)
    var ids = List[Int]()
    for k in range(88):
        # Gap in the middle, consecutive IDs on each side.
        var sid = 2 * k + 1 + (256 if k >= 44 else 0)
        var block = ByteBuf(128)
        c._field(block, ":method", "POST")
        c._field(block, ":scheme", "http")
        c._field(block, ":authority", "example.test")
        c._field(block, ":path", "/echo")
        append_frame_header(b[], block.readable(), HEADERS, FLAG_END_HEADERS, sid)
        b[].append(block.read_ptr(), block.readable())
        _ = block^
        if k % 9 == 5:
            # The next HEADERS can reuse this slot.
            append_frame_header(b[], 4, RST_STREAM, 0, sid)
            for _ in range(4):
                b[].append_byte(0)
        else:
            ids.append(sid)
    for i in range(len(ids)):
        # Each live stream gets a prefix in order and a suffix in reverse.
        var part = String(ids[i], "-")
        append_frame_header(b[], part.byte_length(), DATA, 0, ids[i])
        b[].append_str(part)
    for i in range(len(ids) - 1, -1, -1):
        var part = String(i)
        append_frame_header(b[], part.byte_length(), DATA, FLAG_END_STREAM, ids[i])
        b[].append_str(part)
    var resp = run(server.port(), c.addr)
    server.stop()
    _ = server.join()
    for i in range(len(ids)):
        var goaway = -1
        var r = parse(resp, ids[i], goaway)
        assert_equal(r.status, "200", String("stream ", ids[i]))
        assert_true(r.ended and r.reset == -1)
        assert_equal(r.body, String(ids[i], "-", i))
    free_buf(c.addr)
    free_buf(resp)


def test_h2c_streams_side_by_side() raises:
    var server = start_server()
    var c = Client()
    c.request(1, "GET", "/stream")
    c.request(3, "POST", "/echo", "posted body")
    c.request(5, "GET", "/")
    c.request(7, "GET", "/nothing")
    var resp = run(server.port(), c.addr)
    var st = server.stats()
    server.stop()
    _ = server.join()
    assert_equal(st.requests, 4, String(st))
    assert_equal(st.s2xx, 3, String(st))
    assert_equal(st.s4xx, 1, String(st))
    assert_equal(st.aborted, 0, String(st))
    assert_equal(st.accepted, 1, String(st))
    var goaway = 0
    var s1 = parse(resp, 1, goaway)
    assert_equal(s1.body, "head;t0;t1;t2;")
    assert_true(s1.ended and "content-length" not in s1.fields, s1.fields)
    var s3 = parse(resp, 3, goaway)
    assert_equal(s3.body, "posted body")
    var s5 = parse(resp, 5, goaway)
    assert_equal(s5.status, "200")
    assert_true("content-type: text/plain\n" in s5.fields, s5.fields)
    var s7 = parse(resp, 7, goaway)
    assert_equal(s7.status, "404")
    free_buf(c.addr)
    free_buf(resp)


__async def h2_leaver(port: Int, req: Int) -> Int:
    """Send the bytes of buffer `req`, then close the connection 100 ms
    later (no reset, no GOAWAY): the client left."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    _ = __await c.stream.write_all(buf_ptr(req), buf_len(req))
    _ = __await sleep_ms(100)
    c.stream.close()
    return 0


def test_h2_connection_closed_cancels_handlers() raises:
    """A client that closes the connection while a handler works on its
    stream cancels the handler, as a reset would: the stop that follows
    needn't wait out its grace period."""
    var server = start_server()
    var c = Client()
    c.request(1, "GET", "/a/forever")
    var rt = Runtime()
    _ = rt.block_on(h2_leaver(server.port(), c.addr))
    from std.time import sleep, monotonic

    sleep(0.2)
    var t0 = monotonic()
    server.shutdown(grace_ms=5000)
    _ = server.join()
    var waited_ms = (monotonic() - t0) // 1_000_000
    free_buf(c.addr)
    assert_true(waited_ms < 2000, String("the stop waited ", waited_ms, " ms for a stream whose client left"))


def test_http2_alone_on_a_listener() raises:
    # `h1` off: HTTP/2 by prior knowledge is served as ever, and what doesn't open
    # with its preface is closed without an answer (an HTTP/1.1 request, and the
    # line h2spec sends for an invalid preface, which reads as one).
    var server = start_server(h1=False)
    var c = Client()
    c.request(1, "GET", "/info?x=1")
    var resp = run(server.port(), c.addr)
    var goaway = 0
    var r = parse(resp, 1, goaway)
    assert_equal(r.status, "200")
    assert_equal(r.body, "GET /info?x=1 example.test h2=True")
    free_buf(c.addr)
    free_buf(resp)
    for text_ in ["GET /info HTTP/1.1\r\nHost: h1.test\r\n\r\n", "INVALID CONNECTION PREFACE\r\n\r\n", "PRI * HTTP/1.1\r\n\r\n"]:
        var req = new_buf()
        BufPtr(unsafe_from_address=req)[].append(Int(text_.unsafe_ptr()), text_.byte_length())
        var closed = run(server.port(), req, goaway=False)
        assert_equal(buf_len(closed), 0, text_)
        free_buf(req)
        free_buf(closed)
    server.stop()
    _ = server.join()
    # Neither protocol is no listener.
    var config = ServerConfig.default()
    config.h1 = False
    config.h2 = False
    var refused = False
    try:
        var none = HttpServer.start(Router(), "127.0.0.1", 0, workers=1, config=config)
        none.stop()
        _ = none.join()
    except e:
        refused = True
    assert_true(refused)


def test_h1_on_an_h2_server() raises:
    var server = start_server()
    var req = new_buf()
    var r = "GET /info HTTP/1.1\r\nHost: h1.test\r\nConnection: close\r\n\r\n"
    BufPtr(unsafe_from_address=req)[].append(Int(r.unsafe_ptr()), r.byte_length())
    var resp = run(server.port(), req, goaway=False)
    server.stop()
    _ = server.join()
    var s = text(buf_ptr(resp), buf_len(resp))
    assert_true(s.startswith("HTTP/1.1 200 OK\r\n"), s)
    assert_true(s.endswith("GET /info h1.test h2=False"), s)
    free_buf(req)
    free_buf(resp)


comptime ServerPtr = Pointer[HttpServer, MutUntrackedOrigin]


@no_inline
def heap_server() raises -> Int:
    var server = start_server()
    var mem = alloc(Layout[HttpServer].single())
    mem.unsafe_ptr().unsafe_write(server^)
    return Int(mem^.unsafe_leak())


@no_inline
def server_port(addr: Int) -> Int:
    return ServerPtr(unsafe_from_address=addr)[].port()


@no_inline
def server_stop(addr: Int):
    ServerPtr(unsafe_from_address=addr)[].stop()


@no_inline
def server_free(addr: Int) -> Int:
    var p = ServerPtr(unsafe_from_address=addr)
    p[].stop()  # (again: the client may not have got that far)
    var failures = p[].join()
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[HttpServer].single()))
    return failures


__async def stop_while_streaming(server: Int, req: Int) -> Int:
    """Start an endless stream; once some of it has arrived, stop the
    server and read on until it closes the connection."""
    var c = __await connect("127.0.0.1", server_port(server), attempts=5)
    var out = new_buf()
    if not c.ok():
        return out
    _ = __await c.stream.write_all(buf_ptr(req), buf_len(req))
    var deadline = now_ns() + 3_000_000_000
    var stopped = False
    while True:
        if not stopped and buf_len(out) >= 200:
            server_stop(server)
            stopped = True
        var w = buf_room(out, 16384)
        var r = __await c.stream.read_until(w, buf_writable(out), deadline)
        if not r.ok() or r.n == 0:
            break
        buf_commit(out, r.n)
    c.stream.close()
    return out


def test_stop_with_a_stream_running() raises:
    # Server shutdown cancels the connection: GOAWAY(NO_ERROR), the producer
    # is cancelled and collected, the connection closes, and join returns.
    var server = heap_server()
    var c = Client()
    c.request(1, "GET", "/endless")
    var rt = Runtime()
    var resp = rt.block_on(stop_while_streaming(server, c.addr))
    assert_equal(server_free(server), 0)
    var goaway = -1
    var r = parse(resp, 1, goaway)
    assert_true(r.body.startswith("data;data;"), r.body)
    assert_equal(goaway, 0)
    free_buf(c.addr)
    free_buf(resp)


def test_h2c_async_handlers() raises:
    var server = start_server()
    var c = Client()
    c.request(1, "GET", "/a/later")
    c.request(3, "GET", "/a/parts")
    c.request(5, "POST", "/a/echo", "posted body")
    c.request(7, "GET", "/a/fail")
    c.request(9, "GET", "/")
    var resp = run(server.port(), c.addr)
    server.stop()
    _ = server.join()
    var goaway = 0
    var s1 = parse(resp, 1, goaway)
    assert_equal(s1.status, "200")
    assert_equal(s1.body, "later /a/later")
    assert_true("content-length: 14\n" in s1.fields, s1.fields)
    var s3 = parse(resp, 3, goaway)
    assert_equal(s3.body, "p0;p1;p2;")
    assert_true(s3.ended and "content-length" not in s3.fields, s3.fields)
    var s5 = parse(resp, 5, goaway)
    assert_equal(s5.body, "all:posted body")
    var s7 = parse(resp, 7, goaway)
    assert_equal(s7.status, "500")
    var s9 = parse(resp, 9, goaway)
    assert_equal(s9.body, "Hello")
    free_buf(c.addr)
    free_buf(resp)


def test_h2c_websocket() raises:
    # RFC 8441: the SETTINGS offer the extended CONNECT; one with :protocol
    # websocket reaches a GET route as a GET, is answered 200 (no length,
    # the stream open), and carries the WebSocket's frames in DATA both
    # ways; the client's close (with its END_STREAM) is echoed and ends the
    # stream. A route that doesn't take WebSockets, and another protocol,
    # get a 501.
    var server = start_server()
    var c = Client()
    c.connect(1, "/a/ws")
    c.connect(3, "/")
    c.connect(5, "/a/ws", "connect-udp")
    var second = new_buf()
    ws_data(second, 1, 1, "hello")
    ws_close(second, 1, 1000, end=True)
    var rt = Runtime()
    var resp = rt.block_on(h2_exchange_later(server.port(), c.addr, second, 100))
    server.stop()
    _ = server.join()
    assert_equal(server_setting(resp, 8), 1)  # SETTINGS_ENABLE_CONNECT_PROTOCOL
    var goaway = 0
    var r = parse(resp, 1, goaway)
    assert_equal(r.status, "200")
    assert_true("content-length" not in r.fields, r.fields)
    var want = "echo hello GET True"
    assert_equal(len(r.raw), 2 + want.byte_length() + 4, r.body)
    assert_true(Int(r.raw[0]) == 0x81 and Int(r.raw[1]) == want.byte_length())  # text, unmasked
    var got = String()
    for i in range(want.byte_length()):
        got += chr(Int(r.raw[2 + i]))
    assert_equal(got, want)
    var k = 2 + want.byte_length()
    assert_true(Int(r.raw[k]) == 0x88 and Int(r.raw[k + 1]) == 2 and Int(r.raw[k + 2]) == 0x03 and Int(r.raw[k + 3]) == 0xE8)
    assert_true(r.ended and r.reset == -1)
    assert_equal(parse(resp, 3, goaway).status, "501")
    assert_equal(parse(resp, 5, goaway).status, "501")
    free_buf(c.addr)
    free_buf(second)
    free_buf(resp)


def test_h2c_websocket_message_past_the_window_then_quiet() raises:
    # A WebSocket's message larger than the client's window (70,000 bytes
    # against 65,535): the window stops it on its way, the client opens the
    # window and gets the rest, and then neither side says anything for
    # twice the write timeout. The client took all there was: the stream is
    # not reset for the quiet, and the next message is answered.
    var config = ServerConfig.default()
    config.h2 = True
    config.write_timeout_ms = 300
    var app = Router()
    app.get[ws_echo]("/a/ws")
    app.fallback(handler)
    var server = HttpServer.start(app^, "127.0.0.1", 0, workers=1, config=config)
    var c = Client()
    c.connect(1, "/a/ws")
    var big = new_buf()
    ws_data(big, 1, 1, "big")
    var opened = new_buf()
    var b = BufPtr(unsafe_from_address=opened)
    append_frame_header(b[], 4, WINDOW_UPDATE, 0, 0)
    append_u32(b[], 70000)
    append_frame_header(b[], 4, WINDOW_UPDATE, 0, 1)
    append_u32(b[], 70000)
    var last = new_buf()
    ws_data(last, 1, 1, "after")
    ws_close(last, 1, 1000, end=True)
    var steps = List[Int]()
    for v in [c.addr, 50, big, 50, opened, 600, last, 0]:
        steps.append(v)
    var rt = Runtime()
    var resp = rt.block_on(h2_exchange_steps(server.port(), steps))
    server.stop()
    _ = server.join()
    var goaway = 0
    var r = parse(resp, 1, goaway)
    assert_equal(r.status, "200")
    assert_equal(r.reset, -1)
    var want = "echo after GET True"
    assert_equal(len(r.raw), 10 + 70000 + 2 + want.byte_length() + 4)
    assert_true(Int(r.raw[0]) == 0x81 and Int(r.raw[1]) == 127)  # text, a 64-bit length
    var k = 10 + 70000
    assert_true(Int(r.raw[k]) == 0x81 and Int(r.raw[k + 1]) == want.byte_length())
    var got = String()
    for i in range(want.byte_length()):
        got += chr(Int(r.raw[k + 2 + i]))
    assert_equal(got, want)
    assert_true(r.ended)
    free_buf(c.addr)
    free_buf(big)
    free_buf(opened)
    free_buf(last)
    free_buf(resp)


@no_inline
def server_shutdown(addr: Int, grace_ms: Int):
    ServerPtr(unsafe_from_address=addr)[].shutdown(grace_ms)


__async def shutdown_while_answering(server: Int, req: Int) -> Int:
    """Send the requests, start a graceful shutdown, and read until the
    server closes the connection."""
    var c = __await connect("127.0.0.1", server_port(server), attempts=5)
    var out = new_buf()
    if not c.ok():
        return out
    _ = __await c.stream.write_all(buf_ptr(req), buf_len(req))
    _ = __await sleep_ms(50)  # the request is in its handler
    server_shutdown(server, 2000)
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(out, 16384)
        var r = __await c.stream.read_until(w, buf_writable(out), deadline)
        if not r.ok() or r.n == 0:
            break
        buf_commit(out, r.n)
    c.stream.close()
    return out


def test_graceful_shutdown_h2() raises:
    # A GOAWAY(NO_ERROR), then the stream in progress still completes.
    var server = heap_server()
    var c = Client()
    c.request(1, "GET", "/a/sleepy")
    var rt = Runtime()
    var resp = rt.block_on(shutdown_while_answering(server, c.addr))
    assert_equal(server_free(server), 0)
    var goaway = -1
    var r = parse(resp, 1, goaway)
    assert_equal(goaway, 0)
    assert_equal(r.status, "200")
    assert_equal(r.body, "slept")
    assert_true(r.ended)
    free_buf(c.addr)
    free_buf(resp)


comptime STATIC_ROOT = "/tmp/mojo-http-h2-static-test"
comptime BIG = 300_000


def big_byte(i: Int) -> UInt8:
    """Letters, so `text` (a character per byte) reads the body exactly."""
    return UInt8(65 + (i * 7 + i // 256) % 26)


def static_setup() raises:
    static_teardown()
    makedirs(STATIC_ROOT)
    var big = List[UInt8](capacity=BIG)
    for i in range(BIG):
        big.append(big_byte(i))
    with open(STATIC_ROOT + "/big.bin", "w") as f:
        f.write_bytes(Span(big))
    with open(STATIC_ROOT + "/small.txt", "w") as f:
        f.write("small file")
    with open(STATIC_ROOT + "/small.txt.gz", "w") as f:
        f.write("gzip twin")


def static_teardown():
    for p in [STATIC_ROOT + "/big.bin", STATIC_ROOT + "/small.txt", STATIC_ROOT + "/small.txt.gz"]:
        try:
            remove(p)
        except:
            pass
    try:
        rmdir(STATIC_ROOT)
    except:
        pass


def append_u32(mut b: ByteBuf, v: Int):
    b.append_byte(UInt8((v >> 24) & 0xFF))
    b.append_byte(UInt8((v >> 16) & 0xFF))
    b.append_byte(UInt8((v >> 8) & 0xFF))
    b.append_byte(UInt8(v & 0xFF))


def open_fds() raises -> Int:
    """The descriptors this process has open."""
    comptime if CompilationTarget.is_macos():
        return len(listdir("/dev/fd"))
    return len(listdir("/proc/self/fd"))


def h2c_static_files(cache_file_max: Int) raises:
    """`Static` over HTTP/2, the body copied from the worker's cache by the
    connection (`Response.send_shared`) or read from the file
    (`Response.send_file`): three streams of a file several frames long,
    beside a small file, its gzip twin and a HEAD, each byte for byte, and
    one reset while its file is going out. Every descriptor the streams
    took is closed by the end."""
    static_setup()
    var fds = open_fds()
    var config = ServerConfig.default()
    config.h2 = True
    var site = Static(Router(), STATIC_ROOT, precompressed=True, cache_file_max=cache_file_max)
    var server = HttpServer.start(site^, "127.0.0.1", 0, workers=1, config=config)
    var c = Client()
    # Windows wide enough for the whole of every body: this client never
    # sends WINDOW_UPDATE.
    var b = BufPtr(unsafe_from_address=c.addr)
    append_frame_header(b[], 6, SETTINGS, 0, 0)
    b[].append_byte(0)
    b[].append_byte(UInt8(SETTINGS_INITIAL_WINDOW_SIZE))
    append_u32(b[], 1 << 24)
    append_frame_header(b[], 4, WINDOW_UPDATE, 0, 0)
    append_u32(b[], 1 << 24)
    c.request(1, "GET", "/big.bin")
    c.request(3, "GET", "/big.bin")
    c.request(5, "GET", "/small.txt")
    c.request(7, "GET", "/big.bin")
    c.request(9, "HEAD", "/big.bin")
    c.request(11, "GET", "/big.bin")
    append_frame_header(b[], 4, RST_STREAM, 0, 11)
    append_u32(b[], 8)  # CANCEL
    c.request(13, "GET", "/small.txt", accept_encoding="br;q=1, gzip;q=0.8")
    var resp = run(server.port(), c.addr, 10000)
    server.stop()
    _ = server.join()
    static_teardown()
    assert_equal(open_fds(), fds, "descriptors left open")
    var expected = String(capacity_bytes=BIG)
    for i in range(BIG):
        expected += chr(Int(big_byte(i)))
    var goaway = 0
    for sid in [1, 3, 7]:
        var r = parse(resp, sid, goaway)
        assert_equal(r.status, "200", String("stream ", sid))
        assert_true("content-length: 300000\n" in r.fields, r.fields)
        assert_true(r.ended and r.reset == -1, String("stream ", sid))
        assert_true(r.body == expected, String("stream ", sid, ": ", r.body.byte_length(), " bytes"))
    var small = parse(resp, 5, goaway)
    assert_equal(small.status, "200")
    assert_equal(small.body, "small file")
    var head = parse(resp, 9, goaway)
    assert_equal(head.status, "200")
    assert_true("content-length: 300000\n" in head.fields, head.fields)
    assert_equal(head.body, "")
    assert_true(head.ended)
    var twin = parse(resp, 13, goaway)
    assert_equal(twin.status, "200")
    assert_equal(twin.body, "gzip twin")
    assert_true("content-encoding: gzip\n" in twin.fields, twin.fields)
    assert_true("content-type: text/plain; charset=utf-8\n" in twin.fields, twin.fields)
    assert_true("vary: Accept-Encoding\n" in twin.fields, twin.fields)
    free_buf(c.addr)
    free_buf(resp)


def test_h2c_static_files() raises:
    h2c_static_files(DEFAULT_CACHE_FILE_MAX)


def test_h2c_static_files_from_disk() raises:
    h2c_static_files(1000)


def json_text() -> String:
    var s = String("[")
    for i in range(80):
        if i > 0:
            s += ","
        s += String("{\"id\":", i, ",\"kind\":\"widget\",\"in_stock\":true}")
    return s + "]"


def json_handler(req: Request, res: Response):
    res.header("Content-Type", "application/json")
    res.text(json_text())


def buf_text(b: ByteBuf) -> String:
    """By reference, so `b` lives while it's read (runtime finding R3)."""
    return text(b.read_ptr(), b.readable())


def decoded(raw: List[UInt8]) -> String:
    var g = Gzip()
    var out = ByteBuf(256)
    if g.decompress(Int(raw.unsafe_ptr()), len(raw), out, 1 << 24) != INFLATE_OK:
        return "REFUSED"
    return buf_text(out)


__async def json_stream(req: Request, res: Response) -> Int:
    res.header("Content-Type", "application/x-ndjson")
    var i = 0  # no `for` around an await (docs/ASYNC-ENVELOPE.md)
    while i < 3:
        if __await res.send(String("{\"tick\":", i, ",\"words\":\"over and over and over\"}\n")) != 0:
            return 1
        i += 1
    return 0


def stream_text() -> String:
    var s = String()
    for i in range(3):
        s += String("{\"tick\":", i, ",\"words\":\"over and over and over\"}\n")
    return s^


def test_h2c_compressed() raises:
    """`Compress` over HTTP/2: the coded body in DATA, content-encoding and
    vary in HEADERS, content-length the coded size; without
    accept-encoding, the body as it is."""
    var config = ServerConfig.default()
    config.h2 = True
    var r = Router()
    r.get("/json", json_handler)
    r.get[json_stream]("/stream")
    var server = HttpServer.start(Compress(r^), "127.0.0.1", 0, workers=1, config=config)
    var c = Client()
    c.request(1, "GET", "/json", accept_encoding="gzip, br")
    c.request(3, "GET", "/json")
    c.request(5, "GET", "/stream", accept_encoding="gzip")
    var resp = run(server.port(), c.addr)
    server.stop()
    _ = server.join()
    var goaway = 0
    var coded = parse(resp, 1, goaway)
    assert_equal(coded.status, "200")
    assert_true("content-encoding: gzip\n" in coded.fields, coded.fields)
    assert_true("vary: Accept-Encoding\n" in coded.fields, coded.fields)
    assert_true(String("content-length: ", len(coded.raw), "\n") in coded.fields, coded.fields)
    assert_equal(decoded(coded.raw), json_text())
    var plain = parse(resp, 3, goaway)
    assert_true("content-encoding" not in plain.fields, plain.fields)
    assert_equal(plain.body, json_text())
    # An async handler's sends, coded as they went: DATA frames that
    # together are one gzip member.
    var streamed = parse(resp, 5, goaway)
    assert_true("content-encoding: gzip\n" in streamed.fields, streamed.fields)
    assert_true("content-length" not in streamed.fields, streamed.fields)
    assert_true(streamed.ended)
    assert_equal(decoded(streamed.raw), stream_text())
    free_buf(c.addr)
    free_buf(resp)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
