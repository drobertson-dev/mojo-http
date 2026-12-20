# WebSockets (`mojo_http/http/websocket.mojo`): the handshake's helpers
# against published vectors, and a few sessions over raw TCP in the
# style of test_static.mojo. The client sends its frames right behind the
# handshake and reads until the server closes. The deeper conformance checks
# are tests/ws/ws_check.py (`pixi run ws-check`).

from std.memory import alloc, dealloc, Layout
from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.time import monotonic

from mojo_http.http import WS_TEXT, HttpServer, Request, Response, Router, ServerConfig
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.websocket import (
    DeflateOffer,
    _PONG_MAX,
    _unmask,
    _ws,
    accept_value,
    base64,
    close_code_ok,
    deflate_offer,
    has_token,
    sha1,
)
from mojo_http.http.server import _conn, _live
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, spawn, yield_now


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
    # Independent SHA-1 and base64 vectors with zero, high and ascending nonce bytes.
    assert_equal(accept_value("AAAAAAAAAAAAAAAAAAAAAA=="), "ICX+Yqv66kxgM0FcWaLWlFLwTAI=")
    assert_equal(accept_value("/////////////////////w=="), "XXpj4jYzLM2yUE0C7TIgMwTQh2g=")
    assert_equal(accept_value("AAECAwQFBgcICQoLDA0ODw=="), "Bz3qJYTGdOe8gUSpLosEdiLKDrk=")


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


def offer_of(value: StringSpan, mut o: DeflateOffer) -> Bool:
    o = DeflateOffer.none()
    return deflate_offer(Int(value.unsafe_ptr()), value.byte_length(), o)


def test_deflate_offers() raises:
    """permessage-deflate offers (RFC 7692, 7.1): the first the server can
    take, and the ones it must decline."""
    var o = DeflateOffer.none()
    assert_true(offer_of("permessage-deflate", o))
    assert_false(o.server_no_context_takeover or o.client_no_context_takeover)
    assert_equal(o.server_max_window_bits, 0)
    assert_equal(o.client_max_window_bits, -1)
    assert_true(offer_of("permessage-deflate; client_max_window_bits", o))
    assert_equal(o.client_max_window_bits, 0)
    assert_true(offer_of("permessage-deflate ; server_max_window_bits=10 ;client_no_context_takeover", o))
    assert_equal(o.server_max_window_bits, 10)
    assert_true(o.client_no_context_takeover and not o.server_no_context_takeover)
    assert_true(offer_of("permessage-deflate;server_no_context_takeover", o))
    assert_true(o.server_no_context_takeover)
    assert_true(offer_of('permessage-deflate; client_max_window_bits="12"', o))  # a quoted-string value
    assert_equal(o.client_max_window_bits, 12)
    assert_true(offer_of('permessage-deflate; server_max_window_bits="1\\5"', o))  # with an escape
    assert_equal(o.server_max_window_bits, 15)
    # Other extensions are passed over, and a declined offer falls back to
    # the next (7.1.3's pattern).
    assert_true(offer_of("x-webkit-deflate-frame, permessage-deflate; server_max_window_bits=9", o))
    assert_equal(o.server_max_window_bits, 9)
    assert_true(offer_of("permessage-deflate; server_max_window_bits=16, permessage-deflate; client_no_context_takeover", o))
    assert_equal(o.server_max_window_bits, 0)
    assert_true(o.client_no_context_takeover)
    # A comma inside a quoted-string doesn't separate elements.
    assert_true(offer_of('foo; bar="a, b", permessage-deflate', o))
    assert_false(offer_of('foo; bar="a, permessage-deflate"', o))
    # Declined: a missing or invalid value, a value where none belongs, a
    # repeat, an unknown parameter, a malformed element, another case.
    var declined = [
        "permessage-deflate; server_max_window_bits",
        "permessage-deflate; server_max_window_bits=7",
        "permessage-deflate; server_max_window_bits=08",
        "permessage-deflate; server_max_window_bits=015",
        "permessage-deflate; client_max_window_bits=16",
        "permessage-deflate; client_max_window_bits=",
        'permessage-deflate; client_max_window_bits="12',
        "permessage-deflate; server_no_context_takeover=1",
        "permessage-deflate; client_no_context_takeover; client_no_context_takeover",
        "permessage-deflate; server_max_window_bits=10; server_max_window_bits=11",
        "permessage-deflate; foo",
        "permessage-deflate;",
        "permessage-deflate x",
        "Permessage-Deflate",
        "deflate-frame",
        "",
    ]
    for v in declined:
        assert_false(offer_of(v, o), v)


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


