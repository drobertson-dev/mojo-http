# The WebSocket client (mojo_http/client/websocket.mojo) against this
# server's WebSockets. Text and binary echoed, a message of 300 KiB, a
# deadline on `receive` after which the socket goes on, the server's ping
# answered and this client's own; the server closing with a code and a
# reason, and this client closing; a subprotocol chosen from those
# offered; a route that isn't a WebSocket and a port nothing listens on;
# one task sending while another receives; and the same over TLS. Then the
# frame parser on its own (`_parse` over a record that has no connection),
# and a server that is a task on a listener writing bytes as the test
# chooses, for what a server of this project never sends; and a TLS server
# on a listener (a server session, its records carried by the test) that
# stops reading and asks for new keys while a message is being written.

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.pathlib import Path
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request
from mojo_http.client.websocket import _P_ENDED, _P_MESSAGE, _P_MORE, _Ws, _parse, ClientWebSocket, connect_websocket
from mojo_http.http import (
    AsyncMiddleware,
    HttpServer,
    Middleware,
    Next,
    Request as ServerRequest,
    Response as ServerResponse,
    Router,
    WithMiddleware,
)
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.handles import ERR_TOO_LARGE
from mojo_http.http.websocket import WS_BINARY, WS_TEXT, accept_value
from mojo_http.net import TcpListener, TcpStream
from mojo_http.platform.socket import SO_RCVBUF, SOL_SOCKET, sys_setsockopt_int
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn
from mojo_http.runtime.io import ERR_CLOSED, ERR_TIMED_OUT, src_at
from mojo_http.tls.keys import MAX_HASH
from mojo_http.tls.record import CT_APPLICATION_DATA
from mojo_http.tls.session import TlsConfig, TlsTransport, _process_record, _tls, quic_free, tls_is_open, tls_key_update


# ------------------------------------------------------------ server side


def hello(req: ServerRequest, res: ServerResponse):
    res.text("hello")


