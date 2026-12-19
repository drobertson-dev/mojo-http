# Server for the soak lane (scripts/soak.sh, tests/soak/soak.py): every
# kind of handler behind an access log and static files. Prints its stats
# once a second, and drains when DRAIN_FILE appears (the client creates it
# once its last requests are in flight), or after MAX_SECONDS.
#
#   soak_server PORT WORKERS DRAIN_FILE MAX_SECONDS [CERT.pem KEY.pem]

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os.path import exists
from std.sys import argv
from std.time import sleep

from mojo_http.http import WS_TEXT, AccessLog, HttpServer, Request, Response, Router, ServerConfig, Static
from mojo_http.runtime import sleep_ms

comptime BIG = 1 << 20
comptime PIECE = 64 * 1024


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("Hello, World!")


def user(req: Request, res: Response):
    res.text(String("user ", req.param("id")))


def echo(req: Request, res: Response):
    res.write_bytes(req.body_bytes())


@no_inline
def add_sum(total: Int, p: Int, n: Int) -> Int:
    var b = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
    var s = total
    for i in range(n):
        s += Int(b[unsafe_offset=i])
    return s


@no_inline
def report(res: Response, count: Int, sum: Int, code: Int):
    if code < 0:
        res.status(400)
    res.text(String(count, " ", sum & 0xFFFFFFFF, " ", code))


@no_inline
def chunk_ptr(req: Request) -> Int:
    return Int(req.chunk_bytes().unsafe_ptr())


__async def upload(req: Request, res: Response) -> Int:
    """Length and byte sum of a body of any size, read piece by piece. (Two
    values change in the waiting loop: fine, as it is left by `return`.)"""
    var count = 0
    var sum = 0
    while True:
        var n = __await req.read()
        if n <= 0:
            report(res, count, sum, n)
            return 0
        count += n
        sum = add_sum(sum, chunk_ptr(req), n) & 0xFFFFFFFF


__async def stream(req: Request, res: Response) -> Int:
    var i = 0
    while i < 20:
        if __await res.send(String("piece ", i, "\n")) != 0:
            return 1
        _ = __await sleep_ms(5)
        i += 1
    return 0


@no_inline
def new_block() -> Int:
    var m = alloc(Layout[UInt8](length=PIECE))
    for i in range(PIECE):
        m.unsafe_ptr()[unsafe_offset=i] = UInt8(i % 251)
    return Int(m^.unsafe_leak())


@no_inline
def free_block(addr: Int):
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[UInt8](length=PIECE)))


__async def big(req: Request, res: Response) -> Int:
    """1 MiB with a declared length: a slow reader holds it back."""
    res.header("Content-Type", "application/octet-stream")
    res.content_length(BIG)
    var block = new_block()
    var left = BIG
    while True:
        if __await res.send_bytes(block, PIECE) != 0:
            free_block(block)
            return 1
        left -= PIECE
        if left == 0:
            free_block(block)
            return 0


@no_inline
def query_ms(req: Request) -> Int:
    try:
        return Int(String(req.query())[byte=3:])  # ms=N
    except:
        return 50


__async def slow(req: Request, res: Response) -> Int:
    var st = __await req.context().sleep_ms(query_ms(req))
    res.text("slept")
    return 0 if st.ok() else 1


__async def fail(req: Request, res: Response) -> Int:
    return 1


__async def ws_echo(req: Request, res: Response) -> Int:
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


def app() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get("/users/:id", user)
    r.post("/echo", echo)
    r.post[upload]("/upload")
    r.get[stream]("/stream")
    r.get[big]("/big")
    r.get[slow]("/slow")
    r.get[fail]("/fail")
    r.get[ws_echo]("/ws")
    return r^


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var port = Int(String(args[1]))
    var workers = Int(String(args[2]))
    var drain_file = String(args[3])
    var max_ticks = Int(String(args[4])) * 10
    var config = ServerConfig.default()
    config.max_body = 256 * 1024
    var site = AccessLog(Static(app(), "tests/h2/data", prefix="/s/"), "/dev/null")
    var server: HttpServer
    if len(args) > 6:
        server = HttpServer.start_tls(site^, "127.0.0.1", port, read_file(args[5]), read_file(args[6]), workers, config)
    else:
        server = HttpServer.start(site^, "127.0.0.1", port, workers, config)
    print("READY", server.port(), flush=True)
    var ticks = 0
    while not exists(drain_file) and ticks < max_ticks:
        sleep(0.1)
        ticks += 1
        if ticks % 10 == 0:
            print("STATS", ticks // 10, server.stats(), flush=True)
    server.shutdown(grace_ms=3000)
    _ = server.join()
    print("FINAL", server.stats(), flush=True)