__async def as_text(req: Request, res: Response) -> Int:
    """Read both text and binary messages through the text view."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    while __await ws.receive() >= 0:
        if __await ws.send_text(ws.message()) != 0:
            break
    return 0


def test_text_view_follows_each_message() raises:
    var router = Router()
    router.get[as_text]("/ws")
    var server = HttpServer.start(router^, "127.0.0.1", 0, workers=1)
    # Text A, binary ff, binary B, a two-frame é, binary ff and close.
    # Every frame here has mask 01 02 03 04.
    var frames = bytes_of([
        0x81, 0x81, 1, 2, 3, 4, 0x40,
        0x82, 0x81, 1, 2, 3, 4, 0xFE,
        0x82, 0x81, 1, 2, 3, 4, 0x43,
        0x01, 0x81, 1, 2, 3, 4, 0xC2,
        0x80, 0x81, 1, 2, 3, 4, 0xA8,
        0x82, 0x81, 1, 2, 3, 4, 0xFE,
        0x88, 0x82, 1, 2, 3, 4, 0x02, 0xEA,
    ])
    var r = session(server.port(), frames)
    server.stop()
    _ = server.join()
    var want = bytes_of([
        0x81, 1, 0x41, 0x81, 0, 0x81, 1, 0x42,
        0x81, 2, 0xC3, 0xA9, 0x81, 0, 0x88, 2, 3, 0xE8,
    ])
    assert_equal(len(r[1]), len(want))
    for i in range(len(want)):
        assert_equal(Int(r[1][i]), Int(want[i]), String("byte ", i))


def test_echo_and_close() raises:
    var server = start()
    # RFC 6455, 5.7: a masked "Hello"; then a masked close with 1000.
    var frames = bytes_of([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58, 0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12])
    var r = session(server.port(), frames)
    server.stop()
    _ = server.join()
    assert_true(r[0].startswith("HTTP/1.1 101 Switching Protocols\r\n"), r[0])
    assert_true("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n" in r[0], r[0])
    var want = bytes_of([0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x88, 0x02, 0x03, 0xE8])
    assert_equal(len(r[1]), len(want))
    for i in range(len(want)):
        assert_equal(Int(r[1][i]), Int(want[i]), String("byte ", i))


comptime PING_FRAME = 131  # a masked ping of 125 bytes
comptime PINGS_PER_WRITE = 8192  # about a mebibyte
comptime PING_WRITES = 32


__async def ping_flood(port: Int, chunk: Int, tail: Int, tail_len: Int, path: String = "/ws") -> List[UInt8]:
    """The handshake (for `path`) and PING_WRITES chunks of pings, written
    without reading anything; then `tail`, and everything the server sent."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return List[UInt8]()
    var hs = String(HANDSHAKE).replace("GET /ws ", String("GET ", path, " "))
    _ = __await c.stream.write_all(Int(hs.unsafe_ptr()), hs.byte_length())
    _ = hs^  # alive until the bytes are sent
    for _ in range(PING_WRITES):
        if not (__await c.stream.write_all(chunk, PINGS_PER_WRITE * PING_FRAME)).ok():
            c.stream.close()
            return List[UInt8]()
    _ = __await c.stream.write_all(tail, tail_len)
    var buf = alloc_buf()
    var deadline = now_ns() + 20_000_000_000
    while True:
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_bytes(buf)
        buf_commit(buf, r.n)