__async def echo(req: ServerRequest, res: ServerResponse) -> Int:
    """Echo; "close me" closes with 4001, "ping me" pings first."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    while True:
        var kind = __await ws.receive()
        if kind < 0:
            return 0
        if kind == WS_BINARY:
            if __await ws.send_binary(ws.message_bytes()) != 0:
                return 0
        elif ws.message() == "close me":
            _ = __await ws.close(4001, "as asked")
        elif ws.message() == "ping me":
            _ = __await ws.ping("hi")
            if __await ws.send_text("pinged") != 0:
                return 0
        elif __await ws.send_text(ws.message()) != 0:
            return 0


__async def chat(req: ServerRequest, res: ServerResponse) -> Int:
    """Accepts as the subprotocol `chat`, says so, and waits to be closed."""
    var ws = res.websocket()
    if __await ws.accept("chat") != 0:
        return 0
    _ = __await ws.send_text("welcome")
    var kind = __await ws.receive()
    while kind >= 0:
        kind = __await ws.receive()
    return 0


def routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get[echo]("/echo")
    r.get[chat]("/chat")
    return r^


comptime DATA = "tests/client/data/"


# ------------------------------------------------------------ client side


@no_inline
def make_client(ca_file: StaticString = "") -> Client:
    try:
        return Client(ClientTlsConfig(ca_file), capacity=8, per_origin=2)
    except e:
        abort(String(e))


@no_inline
def make(url: String) -> Request:
    try:
        return Request(url)
    except e:
        abort(String(e))


@no_inline
def offering(var r: Request, protocols: StaticString) -> Request:
    r.header("Sec-WebSocket-Protocol", protocols)
    return r^


@no_inline
def note(dest: Int, var text: String):
    Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)[].append(text^)


@no_inline
def failure(o: TaskOutcome[ClientWebSocket]) -> String:
    if o.kind == TaskOutcome[ClientWebSocket].CANCELLED:
        return String("cancelled")
    return String("failed: ", o.error.message)


@no_inline
def connected(var o: TaskOutcome[ClientWebSocket], dest: Int) -> ClientWebSocket:
    """The socket, or (the failure noted) one that never opened."""
    if o.is_success():
        return o.take_value()
    if dest != 0:
        note(dest, failure(o))
    return ClientWebSocket(0)


@no_inline
def got(ws: ClientWebSocket, kind: Int) -> String:
    """`text:...`, `binary:LENGTH,SUM`, or the status with how it ended."""
    if kind == WS_TEXT:
        var m = ws.message()
        if m.byte_length() > 64:
            return String("text of ", m.byte_length())
        return String("text:", m)
    if kind == WS_BINARY:
        var b = ws.message_bytes()
        var total = 0
        for i in range(len(b)):
            total += Int(b[i])
        return String("binary:", len(b), ",", total)
    return String("status ", kind, " code ", ws.close_code(), " reason '", ws.close_reason(), "' open ", ws.is_open())


@no_inline
def all_bytes() -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(256):
        out.append(UInt8(i))
    return out^


@no_inline
def long_text() -> String:
    return String("0123456789abcdef") * 18750  # 300,000 bytes


__async def talk(base: String, ca: StaticString, dest: Int) -> Int:
    var client = make_client(ca)
    var request = make(String(base, "/echo"))
    var o = __await connect_websocket(client, request)
    var ws = connected(o^, dest)
    var s0 = __await ws.send_text("hello")
    var k0 = __await ws.receive()
    note(dest, String(s0, " ", got(ws, k0)))  # 0
    var bytes = all_bytes()
    var s1 = __await ws.send_binary(bytes)
    var k1 = __await ws.receive()
    note(dest, String(s1, " ", got(ws, k1)))  # 1
    var long = long_text()
    var s2 = __await ws.send_text(long)
    var k2 = __await ws.receive()
    note(dest, String(s2, " ", got(ws, k2)))  # 2
    var k3 = __await ws.receive(now_ns() + 30_000_000)
    var s3 = __await ws.send_text("after the deadline")
    var k3b = __await ws.receive()
    note(dest, String(k3 == ERR_TIMED_OUT, " ", s3, " ", got(ws, k3b)))  # 3
    var s4 = __await ws.send_text("ping me")
    var k4 = __await ws.receive()
    note(dest, String(s4, " ", got(ws, k4)))  # 4: the server's ping was answered on the way
    var p5 = __await ws.ping("are you there")
    var s5 = __await ws.send_text("still here")
    var k5 = __await ws.receive()
    note(dest, String(p5, s5, " ", got(ws, k5)))  # 5
    var s6 = __await ws.send_text("close me")
    var k6 = __await ws.receive()
    note(dest, got(ws, k6))  # 6
    var k7 = __await ws.receive()
    var s7 = __await ws.send_text("too late")
    note(dest, String(k7 == ERR_CLOSED, " ", s7 == ERR_CLOSED, " ", ws.end_code()))  # 7
    _ = ws^

    var chat_request = offering(make(String(base, "/chat")), "v1, chat")
    var o2 = __await connect_websocket(client, chat_request)
    var ws2 = connected(o2^, dest)
    var k8 = __await ws2.receive()
    note(dest, String(ws2.protocol(), " ", got(ws2, k8)))  # 8
    var c9 = __await ws2.close(1000, "bye")
    var k9 = __await ws2.receive()
    note(dest, String(c9, " ", got(ws2, k9)))  # 9: the server's close answers ours
    _ = ws2^

    var plain = make(String(base, "/hello"))
    var o3 = __await connect_websocket(client, plain)
    note(dest, failure(o3))  # 10
    var unoffered = make(String(base, "/chat"))
    var o4 = __await connect_websocket(client, unoffered)
    note(dest, failure(o4))  # 11: `chat` chosen, though nothing was offered
    note(dest, String(client.active_count(), " active, ", client.idle_count(), " idle"))  # 12
    return 0


def start() raises -> HttpServer:
    return HttpServer.start(routes(), "127.0.0.1", 0, workers=1)


def expect_talk(notes: List[String]) raises:
    assert_equal(len(notes), 13)
    assert_equal(notes[0], "0 text:hello")
    assert_equal(notes[1], String("0 binary:256,", 255 * 128))
    assert_equal(notes[2], "0 text of 300000")
    assert_equal(notes[3], "True 0 text:after the deadline")
    assert_equal(notes[4], "0 text:pinged")
    assert_equal(notes[5], "00 text:still here")
    assert_equal(notes[6], String("status ", ERR_CLOSED, " code 4001 reason 'as asked' open False"))
    assert_equal(notes[7], "True True 4001")
    assert_equal(notes[8], "chat text:welcome")
    # (The server answers a close with its code, and no reason.)
    assert_equal(notes[9], String("0 status ", ERR_CLOSED, " code 1000 reason '' open False"))
    assert_equal(notes[10], "failed: the server answered the WebSocket handshake with 200")
    assert_true(notes[11].startswith("failed: the server "), notes[11])
    assert_equal(notes[12], "0 active, 0 idle")


def test_a_websocket() raises:
    var server = start()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(talk(String("ws://127.0.0.1:", server.port()), "", Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    expect_talk(out)


struct Passes(Copyable, Middleware):
    """A middleware with the three hooks, adding a field where it may."""

    def __init__(out self):
        pass

    def before(mut self, req: ServerRequest, res: ServerResponse) -> Bool:
        return True

    def on_head(mut self, req: ServerRequest, res: ServerResponse):
        res.header("X-Middleware", "seen")


struct Waits(AsyncMiddleware, Copyable):
    def __init__(out self):
        pass

    __async def call(mut self, req: ServerRequest, res: ServerResponse, next: Next) -> Int:
        _ = __await sleep_ms(1)
        return __await next.run()


def test_a_websocket_under_middleware() raises:
    """The same conversation with middleware around the routes (the three
    hooks, and one that waits): a handshake, messages both ways, pings,
    closes, and the two requests that are refused."""
    var app = WithMiddleware(routes())
    app.add(Passes())
    app.add(Waits())
    var server = HttpServer.start(app^, "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(talk(String("ws://127.0.0.1:", server.port()), "", Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    expect_talk(out)


def test_over_tls() raises:
    var cert = Path(String(DATA, "server_cert.pem")).read_text()
    var key = Path(String(DATA, "server_key.pem")).read_text()
    var server = HttpServer.start_tls(routes(), "127.0.0.1", 0, cert, key, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(talk(String("wss://localhost:", server.port()), DATA + "ca.pem", Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    expect_talk(out)


@no_inline
def state_of(ws: ClientWebSocket) -> Int:
    return ws._state


__async def sender(state: Int, n: Int) -> Int:
    """Another task's sends on the same socket (by its record: the socket
    is the receiver's to drop)."""
    from mojo_http.client.websocket import ws_send_begin, ws_write

    var i = 0
    while i < n:
        var text = String("message ", i)
        _ = __await ws_write(state, ws_send_begin(state, 1, Int(text.unsafe_ptr()), text.byte_length()))
        _ = text^
        if i % 10 == 0:
            _ = __await sleep_ms(1)
        i += 1
    return 0


