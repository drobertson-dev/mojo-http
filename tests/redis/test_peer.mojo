# The Redis client (mojo_http/redis/client.mojo) against a server that
# sends a reply the slow way. The server is a peer on loopback, in this
# process: it waits for the client's command, sends most of a large array
# at once, and then the rest an element at a time.
#
# A reply that hasn't all arrived is measured again when more has. What
# is asserted is a count, not a time: the bytes the connection's scan
# went over (`ReplyScan.looked`) against the bytes the peer sent. A
# client that measures the reply from its first byte at every read goes
# over it hundreds of times.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.outcome import TaskOutcome
from mojo_http.net import SharedListener
from mojo_http.redis import R_ARRAY, Redis, Reply
from mojo_http.redis.client import _conn, _slot, _worker
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn

comptime ELEMENTS = 100_000
"""The array's elements, each a bulk string of one byte (seven bytes)."""
comptime PIECES = 200
"""How many of them come one at a time, after the rest."""


struct Told(Movable):
    var first: List[UInt8]
    """The array's header and all but the last PIECES elements."""
    var one: List[UInt8]
    """An element."""
    var sent: Int
    """The bytes the peer sent."""
    var asked: Int
    """The bytes of the client's command the peer read."""
    var parts: Int
    """The reply's elements, as the client gave it (-1: no reply)."""
    var looked: Int
    """What the connection's scan went over."""

    def __init__(out self):
        self.first = List[UInt8]()
        self.one = List[UInt8]("$1\r\nx\r\n".as_bytes())
        self.sent = 0
        self.asked = 0
        self.parts = -1
        self.looked = -1


comptime ToldPtr = Pointer[Told, MutUntrackedOrigin]


@no_inline
def _first(at: Int) -> Int:
    return Int(ToldPtr(unsafe_from_address=at)[].first.unsafe_ptr())


@no_inline
def _first_len(at: Int) -> Int:
    return len(ToldPtr(unsafe_from_address=at)[].first)


@no_inline
def _one(at: Int) -> Int:
    return Int(ToldPtr(unsafe_from_address=at)[].one.unsafe_ptr())


@no_inline
def _one_len(at: Int) -> Int:
    return len(ToldPtr(unsafe_from_address=at)[].one)


@no_inline
def _sent(at: Int, n: Int):
    ToldPtr(unsafe_from_address=at)[].sent += n


@no_inline
def _asked(at: Int, n: Int) -> Int:
    ToldPtr(unsafe_from_address=at)[].asked += n
    return ToldPtr(unsafe_from_address=at)[].asked


__async def peer(shared: SharedListener, at: Int) -> Int:
    """Take one connection, wait for a command (`GET k`, 20 bytes), and
    answer it: most of the array, then an element every two milliseconds,
    so that each comes to the client by itself."""
    var l = shared.attach()
    var a = __await l.accept()
    l.close()
    if not a.ok():
        return -1
    var room = List[UInt8](length=4096, fill=0)
    var buf = Int(room.unsafe_ptr())
    var got = 0
    while got < 20:
        var r = __await a.stream.read_until(buf, 4096, now_ns() + 5_000_000_000)
        if not r.ok() or r.n == 0:
            a.stream.close()
            _ = room^
            return -1
        got = _asked(at, r.n)
    var w = __await a.stream.write_all(_first(at), _first_len(at))
    if w.ok():
        _sent(at, _first_len(at))
    var i = 0
    while w.ok() and i < PIECES:
        _ = __await sleep_ms(2)
        w = __await a.stream.write_all(_one(at), _one_len(at))
        if w.ok():
            _sent(at, _one_len(at))
        i += 1
    # The client has its reply before the connection goes.
    _ = __await a.stream.read_until(buf, 4096, now_ns() + 5_000_000_000)
    a.stream.close()
    _ = room^
    return 0


comptime _Db = Pointer[Redis, MutUntrackedOrigin]


@no_inline
def _looked(db: Int) -> Int:
    """What the scans of this worker's connections to the server have
    gone over, in all."""
    var w = _slot(_Db(unsafe_from_address=db)[]._shared)
    if w == 0:
        return -1
    var total = 0
    for i in range(len(_worker(w)[].conns)):
        total += _conn(_worker(w)[].conns[i])[].scan.looked
    return total


@no_inline
def _ended(at: Int, db: Int, var o: TaskOutcome[Reply]):
    var t = ToldPtr(unsafe_from_address=at)
    if o.is_success():
        var reply = o.take_value()
        t[].parts = reply.len() if reply.kind() == R_ARRAY else -2
    t[].looked = _looked(db)


__async def one_get(l: SharedListener, db: Int, at: Int) -> Int:
    var playing = spawn(peer(l, at))
    var o = __await _Db(unsafe_from_address=db)[].get("k", now_ns() + 30_000_000_000)
    _ended(at, db, o^)
    _Db(unsafe_from_address=db)[].close()
    _ = __await playing^.join()
    return 0


def test_a_reply_that_trickles_in_is_measured_once_by_the_client() raises:
    var told = Told()
    told.first.extend(String("*", ELEMENTS, "\r\n").as_bytes())
    for _ in range(ELEMENTS - PIECES):
        told.first.extend(Span(told.one))
    var l = SharedListener.bind("127.0.0.1", 0)
    var db = Redis(String("redis://127.0.0.1:", l.local_port()), max_conns=1)
    var rt = Runtime()
    _ = rt.block_on(one_get(l, Int(Pointer(to=db)), Int(Pointer(to=told))))
    l.close()
    _ = db  # lint: ok
    assert_equal(told.asked, 20)
    assert_equal(told.sent, len(told.first) + PIECES * len(told.one))
    assert_equal(told.parts, ELEMENTS)
    # The connection's own scan measured the reply: every byte of it...
    assert_true(told.looked >= told.sent, String("the connection's scan went over ", told.looked, " bytes of the ", told.sent, " sent"))
    # ...and not again for each piece: only the element that hadn't all
    # come is gone over a second time (at most one for each read, and
    # each read here brought an element or more).
    assert_true(
        told.looked <= 2 * told.sent + 64, String("the connection's scan went over ", told.looked, " bytes for the ", told.sent, " sent")
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