def test_pings_unread_are_not_all_answered() raises:
    # A client that pings and doesn't read: once its socket is full, the
    # pongs would wait in the server, as many bytes as it cared to send.
    # Those go unanswered (RFC 6455, 5.5.3: a pong need only answer the
    # latest ping), so what comes back is what the two sockets held, far
    # less than was sent; and the message after the pings is still echoed.
    var server = start()
    var chunk = List[UInt8](capacity=PINGS_PER_WRITE * PING_FRAME)
    for _ in range(PINGS_PER_WRITE):
        chunk.append(0x89)
        chunk.append(0xFD)  # masked, 125 bytes
        for _ in range(4):
            chunk.append(0)  # a mask of zeros
        for _ in range(125):
            chunk.append(0x70)
    # A masked "Hello" and a masked close with 1000 (as test_echo_and_close).
    var tail = bytes_of([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58, 0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12])
    var rt = Runtime()
    var raw = rt.block_on(ping_flood(server.port(), Int(chunk.unsafe_ptr()), Int(tail.unsafe_ptr()), len(tail)))
    _ = chunk^
    _ = tail^
    server.stop()
    _ = server.join()
    var at = end_of_head(raw)
    assert_true(at > 0, "no 101")
    var pongs = 0
    var echoed = False
    var closed = False
    while at + 2 <= len(raw):
        var op = Int(raw[at])
        var n = Int(raw[at + 1])
        assert_true(n < 126, String("a frame of length code ", n))
        if op == 0x8A:
            pongs += 1
            assert_equal(n, 125)
        elif op == 0x81:
            assert_equal(n, 5)
            assert_false(closed)
            echoed = True
        else:
            assert_equal(op, 0x88)
            closed = True
        at += 2 + n
    assert_equal(at, len(raw))
    assert_true(echoed, "the message after the pings wasn't echoed")
    assert_true(closed, "no close")
    var pings = PINGS_PER_WRITE * PING_WRITES
    assert_true(pongs > 0, "no ping was answered")
    assert_true(pongs < pings // 2, String(pongs, " pongs for ", pings, " pings nobody read the answers to"))


@no_inline
def note_room(h: Int, g: Int, cell: Int):
    """Write the room the connection's output buffer has, as of now, to the
    Int at `cell`: it grows to hold the most ever queued, by doubling, and
    is not given back while the WebSocket is open."""
    var a = _live(h, g)
    if a != 0:
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)[] = _conn(a)[].stream_out.cap


