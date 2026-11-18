# A worker's clock (mojo_http/platform/clock.mojo): the monotonic clock as an executor's
# turn reads it, from the processor's counter where the build has one and the kernel
# trusts it, and the system's clock everywhere else. Either way it stays with the
# system's and never goes back.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.platform.clock import WorkerClock, counter_trusted, has_counter, monotonic_ns

comptime _SLACK_NS = 200_000
"""How far the two clocks may stand apart here: a rate's error over a second is a
tenth of this at most."""


def _stays_with_the_system(mut c: WorkerClock, for_ns: Int) raises:
    """Read `c` between two readings of the system's clock, again and again: each
    reading falls between them (give or take `_SLACK_NS`), and none before the last."""
    var until = monotonic_ns() + for_ns
    var last = 0
    while True:
        var before = monotonic_ns()
        var t = c.now()
        var after = monotonic_ns()
        assert_true(t >= last, String("went back by ", last - t, " ns"))
        assert_true(t >= before - _SLACK_NS, String("behind the system's clock by ", before - t, " ns"))
        assert_true(t <= after + _SLACK_NS, String("ahead of the system's clock by ", t - after, " ns"))
        last = t
        if after >= until:
            break


def test_a_workers_clock_stays_with_the_systems() raises:
    var c = WorkerClock(counter_trusted())
    _stays_with_the_system(c, 300_000_000)


def test_a_counter_serves_between_looks_at_the_systems_clock() raises:
    # Trusted whatever the kernel keeps time by: the counter is read wherever the
    # build has one, and nowhere else.
    var c = WorkerClock(True)
    var until = monotonic_ns() + 3_000_000_000
    while has_counter() and c.span == 0 and monotonic_ns() < until:
        _ = c.now()
    assert_equal(c.span != 0, has_counter())
    _stays_with_the_system(c, 300_000_000)
    if has_counter():
        # Past the span the system's clock is read again, and the rate measured anew.
        var rate = c.rate
        c.base_count -= c.span
        c.base_ns -= 1_000_000_000
        _stays_with_the_system(c, 1_000_000)
        assert_true(c.span != 0 and abs(c.rate - rate) * 2000 <= rate)


def test_a_clock_not_trusted_reads_the_systems() raises:
    var c = WorkerClock(False)
    for _ in range(1000):
        _ = c.now()
    assert_equal(c.span, 0)
    _stays_with_the_system(c, 20_000_000)


def test_a_counter_that_changes_its_rate_is_left_alone() raises:
    if not has_counter():
        return
    var c = WorkerClock(True)
    var until = monotonic_ns() + 3_000_000_000
    while c.span == 0 and monotonic_ns() < until:
        _ = c.now()
    assert_true(c.span != 0)
    for strike in range(3):
        # A base a second back by the system's clock and only half as far back by
        # the counter: twice the rate there was.
        assert_true(c.trusted)
        var back = c.span if c.span != 0 else 3_000_000_000
        c.base_ns = monotonic_ns() - 1_000_000_000
        c.base_count -= back // 2
        c.span = 0
        _stays_with_the_system(c, 1_000_000)
        if strike < 2:
            # Measured again from here before it's used again.
            assert_equal(c.rate, 0)
            while c.span == 0 and monotonic_ns() < until + 3_000_000_000:
                _ = c.now()
            assert_true(c.span != 0)
    assert_true(not c.trusted)
    _stays_with_the_system(c, 20_000_000)
    assert_equal(c.span, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
