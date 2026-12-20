# The memory budget (`ServerConfig.memory_budget`): when what the container holds passes
# it, the connections holding the most are closed, heaviest first, and the small ones go
# on being answered.

from std.atomic import Atomic, Ordering
from std.os import getenv
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.net import connect
from mojo_http.platform.memory import MemoryGauge
from mojo_http.tls.session import TlsConn, tls_held
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn

comptime _MIB = 1024 * 1024
comptime _HOARDERS = 40
"""Hoarders of the first wave, where the budget is passed."""
comptime _LATER = 20
"""Hoarders of the second."""
comptime _EACH = 3 * _MIB
"""What each hoarder sends of the body it declares, and so what the server holds for it."""
comptime _APART_MS = 25
"""How far apart the hoarders start where the test counts how many were shed. The server
compares what is held with the budget every 50 ms, every 10 ms close to it, and sheds
down to the budget less an eighth of what it leaves the connections. Started together,
all of them have sent everything before it looks once: it then finds several times the
budget held and is right to close nearly all of them, and in a container, where the
kernel's socket buffers are in the count, all of them in some runs. Apart, a look finds
a few more than the budget has room for."""
comptime _BALLAST = 768 * _MIB
"""What the test holds itself before the server starts, as an application holds its own
data, where there is room for it: seven times what the budget leaves the hoarders, and
more. A shed that counted its target from the whole budget, not from what the
connections can give back, would aim under what is held with no connection at all, and
close every hoarder at the first crossing. (A test that held nothing passed with that
fault, and failed in a container where other processes held as much.)"""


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
    var sent: Atomic[Int]
    """Hoarders that have sent all they send, or been cut off before."""
    var first: Atomic[Int]
    """`dropped` when the first wave had all been sent, before the second began."""
    var peak: Atomic[Int]
    """The most the gauge read at any of the scenario's rounds, in bytes."""

    def __init__(out self):
        self.dropped = Atomic[Int](0)
        self.answered = Atomic[Int](0)
        self.small_ok = Atomic[Int](0)
        self.small_bad = Atomic[Int](0)
        self.done = Atomic[Int](0)
        self.sent = Atomic[Int](0)
        self.first = Atomic[Int](0)
        self.peak = Atomic[Int](0)


comptime TallyPtr = Pointer[Tally, MutUntrackedOrigin]


__async def hoard(port: Int, tally: Int, after_ms: Int) -> Int:
    """After `after_ms`: declare 8 MiB to a handler that takes its body whole, send 3 MiB
    of it, and wait."""
    var t = TallyPtr(unsafe_from_address=tally)
    if after_ms > 0:
        _ = __await sleep_ms(after_ms)
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        _ = t[].sent.fetch_add(1)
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
    _ = t[].sent.fetch_add(1)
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
def start_hoarders(port: Int, tally: Int, count: Int, apart_ms: Int):
    for k in range(count):
        spawn(hoard(port, tally, k * apart_ms)).detach()


__async def scenario(port: Int, tally: Int, count: Int, apart_ms: Int, later: Int) -> Int:
    """`count` hoarders `apart_ms` apart; once they have sent all they send, `later`
    more; and an ordinary request every 100 ms until all are done. What is held is read at
    each of those, and the most of it kept."""
    var t = TallyPtr(unsafe_from_address=tally)
    var gauge = MemoryGauge()
    start_hoarders(port, tally, count, apart_ms)
    var waiting = later
    var rounds = 0
    while t[].done.load() < count + later and rounds < 120:
        _ = __await small(port, tally)
        t[].peak.store(max(t[].peak.load(), gauge.held()))
        if waiting > 0 and t[].sent.load() >= count:
            t[].first.store(t[].dropped.load())
            start_hoarders(port, tally, waiting, apart_ms)
            waiting = 0
        _ = __await sleep_ms(100)
        rounds += 1
    return 0


def test_past_the_budget_the_heaviest_connections_are_shed() raises:
    var gauge = MemoryGauge()
    if gauge.limit == 0:
        return  # nothing to measure with here: no budget is kept
    var config = ServerConfig.default()
    config.max_body = 16 * _MIB
    var ballast = List[UInt8]()
    if gauge.limit - gauge.held() >= 2 * _BALLAST + 512 * _MIB:
        ballast = List[UInt8](length=_BALLAST, fill=1)
    # Room for all of the first wave but five.
    var before = gauge.held()
    config.memory_budget = before + _HOARDERS * _EACH * 7 // 8
    var r = Router()
    r.get("/", hello)
    r.post("/sink", sink)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1, config=config)
    var tally = Tally()
    var rt = Runtime()
    _ = rt.block_on(scenario(server.port(), Int(Pointer(to=tally)), _HOARDERS, _APART_MS, _LATER))
    _ = rt^
    var stats = server.stats()
    server.stop()
    _ = server.join()
    var kept = len(ballast)
    _ = ballast^
    var dropped = tally.dropped.load()
    var first = tally.first.load()
    var peak = tally.peak.load()
    var note = String(
        "shed ", stats.shed, ", dropped ", dropped, ", ", first, " of them in the first wave, answered ", tally.answered.load(),
        ", small ok ", tally.small_ok.load(), " bad ", tally.small_bad.load(), ", held ", before // _MIB, " MiB (",
        kept // _MIB, " of them the test's own), ", peak // _MIB, " at the most, budget ", config.memory_budget // _MIB,
    )
    # Some went, and those that went are the ones the server counted.
    assert_true(stats.shed >= 1, note)
    assert_equal(dropped, stats.shed, note)
    # The ordinary requests were answered all along.
    assert_equal(tally.small_bad.load(), 0, note)
    assert_true(tally.small_ok.load() >= 5, note)
    if getenv("ASAN_OPTIONS").byte_length() > 0:
        # The rest cannot be asked under the sanitizer, whose allocator keeps what is
        # freed, so that the count only climbs: what the test checks there is that
        # shedding touches nothing it should not.
        return
    # No more than it took. The first wave passed the budget by five hoarders at the
    # most, whenever the server came to look: closing a dozen brings what is held down
    # to the budget less an eighth of the hoarders' room in it, and nothing asks for
    # three quarters of them, however much was held before the first of them came.
    assert_true(first < _HOARDERS * 3 // 4, note)
    # And what a shed connection held was freed when it was shed. The second wave came
    # to a server at its budget: each of its hoarders was given what a shed one had
    # held, and the count stayed near the budget (past it by the pages the allocator
    # keeps and by what arrives between two looks). Had that memory stayed with the
    # closed connections, the count would have climbed by all the second wave brought.
    assert_true(peak < before + (_HOARDERS + _LATER) * _EACH * 5 // 6, note)


def test_under_the_budget_nothing_is_shed() raises:
    var config = ServerConfig.default()
    config.max_body = 16 * _MIB
    var r = Router()
    r.get("/", hello)
    r.post("/sink", sink)
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1, config=config)
    var tally = Tally()
    var rt = Runtime()
    _ = rt.block_on(scenario(server.port(), Int(Pointer(to=tally)), 30, 0, 0))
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
    # Four ready bytes, a two-byte tail and three more bytes of input.
    session.rx.append_str("fghi..abc")
    session.plain_left = 4
    session.plain_tail = 2
    session.hs.append_str("de")
    session.tx.append_str("jklmn")
    session.pending = 3
    assert_equal(tls_held(state), 14)
    session.consume_plain(2)
    session.tx.clear()
    assert_equal(tls_held(state), 7)
    session.consume_plain(2)
    assert_equal(tls_held(state), 5)
    assert_equal(session.rx.to_string(), "abc")
    _ = session^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