__async def listens(req: Request, res: Response) -> Int:
    """Receives to the end and sends nothing: what it has queued is the
    core's own (pongs, and the close). Each message is where the test
    looks (`note_room`, to the Int at the query's address)."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    var cell = 0
    for b in req.query().as_bytes()[5:]:  # cell=ADDR
        cell = cell * 10 + Int(b) - 48
    while True:
        if __await ws.receive() < 0:
            return 0
        note_room(ws._h, ws._g, cell)


def test_pongs_nobody_reads_wait_in_bounded_room() raises:
    # The same pings to a handler that only receives, then a message, at
    # which the handler looks at the room its output buffer has grown to:
    # a pong is queued only while less than _PONG_MAX waits, and is at
    # most 127 bytes, so the buffer never needs twice _PONG_MAX, whatever
    # the sockets held. (Unbounded, it was every pong the sockets didn't
    # take: about 30 MB here.) And the client did get behind: more than
    # half of _PONG_MAX waited at once.
    var r = Router()
    r.get[listens]("/listens")
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var chunk = List[UInt8](capacity=PINGS_PER_WRITE * PING_FRAME)
    for _ in range(PINGS_PER_WRITE):
        chunk.append(0x89)
        chunk.append(0xFD)  # masked, 125 bytes
        for _ in range(4):
            chunk.append(0)  # a mask of zeros
        for _ in range(125):
            chunk.append(0x70)
    var tail = bytes_of([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58, 0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12])
    var seen = alloc(Layout[Int](length=1))
    seen.unsafe_ptr()[] = 0
    var rt = Runtime()
    var raw = rt.block_on(
        ping_flood(server.port(), Int(chunk.unsafe_ptr()), Int(tail.unsafe_ptr()), len(tail), String("/listens?cell=", Int(seen.unsafe_ptr())))
    )
    _ = chunk^
    _ = tail^
    server.stop()
    _ = server.join()
    var room_seen = seen.unsafe_ptr()[]
    dealloc(seen^)
    assert_true(end_of_head(raw) > 0, "no 101")
    assert_true(room_seen >= _PONG_MAX, String("room for ", room_seen, " bytes was all the output needed: the client never got behind"))
    assert_true(
        room_seen <= 2 * _PONG_MAX,
        String("room for ", room_seen, " bytes of pongs for a client that wasn't reading (at most ", 2 * _PONG_MAX, ")"),
    )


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
    assert_true("Sec-WebSocket-Protocol: b\r\n" in accepted, accepted)  # the last offered
    assert_equal(codes[0], 4000)
    assert_equal(codes[1], 1002)
    assert_equal(codes[2], 1006)
    assert_true(bad.startswith("HTTP/1.1 400 "), bad)  # check() refused it, nothing sent before
    assert_true(old.startswith("HTTP/1.1 426 ") and "Sec-WebSocket-Version: 13\r\n" in old, old)


def start_deflate(enabled: Bool) raises -> HttpServer:
    var r = Router()
    r.get[echo]("/ws")
    var config = ServerConfig.default()
    config.ws_deflate = enabled
    return HttpServer.start(r^, "127.0.0.1", 0, workers=1, config=config)


comptime OFFER = "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n\r\n"


def end_of_head(raw: List[UInt8]) -> Int:
    """Just past the head's blank line, or -1."""
    for i in range(len(raw) - 3):
        if raw[i] == 13 and raw[i + 1] == 10 and raw[i + 2] == 13 and raw[i + 3] == 10:
            return i + 4
    return -1


@no_inline
def deflate_session(port: Int, frames: List[UInt8]) -> List[UInt8]:
    var head = String(HANDSHAKE)
    head = String(head[byte = : head.byte_length() - 2]) + OFFER
    var req = List[UInt8]()
    for b in head.as_bytes():
        req.append(b)
    for i in range(len(frames)):
        req.append(frames[i])
    var rt = Runtime()
    var raw = rt.block_on(exchange(port, Int(req.unsafe_ptr()), len(req)))
    _ = req^
    return raw^


def test_permessage_deflate_session() raises:
    """With `ws_deflate`, the offer is answered and RFC 7692's compressed
    "Hello" (7.2.3.1, masked with a zero key) is echoed; five bytes don't
    get smaller compressed, so the echo goes as it is. Without it there's
    no answer, and RSV1 closes with 1002."""
    var hello = bytes_of([0xC1, 0x87, 0, 0, 0, 0, 0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00])
    var close = bytes_of([0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12])
    var frames = hello.copy()
    frames.extend(close.copy())
    var on = start_deflate(True)
    var raw = deflate_session(on.port(), frames)
    on.stop()
    _ = on.join()
    var off = start_deflate(False)
    var raw_off = deflate_session(off.port(), frames)
    off.stop()
    _ = off.join()
    var head_end = end_of_head(raw)
    assert_true(head_end > 0)
    var head = String(unsafe_from_utf8=Span(raw)[0:head_end])
    assert_true("Sec-WebSocket-Extensions: permessage-deflate; server_no_context_takeover\r\n" in head, head)
    var want = bytes_of([0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x88, 0x02, 0x03, 0xE8])
    var got = List[UInt8]()
    for i in range(head_end, len(raw)):
        got.append(raw[i])
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(Int(got[i]), Int(want[i]), String("byte ", i))
    var off_end = end_of_head(raw_off)
    assert_true(off_end > 0)
    var head_off = String(unsafe_from_utf8=Span(raw_off)[0:off_end])
    assert_true(head_off.startswith("HTTP/1.1 101 ") and "Sec-WebSocket-Extensions" not in head_off, head_off)
    var tail = List[UInt8]()
    for i in range(off_end, len(raw_off)):
        tail.append(raw_off[i])
    assert_equal(len(tail), 4)
    assert_equal(Int(tail[0]), 0x88)
    assert_equal((Int(tail[2]) << 8) | Int(tail[3]), 1002)


