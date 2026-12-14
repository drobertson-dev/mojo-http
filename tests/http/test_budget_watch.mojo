# The memory budget's decisions (mojo_http/http/budget.mojo), with figures in place of a
# flood: when the watcher looks, when it walks its connections, when it adds up what they
# hold itself, and how much it asks of them.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http.budget import SHED_FLOOR, WATCH_AGAIN_NS, WATCH_MS, WATCH_NEAR_MS, BudgetWatch

comptime _MIB = 1024 * 1024
comptime _BUDGET = 3072 * _MIB
comptime _LIMIT = 4096 * _MIB
comptime _S = WATCH_AGAIN_NS


def test_how_often_a_busy_worker_looks() raises:
    var w = BudgetWatch(_BUDGET)
    # By the cheap count (page cache and all), under seven eighths of the budget:
    # every 50 ms. Close to it: every 10.
    assert_equal(w.period(100 * _MIB, 0), WATCH_MS)
    assert_equal(w.period(2688 * _MIB, 0), WATCH_MS)
    assert_equal(w.period(2689 * _MIB, 0), WATCH_NEAR_MS)
    assert_equal(w.period(3072 * _MIB, 0), WATCH_NEAR_MS)
    # Past it by that count, what cannot be given back is read. A container full of
    # page cache holds little of that: no hurry. Half the budget truly held: every 10.
    assert_equal(w.period(3500 * _MIB, 800 * _MIB), WATCH_MS)
    assert_equal(w.period(3500 * _MIB, 1536 * _MIB), WATCH_MS)
    assert_equal(w.period(3500 * _MIB, 1537 * _MIB), WATCH_NEAR_MS)
    assert_equal(w.period(3500 * _MIB, 3300 * _MIB), WATCH_NEAR_MS)
    # Past the budget with nothing to close, there is no hurry either.
    w.walked(3200 * _MIB, 0, 0, 0, 0)
    assert_equal(w.period(3500 * _MIB, 3300 * _MIB), WATCH_MS)


def test_it_walks_past_the_budget() raises:
    var w = BudgetWatch(_BUDGET)
    assert_false(w.walk(3000 * _MIB, 0))
    assert_false(w.walk(_BUDGET, 0))
    assert_true(w.walk(_BUDGET + 1, 0))
    # A walk that closed none because connections already told to go covered what was
    # asked is not made again at once (a walk visits every connection, and they need
    # a moment to be gone), but 50 ms on, if the budget is still passed.
    w.walked(3200 * _MIB, 5, 0, 0, 0)
    assert_false(w.walk(3200 * _MIB, 1))
    assert_false(w.walk(3200 * _MIB, 49_999_999))
    assert_true(w.walk(3200 * _MIB, 50_000_000))
    assert_true(w.walk(3100 * _MIB, 50_000_000))


def test_a_walk_that_found_nothing_is_not_made_again_until_more_is_held() raises:
    var w = BudgetWatch(_BUDGET)
    w.walked(3200 * _MIB, 0, 0, 0, 1000)
    # The same held, a little less, a little more: no walk.
    assert_false(w.walk(3200 * _MIB, 2000))
    assert_false(w.walk(3150 * _MIB, 2000))
    assert_false(w.walk(3224 * _MIB, 2000))  # within a 128th of the budget (24 MiB)
    # More than that: a flood has resumed.
    assert_true(w.walk(3225 * _MIB, 2000))
    # Or a second on, with no more held: the same total may be held differently.
    assert_false(w.walk(3200 * _MIB, 1000 + _S - 1))
    assert_true(w.walk(3200 * _MIB, 1000 + _S))
    # That walk found nothing either: the second is counted from it.
    w.walked(3200 * _MIB, 0, 0, 0, 1000 + _S)
    assert_false(w.walk(3200 * _MIB, 1000 + _S + 5))
    # One that finds something ends the quiet.
    w.walked(3300 * _MIB, 2, 2, 0, 5000)
    w.under()
    assert_true(w.walk(3200 * _MIB, 5001))