@no_inline
def in_order(dest: Int, ws: ClientWebSocket, i: Int):
    """Count the message if it is the `i`th."""
    if ws.message() == String("message ", i):
        Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)[][0] += 1


__async def two_tasks(port: Int, dest: Int) -> Int:
    var client = make_client()
    var request = make(String("ws://127.0.0.1:", port, "/echo"))
    var o = __await connect_websocket(client, request)
    var ws = connected(o^, 0)
    var h = spawn(sender(state_of(ws), 200))
    var i = 0
    while i < 200:
        var kind = __await ws.receive(now_ns() + 5_000_000_000)
        if kind == WS_TEXT:
            in_order(dest, ws, i)
        i += 1
    _ = __await h^.join()
    _ = __await ws.close()
    return 0


def test_one_task_sends_while_another_receives() raises:
    var server = start()
    var counts = List[Int](length=1, fill=0)
    var rt = Runtime()
    _ = rt.block_on(two_tasks(server.port(), Int(Pointer(to=counts))))
    server.stop()
    _ = server.join()
    assert_equal(counts[0], 200)


__async def nobody(port: Int, dest: Int) -> Int:
    var client = make_client()
    var request = make(String("ws://127.0.0.1:", port, "/echo"))
    var o = __await connect_websocket(client, request)
    note(dest, failure(o))
    return 0


def test_nothing_listening() raises:
    var server = start()
    var port = server.port()
    server.stop()
    _ = server.join()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(nobody(port, Int(Pointer(to=out))))
    assert_equal(len(out), 1)
    assert_true(out[0].startswith("failed: can't connect to 127.0.0.1"), out[0])


