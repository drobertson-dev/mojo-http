# WebSocket test server for tests/ws/ws_check.py and scripts/ws-check.sh:
# one route per behaviour, and a 64 KiB message limit so 1009 is quick to
# reach. It drains (the 1001 check) once DRAIN_FILE appears; "-" for never.
#
#   ws_server [--deflate] [--max-message N] PORT DRAIN_FILE [CERT.pem KEY.pem]
#
# --deflate sets ServerConfig.ws_deflate (permessage-deflate);
# --max-message sets ws_max_message (Autobahn's cases need 16 MiB and more)
# and a message timeout of a minute.

from std.memory import alloc, Layout
from std.os.path import exists
from std.sys import argv
from std.time import sleep

from mojo_http.http import ERR_TOO_LARGE, WS_TEXT, HttpServer, Request, Response, Router, ServerConfig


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


@no_inline
def first_protocol(req: Request) -> String:
    """The first subprotocol the client offered."""
    var offered = String(req.header("sec-websocket-protocol"))
    var comma = offered.find(",").or_else(-1)
    return String(offered[byte=:comma]) if comma >= 0 else offered


__async def proto(req: Request, res: Response) -> Int:
    var ws = res.websocket()
    if __await ws.accept(first_protocol(req)) != 0:
        return 0
    _ = __await ws.send_text(ws.protocol())
    return 0


__async def proto_unoffered(req: Request, res: Response) -> Int:
    """Picks a subprotocol the client didn't offer: accept refuses it."""
    var ws = res.websocket()
    if __await ws.accept("nope") != 0:
        res.status(500)
        res.text("not offered\n")
    return 0


__async def pinger(req: Request, res: Response) -> Int:
    """Sends a ping, then says so."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    if __await ws.ping("hb") != 0:
        return 0
    _ = __await ws.send_text(String("pinged, open ", ws.is_open()))
    return 0


comptime OVERSIZED = 64 * 1024 + 1


@no_inline
def oversized() -> Int:
    """A zeroed buffer one byte over the test server's limit (kept for the
    process's life)."""
    var m = alloc(Layout[UInt8](length=OVERSIZED))
    for i in range(OVERSIZED):
        m.unsafe_ptr()[unsafe_offset=i] = 0
    return Int(m^.unsafe_leak())


__async def big_send(req: Request, res: Response) -> Int:
    """Tries to send more than ws_max_message: refused, nothing sent."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    var r = __await ws.send_binary(oversized(), OVERSIZED)
    _ = __await ws.send_text("too large" if r == ERR_TOO_LARGE else String("sent ", r))
    return 0


def refuse(req: Request, res: Response):
    res.status(403)
    res.text("no\n")


__async def refuse_ws(req: Request, res: Response) -> Int:
    """Refuses without accepting: a 403 goes out instead of the 101."""
    res.status(403)
    res.text("no\n")
    return 0


__async def goodbye(req: Request, res: Response) -> Int:
    """Sends one message, then closes with 4000 "done"."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    if __await ws.send_text("bye") != 0:
        return 0
    _ = __await ws.close(4000, "done")
    return 0


__async def count(req: Request, res: Response) -> Int:
    """Five messages or a burst, then return so the core closes with 1000."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    var burst = req.query_int("burst", 0) == 1
    var prefix = String("x") * 120 if burst else String("n")
    var total = 5000 if burst else 5
    var i = 0
    while i < total:
        if __await ws.send_text(String(prefix, i)) != 0:
            return 0
        i += 1
    return 0


__async def fail(req: Request, res: Response) -> Int:
    """Accepts, then fails: the core closes with 1011."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    return 1


@no_inline
def info_text(req: Request) -> String:
    return String(req.path(), " ", req.header("x-probe"))


__async def info(req: Request, res: Response) -> Int:
    """A cookie in the 101; the request's views still valid after it."""
    var probe = req.header("x-probe")
    res.header("Set-Cookie", "ws=1")
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    _ = __await ws.send_text(info_text(req))
    if req.query_int("read", 0) == 1:
        if __await ws.receive() > 0:
            _ = __await ws.send_text(probe)
    return 0


__async def hold(req: Request, res: Response) -> Int:
    """Waits for messages until closed (the drain check)."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    while True:
        var kind = __await ws.receive()
        if kind < 0:
            return 0




@no_inline
def whoami_text(req: Request) -> String:
    return String(req.method(), " ", req.target(), " websocket=", req.is_websocket(), " http2=", req.is_http2())


__async def whoami(req: Request, res: Response) -> Int:
    """What the request looks like to the application (over HTTP/2: the
    GET an extended CONNECT stands for)."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    _ = __await ws.send_text(whoami_text(req))
    return 0


def plain(req: Request, res: Response):
    res.text(String("plain ", "ws" if req.is_websocket() else "http"))


def app() -> Router:
    var r = Router()
    r.get[echo]("/echo")
    r.get[proto]("/proto")
    r.get[proto_unoffered]("/proto-unoffered")
    r.get[pinger]("/pinger")
    r.get[big_send]("/big-send")
    r.get[refuse_ws]("/refuse")
    r.get[goodbye]("/goodbye")
    r.get[count]("/count")
    r.get[fail]("/fail")
    r.get[info]("/info")
    r.get[hold]("/hold")
    r.get[whoami]("/whoami")
    r.get("/plain", plain)
    return r^


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var config = ServerConfig.default()
    config.ws_max_message = 64 * 1024
    config.ws_message_timeout_ms = 1000
    var pos = List[String]()
    var i = 1
    while i < len(args):
        var a = String(args[i])
        if a == "--deflate":
            config.ws_deflate = True
        elif a == "--max-message":
            i += 1
            config.ws_max_message = Int(String(args[i]))
            config.ws_message_timeout_ms = 60_000
        else:
            pos.append(a)
        i += 1
    var port = Int(pos[0])
    var drain_file = pos[1]
    var server: HttpServer
    if len(pos) > 3:
        server = HttpServer.start_tls(app(), "127.0.0.1", port, read_file(pos[2]), read_file(pos[3]), 2, config)
    else:
        server = HttpServer.start(app(), "127.0.0.1", port, 2, config)
    print("READY", server.port(), flush=True)
    if drain_file != "-":
        while not exists(drain_file):
            sleep(0.05)
        server.shutdown(grace_ms=3000)
    _ = server.join()
    print("STOPPED", server.stats(), flush=True)