def test_back_under_the_budget_the_next_time_past_it_is_judged_afresh() raises:
    var w = BudgetWatch(_BUDGET)
    # A walk at 3200 finds no candidate; what is held falls to 2000, the worker's look
    # says so; then other connections take it to 3150. That is a new episode: walked
    # at once, not held off until 3224.
    w.walked(3200 * _MIB, 0, 0, 0, 0)
    assert_false(w.walk(3150 * _MIB, 10))
    w.under()
    assert_true(w.walk(3150 * _MIB, 20))
    # The same when the worker went idle in between.
    w.walked(3150 * _MIB, 0, 0, 0, 20)
    assert_false(w.walk(3150 * _MIB, 30))
    w.under()
    assert_equal(w.period(3150 * _MIB, 3150 * _MIB), WATCH_NEAR_MS)
    assert_true(w.walk(3150 * _MIB, 40))


def test_after_a_shed_only_more_than_it_left_is_a_reason_to_shed_again() raises:
    # A 4 GiB container: budget 3072 MiB, ceiling a quarter of the way to the limit.
    var w = BudgetWatch(_BUDGET, _LIMIT)
    assert_equal(w.ceiling, 3328 * _MIB)
    # 3200 held: a walk closes 300 connections.
    assert_true(w.walk(3200 * _MIB, 0))
    w.walked(3200 * _MIB, 300, 300, 100 * _MIB, 0)
    # What they held is freed, and the kernel's count comes down as far as the
    # allocator gives pages back: to 3100, past the budget still. Each look follows it.
    for held in [3190, 3150, 3100, 3100, 3100]:
        w.seen(held * _MIB)
        assert_false(w.walk(held * _MIB, 10), String(held))
    # The same 3100 a minute later: nothing more is held than the shed left. The
    # connections that are heavy now are not closed for pages that are free.
    w.seen(3100 * _MIB)
    assert_false(w.walk(3100 * _MIB, 60 * _S))
    # A little more (the count is never still), no; more than the slack, yes: a flood.
    w.seen(3120 * _MIB)
    assert_false(w.walk(3120 * _MIB, 60 * _S + 1))
    w.seen(3125 * _MIB)
    assert_true(w.walk(3125 * _MIB, 60 * _S + 2))
    # That walk closes more, and what it leaves is the new mark.
    w.walked(3125 * _MIB, 80, 80, 50 * _MIB, 60 * _S + 2)
    w.seen(3125 * _MIB)
    assert_false(w.walk(3125 * _MIB, 60 * _S + 3))
    w.seen(3060 * _MIB)  # under the budget: the worker's look calls `under`
    w.under()
    assert_true(w.walk(3080 * _MIB, 60 * _S + 4))  # and past it again is a new episode


def test_past_the_ceiling() raises:
    var w = BudgetWatch(_BUDGET, _LIMIT)
    # After a shed, at the ceiling the mark still holds; past it, a walk at every
    # look, though no more is held than the shed left: too little room to be wrong in.
    w.walked(3328 * _MIB, 10, 10, 0, 0)
    w.seen(3328 * _MIB)
    assert_false(w.walk(3328 * _MIB, 1))
    w.walked(3329 * _MIB, 10, 10, 0, 2)
    w.seen(3329 * _MIB)
    assert_true(w.walk(3329 * _MIB, 3))
    w.seen(3329 * _MIB)
    assert_true(w.walk(3329 * _MIB, 4))
    # A walk under the ceiling that found nothing does not keep the first look past
    # it from walking: 3327 fruitless, then 3329 fifty milliseconds on.
    var q = BudgetWatch(_BUDGET, _LIMIT)
    q.seen(3327 * _MIB)
    assert_true(q.walk(3327 * _MIB, 0))
    q.walked(3327 * _MIB, 0, 0, 0, 0)
    q.seen(3329 * _MIB)
    assert_true(q.walk(3329 * _MIB, 50_000_000))
    # That one found nothing either: past the ceiling and still nothing to close, it
    # is the fruitless rule again (more held, or a second), not a walk at every look.
    q.walked(3329 * _MIB, 0, 0, 0, 50_000_000)
    q.seen(3330 * _MIB)
    assert_false(q.walk(3330 * _MIB, 60_000_000))
    q.seen(3330 * _MIB)
    assert_true(q.walk(3330 * _MIB, 50_000_000 + _S))
    # Down under the ceiling and past it again is a crossing again.
    q.walked(3330 * _MIB, 0, 0, 0, 50_000_000 + _S)
    q.seen(3300 * _MIB)
    assert_false(q.walk(3300 * _MIB, 50_000_001 + _S))
    q.seen(3331 * _MIB)
    assert_true(q.walk(3331 * _MIB, 50_000_002 + _S))
    # With no limit known, the ceiling is the budget: every look past it walks.
    var m = BudgetWatch(_BUDGET)
    assert_equal(m.ceiling, _BUDGET)
    m.walked(3200 * _MIB, 5, 5, 0, 0)
    m.seen(3200 * _MIB)
    assert_true(m.walk(3200 * _MIB, 1))