# -------------------------------------------------------- the parser alone

comptime WsPtr = Pointer[_Ws, MutUntrackedOrigin]


@no_inline
def parser(max_message: Int) -> WsPtr:
    """A record with no connection, for `_parse`: `arrive` is its input."""
    var mem = unsafe_alloc[_Ws](1)
    mem.unsafe_write(_Ws(max_message))
    return WsPtr(unsafe_from_address=Int(mem))


@no_inline
def arrive(w: WsPtr, bytes: List[Int]):
    for i in range(len(bytes)):
        w[].rx.append(UInt8(bytes[i]))


@no_inline
def parser_done(w: WsPtr):
    w.unsafe_deinit_pointee()
    w.unsafe_free()


def test_the_message_limit_holds_for_any_frame_length() raises:
    # The limit is 16 bytes. Ten, then six more, is a message.
    var w = parser(16)
    arrive(w, [0x02, 10, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
    assert_equal(_parse(w), _P_MORE)
    arrive(w, [0x80, 6, 10, 11, 12, 13, 14, 15])
    assert_equal(_parse(w), _P_MESSAGE)
    assert_equal(len(w[].message), 16)
    # Ten, then seven more, is refused at the second frame's header.
    arrive(w, [0x02, 10, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0x80, 7])
    assert_equal(_parse(w), _P_ENDED)
    assert_equal(w[].end_code, 1009)
    assert_equal(w[].result, ERR_TOO_LARGE)
    parser_done(w)
    # And so is the longest length a frame can declare, 2^63 - 1, after
    # one byte: added to what is joined it would wrap to less than nothing.
    w = parser(16)
    arrive(w, [0x02, 1, 0x41, 0x80, 127, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    var p = _parse(w)
    var left = w[].frame_left
    var code = w[].end_code
    var result = w[].result
    parser_done(w)
    assert_equal(p, _P_ENDED, String("a frame of ", left, " bytes was begun"))
    assert_equal(code, 1009)
    assert_equal(result, ERR_TOO_LARGE)
    # As the first frame of a message it is refused as well.
    w = parser(16)
    arrive(w, [0x82, 127, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    p = _parse(w)
    code = w[].end_code
    parser_done(w)
    assert_equal(p, _P_ENDED)
    assert_equal(code, 1009)


# ------------------------------------------- a server that picks its writes

comptime Bytes = Pointer[UInt8, MutUntrackedOrigin]
comptime PAYLOAD = 1000
comptime MESSAGES = 200


@no_inline
def listen_any() -> TcpListener:
    try:
        return TcpListener.bind("127.0.0.1", 0)
    except:
        return TcpListener(0, 0)


@no_inline
def switching(buf: Bytes, n: Int) -> String:
    """The 101 for the handshake in `buf` (empty until its head is whole)."""
    var head = String(StringSpan(unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=buf, length=n)))
    if not head.endswith("\r\n\r\n"):
        return String()
    var at = head.lower().find("sec-websocket-key: ").or_else(-1)
    if at < 0:
        return String()
    var rest = String(head[byte = at + 19 :])
    var key = String(rest[byte = : rest.find("\r\n").or_else(-1)])
    return String(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ",
        accept_value(key),
        "\r\n\r\n",
    )


@no_inline
def cut_write(buf: Bytes, k: Int) -> Int:
    """The server's `k`th write, and its length: what is left of a binary
    message of PAYLOAD bytes (all of it, for the first), and the first byte
    of the frame after it. That frame is the next message, or after the
    last a close, whose other three bytes are the write after that."""
    var n = 0
    if k == MESSAGES:
        buf[unsafe_offset=0] = 0x02
        buf[unsafe_offset=1] = 0x03
        buf[unsafe_offset=2] = 0xE8  # 1000
        return 3
    if k == 0:
        buf[unsafe_offset=0] = 0x82
        n = 1
    buf[unsafe_offset=n] = 126
    buf[unsafe_offset=n + 1] = UInt8(PAYLOAD >> 8)
    buf[unsafe_offset=n + 2] = UInt8(PAYLOAD & 0xFF)
    n += 3
    for i in range(PAYLOAD):
        buf[unsafe_offset=n + i] = UInt8((k + i) & 0xFF)
    n += PAYLOAD
    buf[unsafe_offset=n] = 0x82 if k + 1 < MESSAGES else 0x88
    return n + 1


__async def cuts_headers(l: TcpListener) -> Int:
    """Accepts one WebSocket and sends MESSAGES messages, each write ending
    one byte into the next frame's header, and each after the client has
    answered the one before with a message of one byte (seven bytes), so
    that a write is what a read finds. Then a close. The writes made."""
    var a = __await l.accept()
    if not a.ok():
        return -1
    var s = a.stream
    var buf = unsafe_alloc[UInt8](4096)
    var deadline = now_ns() + 10_000_000_000
    var n = 0
    var answer = String()
    while answer.byte_length() == 0:
        var r = __await s.read_until(Int(buf) + n, 4096 - n, deadline)
        if not r.ok() or r.n == 0:
            s.close()
            buf.unsafe_free()
            return -2
        n += r.n
        answer = switching(buf, n)
    _ = __await s.write_all(Int(answer.unsafe_ptr()), answer.byte_length())
    _ = answer^
    var k = 0
    while k <= MESSAGES:
        var w = __await s.write_all(Int(buf), cut_write(buf, k))
        if not w.ok():
            break
        k += 1
        var back = 0
        while back < 7:
            var r = __await s.read_until(Int(buf), 4096, deadline)
            if not r.ok() or r.n == 0:
                back = -1
                break
            back += r.n
        if back < 0:
            break
    s.close()
    buf.unsafe_free()
    return k


@no_inline
def note_input(dest: Int, ws: ClientWebSocket, k: Int):
    """Into the List[Int] at `dest`: the message counted at [0] if it is
    the `k`th, and at [1] the most input the socket has held."""
    ref out = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)[]
    var m = ws.message_bytes()
    if len(m) == PAYLOAD and Int(m[0]) == k & 0xFF and Int(m[PAYLOAD - 1]) == (k + PAYLOAD - 1) & 0xFF:
        out[0] += 1
    out[1] = max(out[1], len(WsPtr(unsafe_from_address=ws._state)[].rx))


@no_inline
def note_end(dest: Int, ws: ClientWebSocket, kind: Int):
    ref out = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)[]
    out[2] = kind
    out[3] = ws.close_code()


__async def reads_cut_headers(dest: Int) -> Int:
    var l = listen_any()
    if l.src == 0:
        return -1
    var server = spawn(cuts_headers(l))
    var client = make_client()
    var request = make(String("ws://127.0.0.1:", l.local_port(), "/"))
    var o = __await connect_websocket(client, request)
    var ws = connected(o^, 0)
    var k = 0
    while k < MESSAGES:
        if __await ws.receive(now_ns() + 5_000_000_000) != WS_BINARY:
            break
        note_input(dest, ws, k)
        if __await ws.send_text("a") != 0:
            break
        k += 1
    note_end(dest, ws, __await ws.receive(now_ns() + 5_000_000_000))
    _ = __await ws.send_text("a")  # (refused: it is closed; the server's last read ends)
    var writes = __await server^.join()
    l.close()
    return writes


def test_input_that_was_parsed_is_not_kept() raises:
    # Every read ends one byte into a frame's header. What was parsed
    # before that byte is dropped all the same: kept, the socket's input
    # would be every byte the server had sent, whatever the message limit.
    var seen = List[Int](length=4, fill=0)
    var rt = Runtime()
    var writes = rt.block_on(reads_cut_headers(Int(Pointer(to=seen))))
    assert_equal(writes, MESSAGES + 1)
    assert_equal(seen[0], MESSAGES, "messages as they were sent")
    assert_equal(seen[2], ERR_CLOSED)
    assert_equal(seen[3], 1000)
    assert_true(seen[1] <= 2 * (PAYLOAD + 5), String(seen[1], " bytes of input held after ", MESSAGES * (PAYLOAD + 4), " received"))

# ------------------------------ a TLS server that asks for new keys mid-write

comptime BIG = 8_377_270
"""A binary message whose records leave the session's output 60 bytes short
of 8 MiB."""
comptime ASKED = 3
"""Requests for new keys while it is being written: 81 bytes of answers,
had each been sealed behind it."""
comptime C_WRITING = 0
comptime C_SEEN = 1
comptime C_IN_FLIGHT = 2
comptime C_SENT = 3
comptime C_AFTER = 4
comptime C_END = 5
comptime CELLS = 6


struct Rekeyer(Movable):
    """The server's side: a session, and what it has read of the client."""

    var tls: Int
    var inp: ByteBuf
    """What the client sent, decrypted, from the first frame not whole yet."""
    var upgraded: Bool
    var open: Bool
    var secret: List[UInt8]
    """The client's traffic secret, when last looked at."""
    var answers: Int
    """The times it has moved on: the client's KeyUpdates."""
    var messages: Int
    var bytes: Int
    var sum: Int
    var closed: Bool
    var failed: Int
    """The alert a record of the client's earned (0: none)."""

    def __init__(out self, cfg: TlsConfig):
        self.tls = TlsTransport.open(0, 0, Int(Pointer(to=cfg)))
        self.inp = ByteBuf(4096)
        self.upgraded = False
        self.open = False
        self.secret = List[UInt8](length=MAX_HASH, fill=0)
        self.answers = 0
        self.messages = 0
        self.bytes = 0
        self.sum = 0
        self.closed = False
        self.failed = 0

    def __deinit__(deinit self):
        quic_free(self.tls)


comptime RekeyPtr = Pointer[Rekeyer, MutUntrackedOrigin]


@always_inline
def at_byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def mixed(sum: Int, b: Int) -> Int:
    return (sum * 31 + b) & 0xFFFF_FFFF_FFFF


@no_inline
def cell(cells: Int, k: Int) -> Int:
    return Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=cells)[][k]


@no_inline
def set_cell(cells: Int, k: Int, v: Int):
    Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=cells)[][k] = v


@no_inline
def big_message() -> List[UInt8]:
    var m = List[UInt8](length=BIG, fill=0)
    for i in range(BIG):
        m[i] = UInt8((i * 7 + (i >> 9)) & 0xFF)
    return m^


@no_inline
def sum_of(m: List[UInt8]) -> Int:
    var sum = 0
    for i in range(len(m)):
        sum = mixed(sum, Int(m[i]))
    return sum


@no_inline
def listen_small() -> TcpListener:
    """A listener whose connections take little before they are read."""
    var l = listen_any()
    if l.src != 0:
        _ = sys_setsockopt_int(Int32(src_at(l.src)[].fd), SOL_SOCKET, SO_RCVBUF, 4096)
    return l


@no_inline
def peer_frames(p: RekeyPtr):
    """Each whole frame of the client's in `inp`: a message counted, with
    its length and its bytes (unmasked) into the sum; or its close."""
    while True:
        var n = p[].inp.readable()
        var b = p[].inp.read_ptr()
        if n < 2:
            return
        var size = at_byte(b + 1) & 0x7F
        var head = 2
        if size == 126:
            if n < 4:
                return
            size = at_byte(b + 2) << 8 | at_byte(b + 3)
            head = 4
        elif size == 127:
            if n < 10:
                return
            size = 0
            for i in range(8):
                size = size << 8 | at_byte(b + 2 + i)
            head = 10
        if n < head + 4 + size:
            p[].inp.reserve(head + 4 + size - n)
            return
        var op = at_byte(b) & 0x0F
        if op == 8:
            p[].closed = True
        elif op == 1 or op == 2:
            p[].messages += 1
            p[].bytes += size
            var sum = p[].sum
            for i in range(size):
                sum = mixed(sum, at_byte(b + head + 4 + i) ^ at_byte(b + head + (i & 3)))
            p[].sum = sum
        p[].inp.consume(head + 4 + size)


@no_inline
def peer_seal(p: RekeyPtr, data: Int, n: Int):
    var t = _tls(p[].tls)
    if not t[].write.seal(t[].tx, CT_APPLICATION_DATA, data, n):
        p[].failed = -1


@no_inline
def peer_room(addr: Int) -> Int:
    var t = _tls(RekeyPtr(unsafe_from_address=addr)[].tls)
    t[].rx.reserve(32768)
    return t[].rx.write_ptr()


@no_inline
def peer_room_len(addr: Int) -> Int:
    return _tls(RekeyPtr(unsafe_from_address=addr)[].tls)[].rx.writable()


@no_inline
def peer_got(addr: Int, n: Int):
    """`n` bytes arrived: each whole record opened, a move of the client's
    key counted, and what it carried read (the upgrade answered)."""
    var p = RekeyPtr(unsafe_from_address=addr)
    var t = _tls(p[].tls)
    t[].rx.commit(n)
    while p[].failed == 0:
        var step = _process_record(t)
        if step < 0:
            p[].failed = -step
        if step <= 0:
            break
        var moved = False
        for i in range(MAX_HASH):
            if p[].secret[i] != t[].client_secret[i]:
                moved = True
            p[].secret[i] = t[].client_secret[i]
        if not p[].open:
            p[].open = tls_is_open(p[].tls)
        elif moved:
            p[].answers += 1
        if t[].plain_left > 0:
            p[].inp.append(t[].rx.read_ptr(), t[].plain_left)
            t[].consume_plain(t[].plain_left)
        if p[].upgraded:
            peer_frames(p)
        else:
            var answer = switching(Bytes(unsafe_from_address=p[].inp.read_ptr()), p[].inp.readable())
            if answer.byte_length() > 0:
                peer_seal(p, Int(answer.unsafe_ptr()), answer.byte_length())
                p[].inp.clear()
                p[].upgraded = True
            _ = answer^


@no_inline
def peer_upgraded(addr: Int) -> Bool:
    return RekeyPtr(unsafe_from_address=addr)[].upgraded


@no_inline
def peer_reads_on(addr: Int) -> Bool:
    var p = RekeyPtr(unsafe_from_address=addr)
    return p[].failed == 0 and not p[].closed


@no_inline
def peer_out(addr: Int) -> Int:
    return _tls(RekeyPtr(unsafe_from_address=addr)[].tls)[].tx.read_ptr()


@no_inline
def peer_out_len(addr: Int) -> Int:
    return _tls(RekeyPtr(unsafe_from_address=addr)[].tls)[].tx.readable()


@no_inline
def peer_sent(addr: Int):
    _tls(RekeyPtr(unsafe_from_address=addr)[].tls)[].tx.clear()


@no_inline
def peer_asks(addr: Int):
    """ASKED KeyUpdates that ask for the client's, then the text "go"
    under the last of the new keys."""
    var p = RekeyPtr(unsafe_from_address=addr)
    for _ in range(ASKED):
        if not tls_key_update(p[].tls, True):
            p[].failed = -2
    var go = List[UInt8](length=4, fill=0)
    go[0] = 0x81
    go[1] = 0x02
    go[2] = 0x67  # "go"
    go[3] = 0x6F
    peer_seal(p, Int(go.unsafe_ptr()), 4)
    _ = go^


@no_inline
def peer_closes(addr: Int):
    var p = RekeyPtr(unsafe_from_address=addr)
    if p[].failed == 0:
        var close = List[UInt8](length=4, fill=0)
        close[0] = 0x88
        close[1] = 0x02
        close[2] = 0x03
        close[3] = 0xE8  # 1000
        peer_seal(p, Int(close.unsafe_ptr()), 4)
        _ = close^


__async def rekeys(l: TcpListener, p: Int, cells: Int) -> Int:
    """Accepts one WebSocket over TLS, then reads nothing. Once the client
    is writing its message, the requests for new keys and "go"; once the
    client's reader has that, everything the client sent, to its close."""
    var a = __await l.accept()
    if not a.ok():
        return -1
    var s = a.stream
    var deadline = now_ns() + 120_000_000_000
    while not peer_upgraded(p):
        var r = __await s.read_until(peer_room(p), peer_room_len(p), deadline)
        if not r.ok() or r.n == 0:
            s.close()
            return -2
        peer_got(p, r.n)
        if peer_out_len(p) > 0:
            _ = __await s.write_all(peer_out(p), peer_out_len(p))
            peer_sent(p)
    while cell(cells, C_WRITING) == 0 and now_ns() < deadline:
        _ = __await sleep_ms(1)
    peer_asks(p)
    _ = __await s.write_all(peer_out(p), peer_out_len(p))
    peer_sent(p)
    while cell(cells, C_SEEN) == 0 and now_ns() < deadline:
        _ = __await sleep_ms(1)
    while peer_reads_on(p):
        var r = __await s.read_until(peer_room(p), peer_room_len(p), deadline)
        if not r.ok() or r.n == 0:
            break
        peer_got(p, r.n)
    peer_closes(p)
    if peer_out_len(p) > 0:
        _ = __await s.write_all(peer_out(p), peer_out_len(p))
        peer_sent(p)
    s.close()
    return 0


__async def sends_big(state: Int, at: Int, cells: Int) -> Int:
    """Another task's send of the message at `at`."""
    from mojo_http.client.websocket import ws_send_begin, ws_write

    var go = ws_send_begin(state, 2, at, BIG)
    set_cell(cells, C_WRITING, 1)
    return __await ws_write(state, go)


@no_inline
def note_go(cells: Int, ws: ClientWebSocket, kind: Int):
    """The server's "go" arrived, so its new keys are in use here: whether
    the other task's write was still waiting then."""
    var writing = WsPtr(unsafe_from_address=ws._state)[].writing if ws._state != 0 else False
    set_cell(cells, C_IN_FLIGHT, 1 if writing and kind == WS_TEXT and ws.message() == "go" else 0)
    set_cell(cells, C_SEEN, 1)


__async def rekeyed(p: Int, cells: Int, at: Int) -> Int:
    var l = listen_small()
    if l.src == 0:
        return -1
    var server = spawn(rekeys(l, p, cells))
    var client = make_client(DATA + "ca.pem")
    var request = make(String("wss://localhost:", l.local_port(), "/"))
    var o = __await connect_websocket(client, request)
    var ws = connected(o^, 0)
    var h = spawn(sends_big(state_of(ws), at, cells))
    note_go(cells, ws, __await ws.receive(now_ns() + 60_000_000_000))
    set_cell(cells, C_SENT, __await h^.join())
    set_cell(cells, C_AFTER, __await ws.send_text("after"))
    _ = __await ws.close()
    set_cell(cells, C_END, __await ws.receive(now_ns() + 60_000_000_000))
    var served = __await server^.join()
    _ = ws.is_open()  # (the socket is this task's to drop, and not before here)
    l.close()
    return served


def test_new_keys_asked_for_while_a_message_is_written() raises:
    # The server stops reading, so the sender's write waits with most of its
    # message unsent; the reader then meets three requests for new keys.
    # The records being written stay where they are and go out whole, one
    # answer goes out behind them (it answers all three: the next record is
    # under a key newer than each), and what is sent after it the server
    # opens with that key.
    var cfg = TlsConfig(Path(String(DATA, "server_cert.pem")).read_text(), Path(String(DATA, "server_key.pem")).read_text())
    var mem = alloc(Layout[Rekeyer].single())
    mem.unsafe_ptr().unsafe_write(Rekeyer(cfg))
    var p = RekeyPtr(unsafe_from_address=Int(mem^.unsafe_leak()))
    var cells = List[Int](length=CELLS, fill=0)
    cells[C_SENT] = -100
    cells[C_AFTER] = -100
    var message = big_message()
    var rt = Runtime()
    var served = rt.block_on(rekeyed(Int(p), Int(Pointer(to=cells)), Int(message.unsafe_ptr())))
    assert_equal(served, 0)
    assert_equal(cells[C_IN_FLIGHT], 1, "the write was waiting when the server's new keys came")
    assert_equal(p[].failed, 0, "every record of the client's opened")
    assert_equal(cells[C_SENT], 0)
    assert_equal(cells[C_AFTER], 0)
    assert_equal(p[].answers, 1, "KeyUpdates from the client")
    assert_equal(p[].messages, 2)
    assert_equal(p[].bytes, BIG + 5)
    var sum = sum_of(message)
    for b in String("after").as_bytes():
        sum = mixed(sum, Int(b))
    assert_equal(p[].sum, sum, "the bytes, in order")
    assert_true(p[].closed, "the client's close arrived")
    assert_equal(cells[C_END], ERR_CLOSED)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Rekeyer].single()))
    _ = cfg^
    _ = message^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
