# WebSockets through the reverse proxy (mojo_http/http/upstream.mojo,
# relay.mojo): a front server whose fallback forwards to a back server,
# both here, spoken to with the WebSocket client. Text, binary and a
# message of 300 KiB there and back; fifty messages from the upstream in
# their order; the subprotocol the upstream chose, from those the client
# offered; the fields a forwarded request has. The upstream closing with
# a code and a reason, and the client closing with its own: each reaches
# the other side. An upstream that answers the handshake with a 403, or
# with a page; one that isn't there. A client that vanishes, and an
# upstream that stops: the other side is closed.

from std.ffi import _Global
from std.os import abort
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutRequest
from mojo_http.client.websocket import ClientWebSocket, connect_websocket
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.http.upstream import Upstream
from mojo_http.http.websocket import WS_BINARY, WS_TEXT
from mojo_http.runtime import Runtime, now_ns, sleep_ms
from mojo_http.runtime.io import ERR_CLOSED


# ---------------------------------------------------------------- the back


def _no_seen() -> List[Int]:
    return List[Int](length=4, fill=0)


@no_inline
def seen() -> Pointer[List[Int], MutUntrackedOrigin]:
    """0: the close code the back's echo last ended with; 1: how many
    echoes have ended."""
    try:
        return _Global["test_upstream_ws.seen", _no_seen].get_or_create_ptr()
    except:
        abort("no record")


@no_inline
def ended(code: Int):
    seen()[][0] = code
    seen()[][1] += 1


def hello(req: Request, res: Response):
    res.text("hello")


def refuse(req: Request, res: Response):
    res.status(403)
    res.header("X-Why", "not you")
    res.text("no WebSocket for you")


@no_inline
def fields(req: Request) -> String:
    return String(req.header("x-forwarded-for"), "|", req.header("x-forwarded-host"), "|", req.header("x-tag"), "|", req.header("origin"))


