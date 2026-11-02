# Dependencies with inputs (mojo_http/api/api.mojo), beyond the FastAPI
# suite (tests/api/api_check.py --suite deps): HTTPException's fields and
# detail carried intact through the error's text; a dependency's plain
# error is a 500; and a client that leaves cancelling an AsyncResolver two
# levels down, at its wait, so the route's handler never runs.

from std.testing import assert_equal, assert_true, TestSuite
from std.time import monotonic

from mojo_http.api import Api, AsyncResolver, Depends, HTTPException, Request, Resolver, Route, State
from mojo_http.http import HttpServer
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.runtime import Runtime, Status, now_ns, sleep_ms

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


@fieldwise_init
struct Seen(Copyable, Defaultable):
    var ran: Int

    def __init__(out self):
        self.ran = 0


@fieldwise_init
struct Note(Copyable):
    var text: String


struct Refuse(Route):
    comptime Out = Note

    def handle(self) raises -> Note:
        raise HTTPException(401, "no: 3 tries, 0 left", headers=[("WWW-Authenticate", 'Bearer realm="a b:c"'), ("X-Count", "12:3")])


struct Broken(Resolver):
    comptime Out = Int

    def resolve(self) raises -> Int:
        raise Error("the pool is empty")


struct UsesBroken(Route):
    comptime Out = Note
    var n: Depends[Broken]

    def handle(self) raises -> Note:
        return Note("ran")


struct Patience(AsyncResolver):
    """Waits 3 s on the request's context; writes the outcome to the Int at
    the address in X-Seen (the test's): 1 cancelled, 2 slept."""

    comptime Out = Bool
    var req: Request

    __async def resolve(self) raises -> Bool:
        var st = __await self.req.context().sleep_ms(3000)
        # Parsed after the wait (the envelope's rule 12).
        record(seen_at(self.req), st == Status.CANCELLED)
        return True


struct Outer(Resolver):
    """A synchronous dependency over the waiting one."""

    comptime Out = Bool
    var waited: Depends[Patience]

    def resolve(self) raises -> Bool:
        return self.waited.value


struct Patient(Route):
    comptime Out = Note
    var outer: Depends[Outer]
    var seen: State[Seen]

    def handle(self) raises -> Note:
        self.seen[].ran += 1
        return Note("done")


struct ReadSeen(Route):
    comptime Out = Note
    var seen: State[Seen]

    def handle(self) raises -> Note:
        return Note(String(self.seen[].ran))


@no_inline
def seen_at(req: Request) raises -> Int:
    return Int(String(req.header("x-seen")))


@no_inline
def record(at: Int, cancelled: Bool):
    Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at)[] = 1 if cancelled else 2


def start() raises -> HttpServer:
    var api = Api[Seen](Seen(), title="Dependencies")
    api.get[Refuse]("/refuse")
    api.get[UsesBroken]("/broken")
    api.get[Patient]("/patient")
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


def header(resp: String, name: String) -> String:
    var at = resp.find(String("\r\n", name, ": "))
    if at < 0:
        return String()
    var start = at + 4 + name.byte_length()
    return String(resp[byte = start : resp.find("\r\n", start)])


def test_exception_fields() raises:
    var server = start()
    var resp = run(server.port(), "GET /refuse HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 401 "), resp)
    assert_equal(header(resp, "WWW-Authenticate"), 'Bearer realm="a b:c"')
    assert_equal(header(resp, "X-Count"), "12:3")
    assert_equal(body(resp), '{"detail":"no: 3 tries, 0 left"}')


def test_plain_error_is_a_500() raises:
    var server = start()
    var resp = run(server.port(), "GET /broken HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 500 "), resp)
    assert_equal(body(resp), "Internal Server Error")


def test_departure_cancels_a_nested_resolver() raises:
    var server = start()
    var p = server.port()
    var flag: List[Int] = [0]
    var req = String("GET /patient HTTP/1.1\r\nHost: t\r\nX-Seen: ", Int(flag.unsafe_ptr()), "\r\n\r\n")
    var rt = Runtime()
    var t0 = monotonic()
    _ = rt.block_on(leave(p, Int(req.unsafe_ptr()), req.byte_length()))
    _ = req
    var waited = 0
    while waited < 2000 and outcome(flag) == 0:
        _ = rt.block_on(pause())
        waited += 50
    var elapsed_ms = (monotonic() - t0) // 1_000_000
    var seen = body(run(p, "GET /seen HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"))
    server.stop()
    _ = server.join()
    assert_equal(outcome(flag), 1)  # cancelled, not slept
    assert_equal(seen, '{"text":"0"}')  # and the handler never ran
    assert_true(elapsed_ms < 2000, String(elapsed_ms, " ms"))


@no_inline
def outcome(flag: List[Int]) -> Int:
    return flag.unsafe_ptr().unsafe_load[volatile=True]()


__async def pause() -> Int:
    _ = __await sleep_ms(50)
    return 0


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