@no_inline
def note_held(h: Int, g: Int, cell: Int):
    """Append to the List[Int] at `cell`: the message's length, and how much
    room its buffer and the compressed payload's have."""
    var a = _live(h, g)
    if a == 0:
        return
    var w = _ws(_conn(a))
    ref out = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=cell)[]
    out.append(w[].msg.readable())
    out.append(w[].msg.cap)
    out.append(w[].zin.cap)


__async def held(req: Request, res: Response) -> Int:
    """Reads to the end, noting with each message what the WebSocket holds
    (`note_held`, to the list at the query's address)."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    var cell = 0
    for b in req.query().as_bytes()[5:]:  # cell=ADDR
        cell = cell * 10 + Int(b) - 48
    while True:
        if __await ws.receive() < 0:
            return 0
        note_held(ws._h, ws._g, cell)


comptime LARGE = 20000  # more than a WebSocket keeps room for between messages
comptime KEPT = 16 * 1024


def test_a_large_message_s_buffers_go_back() raises:
    # Four messages of 20,000 bytes, 5, 20,000 and 5, the first two
    # compressed. The room a large one took (and its compressed payload's)
    # isn't still held when the next one is there: an idle WebSocket would
    # hold its largest message for as long as it stayed.
    var frames = List[UInt8]()
    # Compressed: one stored block of LARGE bytes, then the 00 that the
    # sync flush leaves (RFC 7692, 7.2.1). 20,006 bytes of payload.
    frames.extend(bytes_of([0xC2, 0xFE, (LARGE + 6) >> 8, (LARGE + 6) & 0xFF, 0, 0, 0, 0]))
    frames.extend(bytes_of([0x00, LARGE & 0xFF, LARGE >> 8, (LARGE ^ 0xFFFF) & 0xFF, (LARGE ^ 0xFFFF) >> 8]))
    for _ in range(LARGE):
        frames.append(0x61)
    frames.append(0x00)
    # RFC 7692's compressed "Hello" (7.2.3.1).
    frames.extend(bytes_of([0xC1, 0x87, 0, 0, 0, 0, 0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]))
    # As they are: LARGE bytes of binary, and "Hello".
    frames.extend(bytes_of([0x82, 0xFE, LARGE >> 8, LARGE & 0xFF, 0, 0, 0, 0]))
    for _ in range(LARGE):
        frames.append(0x61)
    frames.extend(bytes_of([0x81, 0x85, 0, 0, 0, 0, 0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    frames.extend(bytes_of([0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12]))
    var seen = List[Int]()
    var r = Router()
    r.get[held]("/held")
    var config = ServerConfig.default()
    config.ws_deflate = True
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1, config=config)
    var head = String(HANDSHAKE).replace("GET /ws ", String("GET /held?cell=", Int(Pointer(to=seen)), " "))
    head = String(head[byte = : head.byte_length() - 2]) + OFFER
    var req = List[UInt8]()
    for b in head.as_bytes():
        req.append(b)
    req.extend(frames.copy())
    var rt = Runtime()
    var raw = rt.block_on(exchange(server.port(), Int(req.unsafe_ptr()), len(req)))
    _ = req^
    server.stop()
    _ = server.join()
    assert_true(end_of_head(raw) > 0, "no 101")
    assert_equal(len(seen), 12, "four messages")
    var lengths = [LARGE, 5, LARGE, 5]
    for i in range(4):
        assert_equal(seen[3 * i], lengths[i], String("message ", i, "'s length"))
        # The compressed payload has been decoded: its room is not needed.
        assert_true(seen[3 * i + 2] <= KEPT, String("with message ", i, ", ", seen[3 * i + 2], " bytes held for a compressed payload"))
    assert_true(seen[1] >= LARGE and seen[7] >= LARGE)
    assert_true(seen[4] <= KEPT, String(seen[4], " bytes held for a message of 5 after a compressed one of ", LARGE))
    assert_true(seen[10] <= KEPT, String(seen[10], " bytes held for a message of 5 after one of ", LARGE))


@no_inline
def turn_taken(cell: Int) -> Bool:
    """Count a turn of the other task in the Ints at `cell`; True once the
    handler has ended."""
    var c = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)
    c[unsafe_offset=1] += 1
    return c[unsafe_offset=2] != 0


@no_inline
def note_message(cell: Int, ended: Bool):
    """Count a message, and note how many turns the other task has had by
    then; or note that the handler has ended."""
    var c = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)
    if ended:
        c[unsafe_offset=2] = 1
    else:
        c[unsafe_offset=0] += 1
        c[unsafe_offset=3] = c[unsafe_offset=1]


__async def other_task(cell: Int) -> Int:
    """Another task on the handler's worker, ready whenever it is asked: it
    counts its turns until the handler has ended."""
    while True:
        if turn_taken(cell):
            return 0
        _ = __await yield_now()


__async def fed(req: Request, res: Response) -> Int:
    """Reads to the end beside `other_task`, awaiting each receive itself."""
    var cell = 0
    for b in req.query().as_bytes()[5:]:  # cell=ADDR
        cell = cell * 10 + Int(b) - 48
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    spawn(other_task(cell)).detach()
    while True:
        if __await ws.receive() < 0:
            note_message(cell, True)
            return 0
        note_message(cell, False)


comptime FED = 4096


def test_a_handler_fed_faster_than_it_reads_gives_way() raises:
    # 4,096 one-byte messages and a close arrive behind the handshake in one
    # piece, so every receive finds its message there and none has to wait.
    # Another task on the same worker still gets its turns while they are
    # read: an operation that finishes at once counts against the task's
    # budget of 128 a turn, like a read that finds its socket ready. Without
    # that the other task ran only after the last message, and so would
    # every other connection of a worker whose client keeps one fed.
    var frames = List[UInt8]()
    for _ in range(FED):
        frames.extend(bytes_of([0x82, 0x81, 0, 0, 0, 0, 0x61]))
    frames.extend(bytes_of([0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12]))
    var r = Router()
    r.get[fed]("/fed")
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    # Messages, the other task's turns, ended, turns by the last message.
    var cell = alloc(Layout[Int](length=4))
    for i in range(4):
        cell.unsafe_ptr()[unsafe_offset=i] = 0
    var result = session(server.port(), frames, String("/fed?cell=", Int(cell.unsafe_ptr())))
    server.stop()
    _ = server.join()
    var messages = cell.unsafe_ptr()[unsafe_offset=0]
    var ended = cell.unsafe_ptr()[unsafe_offset=2]
    var turns = cell.unsafe_ptr()[unsafe_offset=3]
    dealloc(cell^)
    assert_true(result[0].startswith("HTTP/1.1 101"), "no 101")
    assert_equal(messages, FED, "messages read")
    assert_equal(ended, 1, "the handler ended")
    # A turn for every 128 operations, less what a wait for the socket
    # restarts: half of that is asked for, none of it by the clock.
    assert_true(
        turns >= FED // 256,
        String("the other task had ", turns, " turns while ", FED, " messages were read"),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
