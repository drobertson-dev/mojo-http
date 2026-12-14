# The memory budget (`ServerConfig.memory_budget`): when what the container holds passes
# it, the connections holding the most are closed, heaviest first, and the small ones go
# on being answered.

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.os import getenv
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.net import connect
from mojo_http.platform.memory import MemoryGauge
from mojo_http.tls.session import TlsConn, tls_held
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn

comptime _MIB = 1024 * 1024
comptime _HOARDERS = 30
comptime _EACH = 3 * _MIB
"""What each hoarder sends of the body it declares, and so what the server holds for it."""


def hello(req: Request, res: Response):
    res.text("Hello")


def sink(req: Request, res: Response):
    res.text(String(req.body().byte_length()))


struct Tally(Movable):
    var dropped: Atomic[Int]
    """Hoarders whose connection ended with no response: shed."""
    var answered: Atomic[Int]
    """Hoarders that got a response, of any status."""
    var small_ok: Atomic[Int]
    var small_bad: Atomic[Int]
    var done: Atomic[Int]

    def __init__(out self):
        self.dropped = Atomic[Int](0)
        self.answered = Atomic[Int](0)
        self.small_ok = Atomic[Int](0)
        self.small_bad = Atomic[Int](0)
        self.done = Atomic[Int](0)


comptime TallyPtr = Pointer[Tally, MutUntrackedOrigin]


__async def hoard(port: Int, tally: Int) -> Int:
    """Declare 8 MiB to a handler that takes its body whole, send 3 MiB of it, and wait."""
    var t = TallyPtr(unsafe_from_address=tally)
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        _ = t[].done.fetch_add(1)
        return 1
    var head = String("POST /sink HTTP/1.1\r\nHost: t\r\nContent-Length: ", 8 * _MIB, "\r\n\r\n")
    var hp = Int(head.unsafe_ptr())
    var hn = head.byte_length()
    _ = __await c.stream.write_all(hp, hn)
    var piece = List[UInt8](length=64 * 1024, fill=120)
    var pp = Int(piece.unsafe_ptr())
    var sent = 0
    var alive = True
    while sent < _EACH and alive:
        var w = __await c.stream.write_all(pp, 64 * 1024)
        alive = w.ok()
        sent += 64 * 1024
    var got = List[UInt8](length=256, fill=0)
    var gp = Int(got.unsafe_ptr())
    var r = __await c.stream.read_until(gp, 256, now_ns() + 4_000_000_000)
    if r.ok() and r.n > 0:
        _ = t[].answered.fetch_add(1)
    elif r.err == -3:  # ERR_TIMED_OUT
        pass  # still held when the test ended: neither shed nor answered
    else:
        _ = t[].dropped.fetch_add(1)
    c.stream.close()
    _ = head^
    _ = piece^
    _ = got^
    _ = t[].done.fetch_add(1)
    return 0


