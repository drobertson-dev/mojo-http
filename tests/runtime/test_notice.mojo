# Notices: one-shot wakes from another thread (runtime/notice.mojo), and the
# executor inbox behind them (`remote_wake`). The posting side runs on real
# native threads.

from std.memory import alloc, Layout
from std.sys import size_of
from std.testing import assert_equal, assert_true, TestSuite
from std.time import sleep

from mojo_http.platform.thread import spawn_thread
from mojo_http.runtime import ExecPtr, Runtime, Status, request_stop, sleep_ms, spawn
from mojo_http.runtime.executor import DRIVE_DONE, DRIVE_IDLE, drive_executor
from mojo_http.runtime.notice import Notice, post_notice, post_notice_here, wait_notice


def _notices(n: Int) -> Int:
    """`n` fresh notices, contiguous; their address (kept for the test)."""
    var m = alloc(Layout[Notice](count=n))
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
