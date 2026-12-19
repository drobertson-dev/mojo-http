# Notices: one-shot wakes from another thread (runtime/notice.mojo), and the
# executor inbox behind them (`remote_wake`). The posting side runs on real
# native threads.

from std.atomic import Atomic
from std.ffi import c_int, external_call
from std.memory import alloc, Layout
from std.sys import size_of
from std.testing import assert_equal, assert_true, TestSuite
from std.time import sleep

from mojo_http.platform.clock import monotonic_ns
from mojo_http.platform.thread import spawn_thread
from mojo_http.runtime import ExecPtr, Runtime, Status, now_ns, request_stop, sleep_ms, spawn
from mojo_http.runtime.executor import DRIVE_DONE, DRIVE_IDLE, drive_executor
from mojo_http.runtime.notice import Notice, post_notice, post_notice_here, rearm_notice, wait_notice, wait_notice_until


def _notices(n: Int) -> Int:
    """`n` fresh notices, contiguous; their address (kept for the test)."""
    var m = alloc(Layout[Notice](length=n))
    for i in range(n):
        m.unsafe_ptr().unsafe_offset(i).unsafe_write(Notice())
    return Int(m^.unsafe_leak())


def _addr(base: Int, i: Int) -> Int:
    return base + i * size_of[Notice]()


__async def wait_one(addr: Int) -> Int:
    var st = __await wait_notice(addr)
    return 1 if st == Status.OK else 0


def _post_after_20ms(addr: Int):
    sleep(0.02)
    post_notice(addr)


def test_post_from_another_thread() raises:
    var base = _notices(1)
    var rt = Runtime()
    var t = spawn_thread(_post_after_20ms, base)
    assert_equal(rt.block_on(wait_one(base)), 1)
    t.join()


def test_posted_before_the_wait() raises:
    var base = _notices(1)
    post_notice(base)
    post_notice(base)  # a second post does nothing
    var rt = Runtime()
    assert_equal(rt.block_on(wait_one(base)), 1)


comptime N = 20_000


def _post_all(base: Int):
    # As fast as possible, racing the waiter at every step.
    for i in range(N):
        post_notice(_addr(base, i))


__async def wait_in_order(base: Int) -> Int:
    var ok = 0
    var i = 0
    while i < N:
        if __await wait_notice(_addr(base, i)) == Status.OK:
            ok += 1
        i += 1
    return ok


def test_no_lost_wakes_in_a_race() raises:
    var base = _notices(N)
    var rt = Runtime()
    var t = spawn_thread(_post_all, base)
    assert_equal(rt.block_on(wait_in_order(base)), N)
    t.join()


comptime TASKS = 64


def _post_reversed(base: Int):
    sleep(0.01)
    var i = TASKS - 1
    while i >= 0:
        post_notice(_addr(base, i))
        i -= 1


__async def many_waiters(base: Int) -> Int:
    var i = 1
    while i < TASKS:
        spawn(wait_one(_addr(base, i))).detach()
        i += 1
    # A child coroutine is spawned and joined, not awaited directly
    # (docs/ASYNC-ENVELOPE.md).
    var first = spawn(wait_one(_addr(base, 0)))
    return (__await first^.join()) + TASKS - 1


def test_many_tasks_waiting_at_once() raises:
    var base = _notices(TASKS)
    var rt = Runtime()
    var t = spawn_thread(_post_reversed, base)
    # The runtime returns only when every task has finished, so all 64 waits
    # were posted and observed.
    assert_equal(rt.block_on(many_waiters(base)), TASKS)
    t.join()


def _stop_after_20ms(ex: Int):
    sleep(0.02)
    request_stop(ExecPtr(unsafe_from_address=ex))


def test_cancelled_wait_then_late_post() raises:
    var base = _notices(1)
    var rt = Runtime()
    var t = spawn_thread(_stop_after_20ms, Int(rt.executor()))
    assert_equal(rt.block_on(wait_one(base)), 0)
    t.join()
    post_notice(base)  # wakes nothing: the task is gone, its token stale
    assert_true(Pointer[Notice, MutUntrackedOrigin](unsafe_from_address=base)[].posted())


__async def wait_for(addr: Int, ms: Int) -> Int:
    """The status of a wait with a deadline `ms` from now (-1: none)."""
    var st = __await wait_notice_until(addr, now_ns() + ms * 1_000_000 if ms >= 0 else -1)
    return st.code


__async def wait_past(addr: Int) -> Int:
    var st = __await wait_notice_until(addr, now_ns() - 1)
    return st.code


def test_deadline_before_a_late_post() raises:
    var base = _notices(2)
    var rt = Runtime()
    # Posted in time: OK.
    var t = spawn_thread(_post_after_20ms, base)
    assert_equal(rt.block_on(wait_for(base, 2000)), Status.OK.code)
    t.join()
    # Not posted in time: TIMED_OUT, the wait withdrawn, so the late post
    # wakes nothing and the next wait on a fresh notice is unaffected.
    var late = _addr(base, 1)
    var t2 = spawn_thread(_post_after_20ms, late)
    assert_equal(rt.block_on(wait_for(late, 1)), Status.TIMED_OUT.code)
    t2.join()
    assert_true(Pointer[Notice, MutUntrackedOrigin](unsafe_from_address=late)[].posted())
    # A deadline already past times out at once; a posted notice is OK
    # whatever the deadline.
    var past = _notices(1)
    assert_equal(rt.block_on(wait_past(past)), Status.TIMED_OUT.code)
    post_notice(past)
    assert_equal(rt.block_on(wait_past(past)), Status.OK.code)


