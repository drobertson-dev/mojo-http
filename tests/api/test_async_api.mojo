# AsyncRoute (mojo_http/api/api.mojo): handlers that wait, served. A result
# after an await; HTTPException raised after one; a 422 before the handler
# runs; a body read first; and a client that leaves cancelling the handler
# at its wait (the request's cancellation passed on by `join_linked`).

from std.testing import assert_equal, assert_true, TestSuite
from std.time import monotonic

from mojo_http.api import Api, AsyncRoute, Body, HTTPException, Path, Request, Route, State
from mojo_http.http import HttpServer
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, Status, now_ns, sleep_ms

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


@fieldwise_init
struct Seen(Copyable, Defaultable):
    """What the handlers did, for the test to ask (one worker)."""

    var ran: Int
    var outcome: String

    def __init__(out self):
        self.ran = 0
        self.outcome = String()


@fieldwise_init
struct Item(Copyable):
    var id: Int
    var name: String


@fieldwise_init
struct Note(Copyable):
    var text: String


struct SlowItem(AsyncRoute):
    comptime Out = Item
    var item_id: Path[Int]
    var seen: State[Seen]

    __async def handle(self) raises -> Item:
        _ = __await sleep_ms(20)
        self.seen[].ran += 1
        if self.item_id.value != 1:
            raise HTTPException(404, "Item not found")
        return Item(self.item_id.value, "pen")


struct Echo(AsyncRoute):
    comptime Out = Note
    comptime status = 201
    var note: Body[Note]

    __async def handle(self) raises -> Note:
        _ = __await sleep_ms(5)
        return Note(String(self.note.value.text, "!"))


struct Wait(AsyncRoute):
    comptime Out = Note
    var req: Request
    var seen: State[Seen]

    __async def handle(self) raises -> Note:
        var st = __await self.req.context().sleep_ms(3000)
        self.seen[].outcome = "cancelled" if st == Status.CANCELLED else "slept"
        return Note("woke")


struct ReadSeen(Route):
    comptime Out = Note
    var seen: State[Seen]

    def handle(self) raises -> Note:
        return Note(String(self.seen[].ran, "|", self.seen[].outcome))


def start() raises -> HttpServer:
    var api = Api[Seen](Seen(), title="Async")
    api.get[SlowItem]("/items/{item_id}")
    api.post[Echo]("/echo")
    api.get[Wait]("/wait")
    api.get[ReadSeen]("/seen")
    return HttpServer.start(api^, "127.0.0.1", 0, workers=1)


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
def take_buf(addr: Int) -> String:
    var p = BufPtr(unsafe_from_address=addr)
    var s = p[].to_string()
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return s


__async def exchange(port: Int, p: Int, n: Int) -> String:
    """Send the `n` request bytes at `p`; read until the server closes."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(p, n)
    var buf = alloc_buf()
    var deadline = now_ns() + 5_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


__async def leave(port: Int, p: Int, n: Int) -> Int:
    """Send the request, then close after 100 ms without reading."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return 1
    _ = __await c.stream.write_all(p, n)
    _ = __await sleep_ms(100)
    c.stream.close()
    return 0


def run(port: Int, req: String) -> String:
    var rt = Runtime()
    var s = rt.block_on(exchange(port, Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    return s


def body(resp: String) -> String:
    var at = resp.find("\r\n\r\n")
    return String(resp[byte = at + 4 :]) if at >= 0 else resp


def test_async_routes() raises:
    var server = start()
    var p = server.port()
    var ok = run(p, "GET /items/1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var missing = run(p, "GET /items/2 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var invalid = run(p, "GET /items/x HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var echo = run(p, 'POST /echo HTTP/1.1\r\nHost: t\r\nContent-Type: application/json\r\nContent-Length: 13\r\nConnection: close\r\n\r\n{"text":"hi"}')
    var seen = run(p, "GET /seen HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(ok.startswith("HTTP/1.1 200 ") and body(ok) == '{"id":1,"name":"pen"}', ok)
    assert_true(missing.startswith("HTTP/1.1 404 ") and body(missing) == '{"detail":"Item not found"}', missing)
    assert_true(invalid.startswith("HTTP/1.1 422 ") and '"int_parsing"' in invalid, invalid)
    assert_true(echo.startswith("HTTP/1.1 201 ") and body(echo) == '{"text":"hi!"}', echo)
    assert_equal(body(seen), '{"text":"2|"}')  # the 422 never ran the handler


def test_departure_cancels_the_handler() raises:
    var server = start()
    var p = server.port()
    var req = String("GET /wait HTTP/1.1\r\nHost: t\r\n\r\n")
    var rt = Runtime()
    var t0 = monotonic()
    _ = rt.block_on(leave(p, Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    var seen = String()
    var waited = 0
    while waited < 2000:
        seen = body(run(p, "GET /seen HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"))
        if "cancelled" in seen or "slept" in seen:
            break
        _ = rt.block_on(pause())
        waited += 50
    var elapsed_ms = (monotonic() - t0) // 1_000_000
    server.stop()
    _ = server.join()
    assert_equal(seen, '{"text":"0|cancelled"}')
    assert_true(elapsed_ms < 2000, String(elapsed_ms, " ms"))  # not the 3 s sleep


__async def pause() -> Int:
    _ = __await sleep_ms(50)
    return 0


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
