# WebSockets (`mojo_http/http/websocket.mojo`): the handshake's helpers
# against published vectors, and a few sessions over raw TCP in the
# style of test_static.mojo. The client sends its frames right behind the
# handshake and reads until the server closes. The deeper conformance checks
# are tests/ws/ws_check.py (`pixi run ws-check`).

from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.time import monotonic

from mojo_http.http import WS_TEXT, HttpServer, Request, Response, Router
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.websocket import _unmask, accept_value, base64, close_code_ok, has_token, sha1
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns


def hex(b: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for i in range(len(b)):
        out += digits[byte = Int(b[i]) >> 4]
        out += digits[byte = Int(b[i]) & 15]
    return out


def sha1_hex(s: StringSpan) -> String:
    return hex(sha1(Int(s.unsafe_ptr()), s.byte_length()))


def b64(s: StringSpan) -> String:
    return base64(Int(s.unsafe_ptr()), s.byte_length())


def test_sha1_vectors() raises:
    # FIPS 180-2, appendix A (one block, two blocks), and the empty message.
    assert_equal(sha1_hex(""), "da39a3ee5e6b4b0d3255bfef95601890afd80709")
    assert_equal(sha1_hex("abc"), "a9993e364706816aba3e25717850c26c9cd0d89d")
    assert_equal(
        sha1_hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
        "84983e441c3bd26ebaae4aa1f95129e5e54670f1",
    )


def test_base64_vectors() raises:
    # RFC 4648, section 10.
    assert_equal(b64(""), "")
    assert_equal(b64("f"), "Zg==")
    assert_equal(b64("fo"), "Zm8=")
    assert_equal(b64("foo"), "Zm9v")
    assert_equal(b64("foob"), "Zm9vYg==")
    assert_equal(b64("fooba"), "Zm9vYmE=")
    assert_equal(b64("foobar"), "Zm9vYmFy")


def test_accept_value() raises:
    # RFC 6455, section 1.3.
    assert_equal(accept_value("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")


def test_tokens_and_codes() raises:
    assert_true(has_token("keep-alive, Upgrade", "upgrade"))
    assert_true(has_token("\tUpgrade ", "upgrade"))
    assert_true(has_token("a,,upgrade", "upgrade"))
    assert_false(has_token("upgrade-insecure", "upgrade"))
    assert_false(has_token("", "upgrade"))
    for code in [1000, 1001, 1003, 1007, 1011, 1014, 3000, 4999]:
        assert_true(close_code_ok(code), String(code))
    for code in [0, 999, 1004, 1005, 1006, 1015, 2999, 5000]:
        assert_false(close_code_ok(code), String(code))


def test_unmask_matches_bytewise() raises:
    # Every length to 40 and every phase, at odd addresses too, against the
    # byte-by-byte definition (RFC 6455, 5.3).
    var mask = 0x9C2B7E15
    for n in range(41):
        for phase in range(4):
            for off in range(3):
                var data = List[UInt8]()
                for i in range(n + off):
                    data.append(UInt8((i * 37 + 11) & 0xFF))
                var want = data.copy()
                for i in range(n):
                    want[off + i] ^= UInt8((mask >> (8 * ((phase + i) & 3))) & 0xFF)
                _unmask(Int(data.unsafe_ptr()) + off, n, mask, phase)
                for i in range(n + off):
                    assert_equal(Int(data[i]), Int(want[i]), String("n=", n, " phase=", phase, " off=", off, " i=", i))


# ------------------------------------------------------------ the server


__async def echo(req: Request, res: Response) -> Int:
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    while True:
        var kind = __await ws.receive()
        if kind < 0:
            return 0
        if kind == WS_TEXT:
            if __await ws.send_text(ws.message()) != 0:
                return 0
        elif __await ws.send_binary(ws.message_bytes()) != 0:
            return 0


__async def report(req: Request, res: Response) -> Int:
    """Decides before accepting (`check`, `offered`: the last subprotocol
    offered), then reads to the end and writes `end_code()` to the Int at
    the query's address."""
    var ws = res.websocket()
    if ws.check() != 0:
        return 0  # its 400 or 426 goes out
    var names = List[UInt8]()
    var lens = List[Int]()
    ws.offered(names, lens)
    var proto = String()
    if len(lens) > 0:
        var at = len(names) - lens[len(lens) - 1]
        for i in range(at, len(names)):
            proto += chr(Int(names[i]))
    if __await ws.accept(proto) != 0:
        return 1
    while True:
        if __await ws.receive() < 0:
            break
    var cell = 0
    for b in req.query().as_bytes()[5:]:  # cell=ADDR
        cell = cell * 10 + Int(b) - 48
    Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)[] = ws.end_code()
    return 0


comptime GREETING_TAIL = ", a greeting longer than twenty-three bytes"


__async def greet(req: Request, res: Response) -> Int:
    """Sends a temporary String (heap-held, past 23 bytes) as its first
    message: `send_text` takes its bytes when called, before the temporary
    goes (runtime finding R3; ASAN checks it)."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    if __await ws.send_text(String("welcome", GREETING_TAIL)) != 0:
        return 0
    while True:
        if __await ws.receive() < 0:
            return 0


def start() raises -> HttpServer:
    var r = Router()
    r.get[echo]("/ws")
    r.get[greet]("/greet")
    r.get[report]("/report")
    return HttpServer.start(r^, "127.0.0.1", 0, workers=1)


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
def take_bytes(addr: Int) -> List[UInt8]:
    var p = BufPtr(unsafe_from_address=addr)
    var out = List[UInt8](capacity=p[].readable())
    var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p[].read_ptr())
    for i in range(p[].readable()):
        out.append(q[unsafe_offset=i])
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return out^


__async def exchange(port: Int, p: Int, n: Int) -> List[UInt8]:
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return List[UInt8]()
    _ = __await c.stream.write_all(p, n)
    var buf = alloc_buf()
    var deadline = now_ns() + 5_000_000_000
    while True:
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_bytes(buf)
        buf_commit(buf, r.n)


comptime HANDSHAKE = "GET /ws HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"


def session(port: Int, frames: List[UInt8], path: StringSpan = "/ws") -> Tuple[String, List[UInt8]]:
    """Send the handshake (for `path`) and `frames`; the 101 head and the
    frames back."""
    var req = List[UInt8]()
    var hs = String(HANDSHAKE).replace("GET /ws ", String("GET ", path, " "))
    for b in hs.as_bytes():
        req.append(b)
    for i in range(len(frames)):
        req.append(frames[i])
    var rt = Runtime()
    var raw = rt.block_on(exchange(port, Int(req.unsafe_ptr()), len(req)))
    _ = req^
    var end = -1
    for i in range(len(raw) - 3):
        if raw[i] == 13 and raw[i + 1] == 10 and raw[i + 2] == 13 and raw[i + 3] == 10:
            end = i + 4
            break
    if end < 0:
        return (String(unsafe_from_utf8=Span(raw)), List[UInt8]())
    var rest = List[UInt8]()
    for i in range(end, len(raw)):
        rest.append(raw[i])
    return (String(unsafe_from_utf8=Span(raw)[0:end]), rest^)


def raw_session(port: Int, head: String, frames: List[UInt8]) -> String:
    """Send `head` and `frames`; everything back, as text up to the frames."""
    var req = List[UInt8]()
    for b in head.as_bytes():
        req.append(b)
    for i in range(len(frames)):
        req.append(frames[i])
    var rt = Runtime()
    var raw = rt.block_on(exchange(port, Int(req.unsafe_ptr()), len(req)))
    _ = req^
    var text = String()
    for i in range(len(raw)):
        if raw[i] >= 128:
            break
        text += chr(Int(raw[i]))
    return text


def bytes_of(xs: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(xs)):
        out.append(UInt8(xs[i]))
    return out^


def test_echo_and_close() raises:
    var server = start()
    # RFC 6455, 5.7: a masked "Hello"; then a masked close with 1000.
    var frames = bytes_of([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58, 0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12])
    var r = session(server.port(), frames)
    server.stop()
    _ = server.join()
    assert_true(r[0].startswith("HTTP/1.1 101 Switching Protocols\r\n"), r[0])
    assert_true(r[0].find("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != -1, r[0])
    var want = bytes_of([0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x88, 0x02, 0x03, 0xE8])
    assert_equal(len(r[1]), len(want))
    for i in range(len(want)):
        assert_equal(Int(r[1][i]), Int(want[i]), String("byte ", i))


def test_send_takes_a_temporary() raises:
    var server = start()
    var close = bytes_of([0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12])
    var r = session(server.port(), close, path="/greet")
    server.stop()
    _ = server.join()
    var want = String("welcome", GREETING_TAIL)
    assert_true(len(r[1]) >= 2 + want.byte_length(), String(len(r[1])))
    assert_equal(Int(r[1][0]), 0x81)
    assert_equal(Int(r[1][1]), want.byte_length())
    var got = String()
    for i in range(want.byte_length()):
        got += chr(Int(r[1][2 + i]))
    assert_equal(got, want)


def test_unmasked_frame_fails_1002() raises:
    var server = start()
    var r = session(server.port(), bytes_of([0x81, 0x02, 0x68, 0x69]))
    server.stop()
    _ = server.join()
    assert_true(r[0].startswith("HTTP/1.1 101 "), r[0])
    var want = bytes_of([0x88, 0x02, 0x03, 0xEA])  # close, 1002
    assert_equal(len(r[1]), len(want))
    for i in range(len(want)):
        assert_equal(Int(r[1][i]), Int(want[i]), String("byte ", i))


def test_plain_get_is_400() raises:
    var server = start()
    var req = String("GET /ws HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var rt = Runtime()
    var raw = rt.block_on(exchange(server.port(), Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    server.stop()
    _ = server.join()
    var text = String(unsafe_from_utf8=Span(raw))
    assert_true(text.startswith("HTTP/1.1 400 Bad Request\r\n"), text)


def test_check_offered_and_end_code() raises:
    var server = start()
    var p = server.port()
    var cell = List[Int](length=1, fill=-1)
    var addr = Int(cell.unsafe_ptr())
    var head = String(
        "GET /report?cell=", addr, " HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n",
    )
    var codes = List[Int]()
    # The peer's close, 4000; an unmasked frame (the core closes with 1002);
    # the connection ending without a close (1006).
    var frames = [bytes_of([0x88, 0x82, 0, 0, 0, 0, 0x0F, 0xA0]), bytes_of([0x81, 0x01, 0x68]), List[UInt8]()]
    var accepted = String()
    for k in range(len(frames)):
        cell[0] = -1
        var got = raw_session(p, head + "Sec-WebSocket-Protocol: a, b\r\n\r\n", frames[k])
        if k == 0:
            accepted = got
        var deadline = monotonic() + 2_000_000_000
        while cell[0] == -1 and monotonic() < deadline:
            pass
        codes.append(cell[0])
    var bad = raw_session(p, String("GET /report?cell=0 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"), List[UInt8]())
    var old = raw_session(
        p,
        String(
            "GET /report?cell=0 HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n",
        ),
        List[UInt8](),
    )
    server.stop()
    _ = server.join()
    _ = cell^
    assert_true(accepted.find("Sec-WebSocket-Protocol: b\r\n") != -1, accepted)  # the last offered
    assert_equal(codes[0], 4000)
    assert_equal(codes[1], 1002)
    assert_equal(codes[2], 1006)
    assert_true(bad.startswith("HTTP/1.1 400 "), bad)  # check() refused it, nothing sent before
    assert_true(old.startswith("HTTP/1.1 426 ") and old.find("Sec-WebSocket-Version: 13\r\n") != -1, old)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
