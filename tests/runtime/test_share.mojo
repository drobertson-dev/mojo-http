# Pinned workers sharing a core while their process is nearly idle
# (mojo_http/runtime/share.mojo): what a look at the process's CPU time decides.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.runtime.share import CoreShare, SHARE_KEEP, SHARE_SHARE, SHARE_SPREAD, crowded

comptime _MS = 1_000_000
comptime _S = 1_000_000_000


def _cpus(n: Int) -> List[Int]:
    var c = List[Int]()
    for i in range(n):
        c.append(i)
    return c^


def _look(mut s: CoreShare, mut now: Int, mut cpu: Int, after_ms: Int, load_thousandths: Int) -> Int:
    """A look `after_ms` later, the process having used that share of a CPU since."""
    now += after_ms * _MS
    cpu += after_ms * _MS * load_thousandths // 1000
    return s.judge(now, cpu)


def test_half_a_second_of_quiet_and_the_workers_share() raises:
    var s = CoreShare(_cpus(4))
    var now = 5 * _S
    var cpu = 0
    assert_equal(_look(s, now, cpu, 100, 0), SHARE_KEEP)  # the first look has nothing to compare with
    for _ in range(4):
        assert_equal(_look(s, now, cpu, 100, 150), SHARE_KEEP)
    assert_equal(_look(s, now, cpu, 100, 150), SHARE_SHARE)
    s.settle(True, now)
    # Sharing, a core half used stays shared; four fifths used, it doesn't.
    assert_equal(_look(s, now, cpu, 20, 500), SHARE_KEEP)
    assert_equal(_look(s, now, cpu, 20, 800), SHARE_SPREAD)


def test_a_silence_counts_as_quiet_but_the_look_that_ends_it_does_not_decide() raises:
    # After three idle seconds the first look can't tell a trickle from the first
    # of a flood: the next one can.
    var s = CoreShare(_cpus(4))
    var now = 5 * _S
    var cpu = 0
    _ = _look(s, now, cpu, 100, 0)
    assert_equal(_look(s, now, cpu, 3000, 0), SHARE_KEEP)
    assert_equal(_look(s, now, cpu, 100, 150), SHARE_SHARE)
    var flood = CoreShare(_cpus(4))
    now = 5 * _S
    cpu = 0
    _ = _look(flood, now, cpu, 100, 0)
    assert_equal(_look(flood, now, cpu, 3000, 0), SHARE_KEEP)
    assert_equal(_look(flood, now, cpu, 100, 12000), SHARE_KEEP)
    for _ in range(20):
        assert_equal(_look(flood, now, cpu, 100, 12000), SHARE_KEEP)


def test_a_busy_look_starts_the_count_again() raises:
    var s = CoreShare(_cpus(4))
    var now = 5 * _S
    var cpu = 0
    _ = _look(s, now, cpu, 100, 0)
    for _ in range(4):
        assert_equal(_look(s, now, cpu, 100, 100), SHARE_KEEP)
    assert_equal(_look(s, now, cpu, 100, 450), SHARE_KEEP)  # two fifths of a CPU or more isn't quiet
    for _ in range(4):
        assert_equal(_look(s, now, cpu, 100, 100), SHARE_KEEP)
    assert_equal(_look(s, now, cpu, 100, 100), SHARE_SHARE)


def test_a_crowd_is_many_tasks_at_once_or_several_close_together() raises:
    var ms = 1_000_000
    assert_true(not crowded(7, 0))
    assert_true(crowded(8, 1 * ms))  # eight in a millisecond
    assert_true(not crowded(8, 3 * ms))
    # A worker held up for 30 ms comes back to the 18 requests of a slow trickle:
    # not a burst. All of its connections asking at once is one, however long it took.
    assert_true(not crowded(18, 30 * ms))
    assert_true(crowded(64, 40 * ms))
    assert_true(crowded(32, 1000 * ms))


def test_sharing_that_does_not_last_is_waited_for_longer_each_time() raises:
    var s = CoreShare(_cpus(4))
    var now = 5 * _S
    var cpu = 0
    _ = _look(s, now, cpu, 100, 0)
    var waited = List[Int]()
    for _ in range(4):
        # Quiet until the workers share; then, at once, too much for one core.
        var since = now
        while _look(s, now, cpu, 100, 50) != SHARE_SHARE:
            assert_true(now - since < 200 * _S)
        waited.append((now - since) // _MS)
        s.settle(True, now)
        assert_equal(_look(s, now, cpu, 20, 900), SHARE_SPREAD)
        s.settle(False, now)
    # Half a second of quiet the first time; then a hold as well, doubling.
    assert_equal(waited[0], 500)
    assert_equal(waited[1], 1000)
    assert_equal(waited[2], 2000)
    assert_equal(waited[3], 4000)
    # After a sharing that lasted, only the quiet again.
    while _look(s, now, cpu, 100, 50) != SHARE_SHARE:
        pass
    s.settle(True, now)
    for _ in range(600):
        assert_equal(_look(s, now, cpu, 20, 100), SHARE_KEEP)
    assert_equal(_look(s, now, cpu, 20, 900), SHARE_SPREAD)
    s.settle(False, now)
    var since = now
    while _look(s, now, cpu, 100, 50) != SHARE_SHARE:
        pass
    assert_equal((now - since) // _MS, 500)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