def test_connections_that_grow_back_where_the_count_cannot_show_it() raises:
    # A small budget on a large machine, so the ceiling is far off: 26 MiB of 24 GiB.
    var w = BudgetWatch(26 * _MIB, 24 * 1024 * _MIB)
    # 62 MiB held; a walk closes 19 of 24 groups and leaves 11 MiB held by the rest.
    w.seen(62 * _MIB)
    assert_true(w.walk(62 * _MIB, 0))
    w.walked(62 * _MIB, 24, 19, 11 * _MIB, 0)
    # The count comes down to 30 and stays: the allocator keeps the rest.
    w.seen(30 * _MIB)
    assert_false(w.walk(30 * _MIB, 1000))
    # Not yet a second since the connections were added up: no sum.
    assert_false(w.recheck(_S - 1))
    assert_true(w.recheck(_S))
    # They hold 11 still, or less: nothing, and less is followed down.
    assert_equal(w.rechecked(11 * _MIB, 30 * _MIB, _S), 0)
    assert_false(w.recheck(_S + 1000))
    assert_equal(w.rechecked(9 * _MIB, 30 * _MIB, 2 * _S), 0)
    assert_equal(w.live, 9 * _MIB)
    # Grown by less than the slack (8 MiB here): nothing.
    assert_equal(w.rechecked(16 * _MIB, 30 * _MIB, 3 * _S), 0)
    assert_equal(w.live, 9 * _MIB)  # and not followed up
    # Grown back to 40 MiB with the count still at 30: the growth is to be shed, but no
    # more than the count's own excess asks for (30 less seven eighths of 26).
    assert_true(w.walk(30 * _MIB, 4 * _S) == False)
    assert_equal(w.rechecked(40 * _MIB, 30 * _MIB, 4 * _S), w.need(30 * _MIB))
    assert_true(w.need(30 * _MIB) < 31 * _MIB)
    # With more excess than growth, the growth: 20 held over the 9 left, the count at 60.
    w.seen(31 * _MIB)
    assert_equal(w.rechecked(20 * _MIB, 60 * _MIB, 5 * _S), 11 * _MIB)
    # The shed is made and leaves 9: that is what is compared with from now.
    w.reshed(9 * _MIB, 5 * _S)
    assert_false(w.recheck(5 * _S + 1))
    assert_equal(w.rechecked(9 * _MIB, 30 * _MIB, 6 * _S), 0)
    # Back under the budget, there is nothing to add up until the next shed.
    w.under()
    assert_false(w.recheck(100 * _S))
    # Nor before any shed: a fruitless walk has its own retry.
    var f = BudgetWatch(26 * _MIB, 24 * 1024 * _MIB)
    f.walked(40 * _MIB, 0, 0, 0, 0)
    assert_false(f.recheck(10 * _S))