# ------------------------------------------- driven executors (inline mode)


__async def nap() -> Int:
    _ = __await sleep_ms(20)
    return 7


def test_driven_executor_runs_by_its_delays() raises:
    var rt = Runtime()
    var h = rt.spawn(nap())
    var d = drive_executor(rt.executor())
    assert_true(d > 0 and d <= 20_000_000, String("first delay ", d))
    var turns = 0
    while d != DRIVE_DONE and turns < 100:
        sleep(Float64(max(d, 0)) / 1e9)
        d = drive_executor(rt.executor())
        turns += 1
    assert_equal(d, DRIVE_DONE)
    assert_equal(h^._take(), 7)
    _ = rt.executor()  # the runtime outlives the handle's task record


def test_post_here_wakes_a_driven_task() raises:
    var base = _notices(1)
    var rt = Runtime()
    var h = rt.spawn(wait_one(base))
    # Parked on the notice: no timer, nothing ready.
    assert_equal(drive_executor(rt.executor()), DRIVE_IDLE)
    post_notice_here(base)
    assert_equal(drive_executor(rt.executor()), DRIVE_DONE)
    assert_equal(h^._take(), 1)
    _ = rt.executor()


comptime REPOSTS = 20000


struct _Rearmed(Movable):
    """One notice, posted many times, and a count of what the posts mean."""

    var notice: Notice
    var count: Atomic[Int]

    def __init__(out self):
        self.notice = Notice()
        self.count = Atomic[Int](0)


comptime _RearmedPtr = Pointer[_Rearmed, MutUntrackedOrigin]


def _count_and_post(addr: Int):
    # As a stream's other side does: say what happened, then post.
    var p = _RearmedPtr(unsafe_from_address=addr)
    for _ in range(REPOSTS):
        _ = p[].count.fetch_add(1)
        post_notice(Int(Pointer(to=p[].notice)))


__async def wait_rearmed(addr: Int) -> Int:
    """Wait, rearm, then read: until every post is seen. A lost post would
    leave it waiting."""
    var p = _RearmedPtr(unsafe_from_address=addr)
    var n = Int(Pointer(to=p[].notice))
    while True:
        if __await wait_notice(n) != Status.OK:
            return -1
        rearm_notice(n)
        if p[].count.load() >= REPOSTS:
            return 1


def test_rearmed_notice_loses_no_post() raises:
    var m = alloc(Layout[_Rearmed].single())
    m.unsafe_ptr().unsafe_write(_Rearmed())
    var addr = Int(m^.unsafe_leak())
    var rt = Runtime()
    var t = spawn_thread(_count_and_post, addr)
    assert_equal(rt.block_on(wait_rearmed(addr)), 1)
    t.join()


comptime BURSTS = 20_000
comptime BURST = 2


struct _Bursts(Movable):
    """One notice, posted in bursts; what the waiter has seen of the count;
    and how many bursts it was not told of."""

    var notice: Notice
    var count: Atomic[Int]
    var seen: Atomic[Int]
    var lost: Atomic[Int]

    def __init__(out self):
        self.notice = Notice()
        self.count = Atomic[Int](0)
        self.seen = Atomic[Int](0)
        self.lost = Atomic[Int](0)


comptime _BurstsPtr = Pointer[_Bursts, MutUntrackedOrigin]


def _post_in_bursts(addr: Int):
    # Two posts in a row, the second while the waiter is on its way from the
    # first (rearming, reading the count); then wait for the waiter to have
    # seen both. One it hasn't seen in 50 ms it will never see: it is parked,
    # and the post that told of it is spent. Count that, and wake it.
    var p = _BurstsPtr(unsafe_from_address=addr)
    var n = Int(Pointer(to=p[].notice))
    for r in range(BURSTS):
        for _ in range(BURST):
            _ = p[].count.fetch_add(1)
            post_notice(n)
        var since = monotonic_ns()
        var spins = 0
        while p[].seen.load() < (r + 1) * BURST:
            spins += 1
            if spins % 64 == 0:
                _ = external_call["sched_yield", c_int]()
            if spins % 4096 == 0 and monotonic_ns() - since > 50_000_000:
                _ = p[].lost.fetch_add(1)
                post_notice(n)
                since = monotonic_ns()


__async def see_bursts(addr: Int) -> Int:
    var p = _BurstsPtr(unsafe_from_address=addr)
    var n = Int(Pointer(to=p[].notice))
    while True:
        if __await wait_notice(n) != Status.OK:
            return -1
        rearm_notice(n)
        var c = p[].count.load()
        p[].seen.store(c)
        if c >= BURSTS * BURST:
            return 1


def test_rearmed_notice_is_told_of_every_burst() raises:
    """The waiter makes the notice idle and then reads the count; the poster
    raises the count and then reads the notice's state. Without a full
    barrier between each side's write and its read, both read what was
    there before, about once in a thousand bursts on x86-64: the post is
    taken for one already delivered, and the waiter parks with the count
    unread. (`test_rearmed_notice_loses_no_post` hangs on that only when
    it happens to its last post.)"""
    var m = alloc(Layout[_Bursts].single())
    m.unsafe_ptr().unsafe_write(_Bursts())
    var addr = Int(m^.unsafe_leak())
    var rt = Runtime()
    var t = spawn_thread(_post_in_bursts, addr)
    assert_equal(rt.block_on(see_bursts(addr)), 1)
    t.join()
    assert_equal(_BurstsPtr(unsafe_from_address=addr)[].lost.load(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
