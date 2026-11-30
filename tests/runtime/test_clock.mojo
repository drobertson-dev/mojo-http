# A worker's clock (mojo_http/platform/clock.mojo): the monotonic clock as an executor's
# turn reads it, from the processor's counter where the build has one and the kernel
# trusts it, and the system's clock everywhere else. Either way it stays with the
# system's and never goes back. And a setting's milliseconds as a time on that clock
# (`ms_to_ns`, `deadline_after`): one too large for it is a time that doesn't come, not
# a sum that wrapped round into the past.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.platform.clock import NEVER_NS, WorkerClock, counter_trusted, deadline_after, has_counter, monotonic_ns, ms_to_ns, scaled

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


def test_a_span_too_long_for_the_clock_is_never() raises:
    # Milliseconds as nanoseconds: exact while the product is within the clock, the
    # clock's end from there on, and the same below nothing.
    var most = NEVER_NS // 1_000_000  # 4,611,686,018,427 ms: 146 years
    assert_equal(NEVER_NS, 4_611_686_018_427_387_904)
    assert_equal(ms_to_ns(0), 0)
    assert_equal(ms_to_ns(1), 1_000_000)
    assert_equal(ms_to_ns(10_000), 10_000_000_000)
    assert_equal(ms_to_ns(most - 1), 4_611_686_018_426_000_000)
    assert_equal(ms_to_ns(most), 4_611_686_018_427_000_000)  # the largest that fits
    assert_equal(ms_to_ns(most + 1), NEVER_NS)  # one past it
    # These are the figures whose product came round to nothing, or to a
    # millisecond or two less than nothing: a timeout that had already passed.
    assert_equal(ms_to_ns(1 << 58), NEVER_NS)
    assert_equal(ms_to_ns(Int.MAX - 1), NEVER_NS)
    assert_equal(ms_to_ns(Int.MAX), NEVER_NS)
    # Less than none stays less than none, by as much, down to the same bound.
    assert_equal(ms_to_ns(-1), -1_000_000)
    assert_equal(ms_to_ns(-most), -4_611_686_018_427_000_000)
    assert_equal(ms_to_ns(-most - 1), -NEVER_NS)
    assert_equal(ms_to_ns(Int.MIN + 1), -NEVER_NS)
    assert_equal(ms_to_ns(Int.MIN), -NEVER_NS)
    # Other units: seconds as milliseconds, seconds and hours as nanoseconds.
    assert_equal(scaled(30, 1000), 30_000)
    assert_equal(scaled(Int.MAX // 1000 + 1, 1000), NEVER_NS)
    assert_equal(scaled(4_611_686_018, 1_000_000_000), 4_611_686_018_000_000_000)
    assert_equal(scaled(4_611_686_019, 1_000_000_000), NEVER_NS)
    assert_equal(scaled(99_999_999, 3600 * 1_000_000_000), NEVER_NS)
    assert_equal(scaled(0, 1), 0)
    assert_equal(scaled(NEVER_NS, 1), NEVER_NS)
    assert_equal(scaled(Int.MAX, 1), NEVER_NS)


def test_a_deadline_past_the_clocks_end_is_never() raises:
    var now = 5_000_000_000
    assert_equal(deadline_after(now, 0), now)
    assert_equal(deadline_after(now, 1), now + 1)
    assert_equal(deadline_after(now, ms_to_ns(10_000)), now + 10_000_000_000)
    assert_equal(deadline_after(now, NEVER_NS - now - 1), NEVER_NS - 1)  # the last sum that fits
    assert_equal(deadline_after(now, NEVER_NS - now), NEVER_NS)
    assert_equal(deadline_after(now, NEVER_NS), NEVER_NS)
    assert_equal(deadline_after(now, Int.MAX), NEVER_NS)
    assert_equal(deadline_after(0, NEVER_NS), NEVER_NS)
    assert_equal(deadline_after(NEVER_NS, 1), NEVER_NS)  # from the end, nowhere further
    assert_equal(deadline_after(NEVER_NS, 0), NEVER_NS)
    # A span less than none: a time before now, as the sum is.
    assert_equal(deadline_after(now, -1), now - 1)
    assert_equal(deadline_after(now, ms_to_ns(-1)), now - 1_000_000)
    assert_equal(deadline_after(now, ms_to_ns(Int.MIN)), now - NEVER_NS)
    # With every setting's milliseconds, from any time the clock shows: later than
    # now, and no later than never.
    for at in [0, 1, now, 1 << 40, 1 << 61, NEVER_NS - 1]:
        for ms in [1, 1000, 4_611_686_018_427, 4_611_686_018_428, 9_223_372_036_853, 9_223_372_036_855, 1 << 58, Int.MAX - 1, Int.MAX]:
            var d = deadline_after(at, ms_to_ns(ms))
            assert_true(d > at and d <= NEVER_NS, String(at, " + ", ms, " ms: ", d))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