def test_what_is_asked_of_a_worker() raises:
    # Its share of what is held over seven eighths of the budget (2688 MiB).
    assert_equal(BudgetWatch(_BUDGET, _LIMIT, 1).need(3200 * _MIB), 512 * _MIB)
    assert_equal(BudgetWatch(_BUDGET, _LIMIT, 2).need(3200 * _MIB), 256 * _MIB)
    assert_equal(BudgetWatch(_BUDGET, _LIMIT, 64).need(3200 * _MIB), 8 * _MIB)
    # Never nothing: past the budget, something is asked.
    assert_equal(BudgetWatch(_BUDGET, _LIMIT, 2).need(2688 * _MIB), SHED_FLOOR)
    assert_equal(BudgetWatch(_BUDGET, _LIMIT, 0).need(3073 * _MIB), 385 * _MIB)  # no worker count: one
    # The slack a worker's own sum is held to is its share too, a megabyte at least.
    var many = BudgetWatch(_BUDGET, _LIMIT, 64)
    many.walked(3200 * _MIB, 10, 10, 100 * _MIB, 0)
    assert_equal(many.rechecked(101 * _MIB, 3200 * _MIB, _S), 0)
    assert_equal(many.rechecked(102 * _MIB, 3200 * _MIB, 2 * _S), 2 * _MIB)


def test_the_hold_only_applies_to_the_same_episode() raises:
    var w = BudgetWatch(_BUDGET, _LIMIT)
    w.seen(3200 * _MIB)
    w.walked(3200 * _MIB, 5, 0, 0, 0)
    assert_false(w.walk(3200 * _MIB, 10_000_000))
    w.under()
    assert_equal(w.period(3050 * _MIB, 0), WATCH_NEAR_MS)
    w.seen(3150 * _MIB)
    assert_true(w.walk(3150 * _MIB, 20_000_000))


def test_a_budget_with_a_base_counts_from_the_connections_share_of_it() raises:
    # 4 GiB, the application holding 3.2 GiB before the first connection: an automatic
    # budget of 3840 MiB, 640 of it the connections'. A shed gives an eighth of that
    # share back, not an eighth of the budget, which the connections do not hold.
    var w = BudgetWatch(3840 * _MIB, _LIMIT, 8, 3200 * _MIB)
    assert_equal(w.target(), 3760 * _MIB)
    assert_equal(w.need(3848 * _MIB), 11 * _MIB)
    assert_equal(BudgetWatch(3840 * _MIB, _LIMIT, 8).need(3848 * _MIB), 61 * _MIB)
    # A look is close to the budget when the count is near the target, not whenever
    # the application is in memory.
    assert_equal(w.period(3300 * _MIB, 0), WATCH_MS)
    assert_equal(w.period(3760 * _MIB, 0), WATCH_MS)
    assert_equal(w.period(3761 * _MIB, 0), WATCH_NEAR_MS)
    # Past it by the cheap count: half of the connections' share truly held, every 10.
    assert_equal(w.period(3900 * _MIB, 3300 * _MIB), WATCH_MS)
    assert_equal(w.period(3900 * _MIB, 3520 * _MIB), WATCH_MS)
    assert_equal(w.period(3900 * _MIB, 3521 * _MIB), WATCH_NEAR_MS)
    # The budget itself, the ceiling and the slack are the budget's, base or none.
    assert_false(w.walk(3840 * _MIB, 0))
    assert_true(w.walk(3840 * _MIB + 1, 0))
    assert_equal(w.ceiling, 3904 * _MIB)
    assert_equal(w.slack(), 30 * _MIB)
    # With no base, and with one that is no figure: seven eighths of the budget.
    assert_equal(BudgetWatch(_BUDGET).target(), 2688 * _MIB)
    assert_equal(BudgetWatch(_BUDGET, _LIMIT, 1, -5).target(), 2688 * _MIB)
    # A base is never more than the budget: nothing is the connections' then, and any
    # excess is asked of them whole.
    var full = BudgetWatch(100 * _MIB, 128 * _MIB, 1, 500 * _MIB)
    assert_equal(full.target(), 100 * _MIB)
    assert_equal(full.need(110 * _MIB), 10 * _MIB)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
