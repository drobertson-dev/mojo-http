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


def test_readings_far_apart_give_no_rate() raises:
    # `_pair` works on any build: it is arithmetic on the readings it is given.
    # A counter of 2.5 for each nanosecond; the second reading 1.5 s after the
    # first: the rate is 0.4 ns a count.
    var near = WorkerClock(True)
    near._pair(1_000_000_000, 5_000_000_000, 20)
    near._pair(2_500_000_000, 8_750_000_000, 20)
    assert_equal(near.rate, 6710886)
    assert_true(near.span != 0)
    # The second reading twenty minutes after the first, as a worker that slept
    # that long gives: no rate from that pair (the shift that makes one would
    # overflow past nine minutes, and gave a twelfth of the rate here: a clock
    # running at a twelfth of its speed until the next look). The pair is the
    # base of the next one.
    var far = WorkerClock(True)
    far._pair(1_000_000_000, 5_000_000_000, 20)
    far._pair(1_201_000_000_000, 3_005_000_000_000, 20)
    assert_equal(far.rate, 0)
    assert_equal(far.span, 0)
    far._pair(1_202_500_000_000, 3_008_750_000_000, 20)
    assert_equal(far.rate, 6710886)
    # With a rate already: it is kept for the next pair to be compared with,
    # nothing is struck, and the system's clock is read until then.
    near._pair(3_602_500_000_000, 9_008_750_000_000, 20)
    assert_equal(near.rate, 6710886)
    assert_equal(near.span, 0)
    assert_equal(near.strikes, 0)
    near._pair(3_604_000_000_000, 9_012_500_000_000, 20)
    assert_equal(near.rate, 6710886)
    assert_true(near.span != 0)
    # Every gap from just under a minute to a day: a rate that is right, or none.
    var gap = 50_000_000_000
    while gap < 86_400_000_000_000:
        var c = WorkerClock(True)
        c._pair(1_000_000_000, 5_000_000_000, 20)
        c._pair(1_000_000_000 + gap, 5_000_000_000 + gap * 5 // 2, 20)
        assert_true(c.rate == 0 or abs(c.rate - 6710886) <= 1, String("gap ", gap, " rate ", c.rate))
        gap += gap // 7
    _ = near^
    _ = far^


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