__async def small(port: Int, tally: Int) -> Int:
    """An ordinary request on a connection of its own: it is to be answered throughout."""
    var t = TallyPtr(unsafe_from_address=tally)
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        _ = t[].small_bad.fetch_add(1)
        return 1
    var req = String("GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var rp = Int(req.unsafe_ptr())
    var rn = req.byte_length()
    _ = __await c.stream.write_all(rp, rn)
    var got = List[UInt8](length=256, fill=0)
    var gp = Int(got.unsafe_ptr())
    var r = __await c.stream.read_until(gp, 256, now_ns() + 2_000_000_000)
    # "HTTP/1.1 200": the status is at bytes 9 to 11.
    if r.ok() and r.n >= 12 and got[9] == UInt8(50) and got[10] == UInt8(48) and got[11] == UInt8(48):
        _ = t[].small_ok.fetch_add(1)
    else:
        _ = t[].small_bad.fetch_add(1)
    c.stream.close()
    _ = req^
    _ = got^
    return 0


@no_inline
def start_hoarders(port: Int, tally: Int):
    for _ in range(_HOARDERS):
        spawn(hoard(port, tally)).detach()


__async def scenario(port: Int, tally: Int) -> Int:
    var t = TallyPtr(unsafe_from_address=tally)
    start_hoarders(port, tally)
    var rounds = 0
    while t[].done.load() < _HOARDERS and rounds < 60:
        _ = __await small(port, tally)
        _ = __await sleep_ms(100)
        rounds += 1
    return 0


def settled(mut gauge: MemoryGauge, under: Int) -> Int:
    """What the process holds once the memory its closed connections had has gone back:
    read until it is less than `under`, for five seconds at most. The runtime's allocator
    returns freed pages to the kernel on its own schedule, usually at once and sometimes a
    second or two behind the frees, and the gauge reads the kernel's count."""
    var held = 0
    for _ in range(100):
        held = gauge.held()
        if held < under:
            break
        _ = external_call["usleep", c_int](c_int(50_000))
    return held


def test_past_the_budget_the_heaviest_connections_are_shed() raises:
    var gauge = MemoryGauge()
    if gauge.limit == 0:
        return  # nothing to measure with here: no budget is kept
    var config = ServerConfig.default()
    config.max_body = 16 * _MIB
    # Room for a third of what the hoarders will bring between them.
    var before = gauge.held()
    config.memory_budget = before + _HOARDERS * _EACH // 3
    var r = Router()
    r.get("/", hello)
    r.post("/sink", sink)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1, config=config)
    var tally = Tally()
    var rt = Runtime()
    _ = rt.block_on(scenario(server.port(), Int(Pointer(to=tally))))
    _ = rt^
    var stats = server.stats()
    # Under the sanitizer nothing freed goes back (its allocator holds it), so what the
    # gauge reads does not come down, and it is read once, for the note.
    var sanitized = getenv("ASAN_OPTIONS").byte_length() > 0
    var after = 0
    if sanitized:
        after = gauge.held()
    else:
        after = settled(gauge, config.memory_budget)
    server.stop()
    _ = server.join()
    var dropped = tally.dropped.load()
    var note = String(
        "shed ", stats.shed, ", dropped ", dropped, ", answered ", tally.answered.load(), ", small ok ", tally.small_ok.load(),
        " bad ", tally.small_bad.load(), ", held ", before // _MIB, " -> ", after // _MIB, " MiB, budget ", config.memory_budget // _MIB,
    )
    # Some went, and those that went are the ones the server counted.
    assert_true(stats.shed >= 1, note)
    assert_equal(dropped, stats.shed, note)
    assert_equal(tally.small_bad.load(), 0, note)
    if sanitized:
        # The rest cannot be asked there: what the test checks under the sanitizer is
        # that shedding touches nothing it should not.
        return
    # Not one more than it took: with room for a third, at least a few were left alone.
    assert_true(stats.shed < _HOARDERS, note)
    # The ordinary requests were answered all along.
    assert_true(tally.small_ok.load() >= 5, note)
    assert_equal(tally.small_bad.load(), 0, note)
    # And the memory came back under the budget.
    assert_true(after < config.memory_budget, note)


def test_under_the_budget_nothing_is_shed() raises:
    var config = ServerConfig.default()
    config.max_body = 16 * _MIB
    var r = Router()
    r.get("/", hello)
    r.post("/sink", sink)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1, config=config)
    var tally = Tally()
    var rt = Runtime()
    _ = rt.block_on(scenario(server.port(), Int(Pointer(to=tally))))
    _ = rt^
    var stats = server.stats()
    server.stop()
    _ = server.join()
    assert_equal(stats.shed, 0)
    assert_equal(tally.dropped.load(), 0)
    assert_equal(tally.small_bad.load(), 0)


def test_a_shutdown_at_once_returns() raises:
    # Before a worker has taken a turn, and with nothing ever past the budget: nothing of
    # the budget's is left behind to keep a worker from ending.
    for _ in range(3):
        var r = Router()
        r.get("/", hello)
        var server = HttpServer.start(r^, "127.0.0.1", 0, workers=2)
        server.shutdown(1000)
        _ = server.join()


def test_tls_bytes_follow_use_and_do_not_count_empty_capacity() raises:
    var session = TlsConn(0)
    var state = Int(Pointer(to=session))
    assert_equal(tls_held(0), 0)
    session.rx.reserve(16384)
    session.tx.reserve(16384)
    assert_equal(tls_held(state), 0)
    session.rx.append_str("abc")
    session.hs.append_str("de")
    session.plain.append_str("fghi")
    session.tx.append_str("jklmn")
    session.pending = 3
    assert_equal(tls_held(state), 14)
    session.rx.consume(2)
    session.tx.clear()
    assert_equal(tls_held(state), 7)
    _ = session^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
