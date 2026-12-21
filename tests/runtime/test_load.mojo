# How busy an executor says it is (`measure_load`, `executor_load`): the share of
# each window it was not asleep, published for other threads, and given to a hook
# at each window's end. A server's workers compare these (mojo_http/http/balance.mojo).

from std.memory.alloc import unsafe_alloc
from std.testing import assert_equal, assert_true, TestSuite
from std.time import perf_counter_ns

from mojo_http.platform.clock import monotonic_ns
from mojo_http.runtime import Runtime, current_executor, sleep_ms, yield_now
from mojo_http.runtime.executor import executor_load, measure_load, measure_load_end

comptime IntPtr = Pointer[Int, MutUntrackedOrigin]
comptime WINDOW_NS = 2_000_000


@no_inline
def cells(n: Int) -> Int:
    var p = unsafe_alloc[Int](n)
    for i in range(n):
        p.unsafe_offset(i).unsafe_write(0)
    return Int(p)


@no_inline
def cell(base: Int, i: Int) -> IntPtr:
    return IntPtr(unsafe_from_address=base).unsafe_offset(i)


def noted(base: Int, busy: Int):
    """The hook: counts the windows, and keeps the least and the most busy."""
    var n = cell(base, 0)[]
    cell(base, 0)[] = n + 1
    if n == 0 or busy < cell(base, 1)[]:
        cell(base, 1)[] = busy
    if busy > cell(base, 2)[]:
        cell(base, 2)[] = busy


@no_inline
def begin(base: Int):
    measure_load(current_executor(), WINDOW_NS, noted, base)


@no_inline
def end() -> Int:
    """Stop measuring; what the executor then says of itself."""
    var ex = current_executor()
    var fresh = executor_load(ex, monotonic_ns(), 1_000_000_000)
    measure_load_end(ex)
    return fresh


@no_inline
def spin(ns: Int):
    var until = Int(perf_counter_ns()) + ns
    while Int(perf_counter_ns()) < until:
        pass


__async def working(base: Int) -> Int:
    """Forty milliseconds of work with no wait in them. (A window ends between two of
    the loop's batches of 256 resumptions, never inside one: 800 resumptions are
    three batches and more.)"""
    begin(base)
    var i = 0
    while i < 800:
        spin(50_000)
        _ = __await yield_now()
        i += 1
    return end()


__async def waiting(base: Int) -> Int:
    """Forty milliseconds asleep but for a moment each one."""
    begin(base)
    var i = 0
    while i < 40:
        _ = __await sleep_ms(1)
        i += 1
    return end()


def test_an_executor_that_never_sleeps_is_busy_all_the_time() raises:
    var base = cells(3)
    var rt = Runtime()
    var last = rt.block_on(working(base))
    assert_true(cell(base, 0)[] >= 2, String(cell(base, 0)[], " windows in three batches of 13 ms"))
    assert_equal(cell(base, 1)[], 1000, "a window with no wait in it")
    assert_equal(last, 1000)
    IntPtr(unsafe_from_address=base).unsafe_free()


def test_one_that_mostly_sleeps_is_hardly_busy() raises:
    var base = cells(3)
    var rt = Runtime()
    var last = rt.block_on(waiting(base))
    assert_true(cell(base, 0)[] >= 5, String(cell(base, 0)[], " windows"))
    # (A machine with other work may keep a waking thread waiting: that time counts
    # as busy, as it should. Never most of a window, though.)
    assert_true(cell(base, 1)[] < 300, String("least busy window: ", cell(base, 1)[]))
    assert_true(last < 1000, String("as read at the end: ", last))
    IntPtr(unsafe_from_address=base).unsafe_free()


__async def stale() -> Int:
    """An executor whose figure is older than the reader allows, and which is not
    asleep, is taken for busy: in the middle of a long turn, or not measured."""
    return executor_load(current_executor(), monotonic_ns(), 60_000_000)


def test_an_executor_with_no_figure_is_taken_for_busy() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(stale()), 1000)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