__async def echo(req: Request, res: Response) -> Int:
    """Echo. "close me" closes with 4001; "burst" sends fifty; "fields"
    says what the handshake carried."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    while True:
        var kind = __await ws.receive()
        if kind < 0:
            ended(ws.close_code())
            return 0
        if kind == WS_BINARY:
            if __await ws.send_binary(ws.message_bytes()) != 0:
                return 0
        elif ws.message() == "close me":
            _ = __await ws.close(4001, "as asked")
        elif ws.message() == "fields":
            if __await ws.send_text(fields(req)) != 0:
                return 0
        elif ws.message() == "burst":
            var i = 0
            while i < 50:
                _ = __await ws.send_text(String("burst ", i))
                i += 1
        elif __await ws.send_text(ws.message()) != 0:
            return 0


__async def chat(req: Request, res: Response) -> Int:
    var ws = res.websocket()
    if __await ws.accept("chat") != 0:
        return 0
    _ = __await ws.send_text("welcome")
    var kind = __await ws.receive()
    while kind >= 0:
        kind = __await ws.receive()
    return 0


def back_routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get("/refuse", refuse)
    r.get[echo]("/echo")
    r.get[chat]("/chat")
    return r^


# --------------------------------------------------------------- the front


@fieldwise_init
struct _Ports(Movable):
    var back: Int
    var dead: Int


def _no_ports() -> _Ports:
    return _Ports(0, 0)


@no_inline
def _ports() -> Pointer[_Ports, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_ws.ports", _no_ports].get_or_create_ptr()
    except:
        abort("no ports")


def _make_up() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4)
    except e:
        abort(String(e))


def _make_stopped() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4)
    except e:
        abort(String(e))


def _make_dead() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].dead), max_conns=4)
    except e:
        abort(String(e))


@no_inline
def _up() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_ws.up", _make_up].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _stopped() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_ws.stopped", _make_stopped].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _dead() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_ws.dead", _make_dead].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward(req: Request, res: Response) -> Int:
    if req.path() == "/dead":
        return __await _dead()[].forward(req, res)
    return __await _up()[].forward(req, res)


__async def forward_stopped(req: Request, res: Response) -> Int:
    return __await _stopped()[].forward(req, res)


def front_routes() -> Router:
    var r = Router()
    r.fallback[forward]()
    return r^


def front_stopped() -> Router:
    var r = Router()
    r.fallback[forward_stopped]()
    return r^


# -------------------------------------------------------------- the client


@no_inline
def make_client() -> Client:
    try:
        return Client(ClientTlsConfig(), capacity=8, per_origin=2)
    except e:
        abort(String(e))


@no_inline
def make(port: Int, path: StringSpan, protocols: StaticString = "") -> OutRequest:
    try:
        var r = OutRequest(String("ws://127.0.0.1:", port, path))
        r.header("X-Tag", "kept")
        r.header("Origin", "https://app.example.test")
        r.header("X-Forwarded-For", "203.0.113.9")
        if protocols.byte_length() > 0:
            r.header("Sec-WebSocket-Protocol", protocols)
        return r^
    except e:
        abort(String(e))


@no_inline
def note(dest: Int, var text: String):
    Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)[].append(text^)


@no_inline
def connected(var o: TaskOutcome[ClientWebSocket], dest: Int) -> ClientWebSocket:
    """The socket, or (the failure noted) one that never opened."""
    if o.is_success():
        return o.take_value()
    note(dest, String("failed: ", o.error.message))
    return ClientWebSocket(0)


@no_inline
def got(ws: ClientWebSocket, kind: Int) -> String:
    if kind == WS_TEXT:
        var m = ws.message()
        if m.byte_length() > 200:
            return String("text of ", m.byte_length())
        return String("text:", m)
    if kind == WS_BINARY:
        var b = ws.message_bytes()
        var total = 0
        for i in range(len(b)):
            total += Int(b[i])
        return String("binary:", len(b), ",", total)
    return String("status ", kind, " code ", ws.close_code(), " reason '", ws.close_reason(), "'")


@no_inline
def all_bytes() -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(256):
        out.append(UInt8(i))
    return out^


@no_inline
def long_text() -> String:
    return String("0123456789abcdef") * 18750


@no_inline
def burst_ok(dest: Int, ws: ClientWebSocket, i: Int):
    if ws.message() == String("burst ", i):
        Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)[][0] += 1


__async def through(port: Int, dest: Int, tally: Int) -> Int:
    var client = make_client()
    var echo_req = make(port, "/echo")
    var o = __await connect_websocket(client, echo_req)
    var ws = connected(o^, dest)
    var s0 = __await ws.send_text("hello")
    var k0 = __await ws.receive()
    note(dest, String(s0, " ", got(ws, k0)))  # 0
    var bytes = all_bytes()
    _ = __await ws.send_binary(bytes)
    var k1 = __await ws.receive()
    note(dest, got(ws, k1))  # 1
    var text = long_text()
    _ = __await ws.send_text(text)
    var k2 = __await ws.receive()
    note(dest, got(ws, k2))  # 2
    _ = __await ws.send_text("fields")
    var k3 = __await ws.receive()
    note(dest, got(ws, k3))  # 3
    _ = __await ws.send_text("burst")
    var i = 0
    while i < 50:
        var kind = __await ws.receive(now_ns() + 5_000_000_000)
        if kind == WS_TEXT:
            burst_ok(tally, ws, i)
        i += 1
    _ = __await ws.send_text("close me")
    var k4 = __await ws.receive()
    note(dest, got(ws, k4))  # 4: the upstream's close, its code and reason
    _ = ws^

    var chat_req = make(port, "/chat", "v1, chat")
    var o2 = __await connect_websocket(client, chat_req)
    var ws2 = connected(o2^, dest)
    var k5 = __await ws2.receive()
    note(dest, String(ws2.protocol(), " ", got(ws2, k5)))  # 5
    _ = ws2^

    var before = ended_count()
    var again = make(port, "/echo")
    var o3 = __await connect_websocket(client, again)
    var ws3 = connected(o3^, dest)
    _ = __await ws3.send_text("one")
    var k6 = __await ws3.receive()
    var c6 = __await ws3.close(4002, "client done")
    var k7 = __await ws3.receive()
    var waited = 0
    while ended_count() == before and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(got(ws3, k6), " ", c6, " ", k7 == ERR_CLOSED, " upstream saw ", ended_code()))  # 6: the client's close, at the upstream
    _ = ws3^

    var refused_req = make(port, "/refuse")
    var o4 = __await connect_websocket(client, refused_req)
    var ws4 = connected(o4^, dest)  # 7
    _ = ws4^
    var page_req = make(port, "/hello")
    var o5 = __await connect_websocket(client, page_req)
    var ws5 = connected(o5^, dest)  # 8
    _ = ws5^
    var dead_req = make(port, "/dead")
    var o6 = __await connect_websocket(client, dead_req)
    var ws6 = connected(o6^, dest)  # 9
    _ = ws6^

    # A client that vanishes: no close frame, its connection gone.
    var before2 = ended_count()
    var gone_req = make(port, "/echo")
    var o7 = __await connect_websocket(client, gone_req)
    var ws7 = connected(o7^, dest)
    _ = __await ws7.send_text("here")
    var k8 = __await ws7.receive()
    _ = ws7^
    var waited2 = 0
    while ended_count() == before2 and waited2 < 150:
        _ = __await sleep_ms(20)
        waited2 += 1
    note(dest, String(got_text(k8), " upstream saw ", ended_code()))  # 10
    return 0


@no_inline
def got_text(kind: Int) -> String:
    return String("text") if kind == WS_TEXT else String("status ", kind)


@no_inline
def ended_count() -> Int:
    return seen()[][1]


@no_inline
def ended_code() -> Int:
    return seen()[][0]


def closed_port() raises -> Int:
    var s = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    var p = s.port()
    s.stop()
    _ = s.join()
    return p


def test_websockets_through_the_proxy() raises:
    var back = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    _ports()[].back = back.port()
    _ports()[].dead = closed_port()
    var front = HttpServer.start(front_routes(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var tally = List[Int](length=1, fill=0)
    var rt = Runtime()
    _ = rt.block_on(through(front.port(), Int(Pointer(to=out)), Int(Pointer(to=tally))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 11:
        out.append("missing")
    var host = String("127.0.0.1:", front.port())
    assert_equal(out[0], "0 text:hello")
    assert_equal(out[1], String("binary:256,", 255 * 128))
    assert_equal(out[2], "text of 300000")
    assert_equal(out[3], String("text:203.0.113.9, 127.0.0.1|", host, "|kept|https://app.example.test"))
    assert_equal(tally[0], 50)
    assert_equal(out[4], String("status ", ERR_CLOSED, " code 4001 reason 'as asked'"))
    assert_equal(out[5], "chat text:welcome")
    assert_equal(out[6], "text:one 0 True upstream saw 4002")
    assert_equal(out[7], "failed: the server answered the WebSocket handshake with 403")
    assert_equal(out[8], "failed: the server answered the WebSocket handshake with 200")
    assert_equal(out[9], "failed: the server answered the WebSocket handshake with 502")
    assert_equal(out[10], "text upstream saw 1001")


__async def held(port: Int, dest: Int, stop_at: Int) -> Int:
    """Open, and wait to be told how it ended."""
    var client = make_client()
    var request = make(port, "/echo")
    var o = __await connect_websocket(client, request)
    var ws = connected(o^, dest)
    _ = __await ws.send_text("here")
    var k0 = __await ws.receive()
    note(dest, got(ws, k0))  # 0
    stop_back(stop_at)
    var k1 = __await ws.receive(now_ns() + 5_000_000_000)
    note(dest, String(k1 == ERR_CLOSED, " ", ws.close_code() == 1001 or ws.close_code() == 1011, " ", ws.close_code()))  # 1
    return 0


@no_inline
def stop_back(at: Int):
    """Stop the server whose handle is at `at` (the upstream goes away
    with its WebSocket open)."""
    Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=at)[].stop()


def test_an_upstream_that_stops() raises:
    var back = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    _ports()[].back = back.port()
    var front = HttpServer.start(front_stopped(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(held(front.port(), Int(Pointer(to=out)), Int(Pointer(to=back))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    _ = back.join()
    while len(out) < 2:
        out.append("missing")
    assert_equal(out[0], "text:here")
    assert_true(out[1].startswith("True True "), out[1])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
