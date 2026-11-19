# The timer queue (mojo_http/runtime/timer.mojo): FIFO lanes for timers that come in
# deadline order, a heap for the rest, and every pop the earliest of all, by deadline and
# then by when it was pushed.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.runtime.timer import TimerEntry, TimerHeap


def _next(mut x: Int) -> Int:
    x = (x * 1103515245 + 12345) % 2147483648
    return x


def _earliest(entries: List[TimerEntry]) -> Int:
    var best = 0
    for i in range(1, len(entries)):
        if entries[i].before(entries[best]):
            best = i
    return best


def test_every_pop_is_the_earliest() raises:
    var t = TimerHeap()
    var want = List[TimerEntry]()
    var x = 7
    var now = 0
    for i in range(3000):
        now += 1
        var deadline: Int
        if i % 3 == 0:
            deadline = now + 5000  # a read timeout: in order
        elif i % 3 == 1:
            deadline = now + 10  # a fixed sleep: in order
        else:
            deadline = now + _next(x) % 20000  # anything
        t.push(deadline, i, 0)
        want.append(TimerEntry(deadline, i, i, 0))
        if i % 4 == 3:
            var k = _earliest(want)
            var e = t.pop()
            assert_equal(e.deadline, want[k].deadline)
            assert_equal(e.rec, want[k].rec)
            _ = want.pop(k)
    assert_equal(len(t), len(want))
    # Counted, not `while len(want) > 0`: that loop with a `pop(k)` in it does not build
    # under AddressSanitizer on linux-64 (docs/upstream-reports, report 10).
    for _ in range(len(want)):
        var k = _earliest(want)
        assert_equal(t.next_deadline(), want[k].deadline)
        var e = t.pop()
        assert_equal(e.rec, want[k].rec)
        _ = want.pop(k)
    assert_true(t.is_empty())


def test_a_long_lane_lets_go_of_its_front_in_order() raises:
    var t = TimerHeap()
    for i in range(10000):
        t.push(i, i, 0)
    for i in range(9000):
        assert_equal(t.pop().rec, i)
    for i in range(10000, 12000):
        t.push(i, i, 0)
    for i in range(9000, 12000):
        assert_equal(t.pop().rec, i)
    assert_true(t.is_empty())


def _even(e: TimerEntry) -> Bool:
    return e.rec % 2 == 0


def test_compact_keeps_the_live_in_order() raises:
    var t = TimerHeap()
    var x = 3
    for i in range(2000):
        t.push(i if i % 2 == 0 else _next(x) % 4000, i, 0)
    assert_equal(t.compact[_even](), 1000)
    var last = -1
    for _ in range(1000):
        var e = t.pop()
        assert_equal(e.rec % 2, 0)
        assert_true(e.deadline >= last)
        last = e.deadline
    assert_true(t.is_empty())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
