"""Raising children inside owned executor tasks, including cancellation.

Counts is heap-owned until every task, result and executor has been destroyed.
Its untracked pointers never escape that scope. No task retains a Worker borrow.
This suite requires the selected source compiler and its matching stdlib.
"""

from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle


struct Counts:
    var values: Int
    var jobs: Int

    def __init__(out self):
        self.values = 0
        self.jobs = 0


comptime CountsPtr = Pointer[Counts, MutUntrackedOrigin]


struct Tracked(Movable):
    var counts: CountsPtr
    var value: Int

    def __init__(out self, counts: CountsPtr, value: Int):
        self.counts = counts
        self.value = value

    def __deinit__(deinit self):
        self.counts[].values += 1


__async def leaf(
    context: TaskContext[Int], counts: CountsPtr, fail: Bool, suspend: Bool
) raises -> Tracked:
    var sentry = Tracked(counts, 7)
    if suspend:
        if not __await context.yield_now():
            raise Error("cancelled raising child")
    if fail:
        raise Error("expected raising child")
    return Tracked(counts, sentry.value + 35)


__async def middle(
    context: TaskContext[Int], counts: CountsPtr, fail: Bool, suspend: Bool
) raises -> Tracked:
    var sentry = Tracked(counts, 1)
    var value = __await leaf(context, counts, fail, suspend)
    value.value += sentry.value
    return value^


struct RaisingJob(TaskJob):
    comptime Result = Int
    var counts: CountsPtr
    var fail: Bool
    var suspend: Bool
    var recover: Bool

    def __init__(
        out self, counts: CountsPtr, fail: Bool, suspend: Bool, recover: Bool
    ):
        self.counts = counts
        self.fail = fail
        self.suspend = suspend
        self.recover = recover

    def __deinit__(deinit self):
        self.counts[].jobs += 1

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var total: Int
        try:
            var value = __await middle(
                context, self.counts, self.fail, self.suspend
            )
            total = value.value
        except error:
            if context.is_cancelled():
                return TaskOutcome[Int].cancelled()
            if not self.recover:
                return TaskOutcome[Int].failed(91, String(error))
            if String(error) != "expected raising child":
                return TaskOutcome[Int].failed(92, String(error))
            total = 100
        # Exercise a new suspension after an error was caught and destroyed.
        try:
            var value = __await middle(
                context, self.counts, False, self.suspend
            )
            total += value.value
        except error:
            return TaskOutcome[Int].failed(93, String(error))
        return TaskOutcome[Int].success(total)


struct Joiner(TaskJob):
    comptime Result = Int
    var target: TaskHandle[Int]

    def __init__(out self, target: TaskHandle[Int]):
        self.target = target

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return __await context.join(self.target)


def test_success_and_recovery() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int]()
    var expected_drops = 0
    for _ in range(1_000):
        for fail in range(2):
            for suspend in range(2):
                var id = executor.spawn(
                    RaisingJob(counts, fail != 0, suspend != 0, True)
                )
                assert_true(executor.run(1))
                var result = executor.take_result(id)
                assert_equal(result.kind, TaskOutcome[Int].SUCCESS)
                assert_equal(result.take_value(), 143 if fail else 86)
                expected_drops += 5 if fail else 6
                assert_equal(counts[].values, expected_drops)
    assert_equal(counts[].jobs, 4_000)
    assert_equal(executor.worker[].roots_reclaimed, 4_000)
    executor.close()
    _ = executor^
    _ = owner^


def test_error_join() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int]()
    var child = executor.spawn(RaisingJob(counts, True, True, False))
    var joiner = executor.spawn(Joiner(child))
    assert_true(executor.run(1))
    var result = executor.take_result(joiner)
    assert_equal(result.kind, TaskOutcome[Int].FAILED)
    assert_equal(result.error.code, 91)
    assert_equal(result.error.message, "expected raising child")
    assert_equal(counts[].values, 2)
    assert_equal(counts[].jobs, 1)
    assert_equal(executor.worker[].roots_reclaimed, 2)
    executor.close()
    _ = executor^
    _ = owner^


def test_cancelled_raising_child() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int]()
    var id = executor.spawn(RaisingJob(counts, False, True, False))
    assert_equal(executor.turn(0, 1), 1)
    assert_equal(counts[].values, 0)
    assert_true(executor.cancel(id))
    assert_true(executor.run(1))
    assert_equal(executor.take_result(id).kind, TaskOutcome[Int].CANCELLED)
    assert_equal(counts[].values, 2)
    assert_equal(counts[].jobs, 1)
    assert_equal(executor.worker[].roots_reclaimed, 1)
    executor.close()
    _ = executor^
    _ = owner^


def main() raises:
    test_success_and_recovery()
    test_error_join()
    test_cancelled_raising_child()
    print("PASS 3 raising-await executor groups; 4,000 owned task lifecycles")
