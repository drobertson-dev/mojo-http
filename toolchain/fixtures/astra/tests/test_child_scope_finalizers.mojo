"""Finalizer joins retain children without forwarding request cancellation."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskJob, TaskContext, TaskHandle
from runtime.outcome import TaskOutcome


@fieldwise_init
struct Release(TaskJob):
    comptime Result = Int
    var counter: Pointer[Int, MutUntrackedOrigin]

    __async def run(mut self, task: TaskContext[Int]) -> TaskOutcome[Int]:
        var waited = __await task.sleep_until(20)
        self.counter[] += 1
        return TaskOutcome[Int].success(17 if waited else 23)


@fieldwise_init
struct Parent(TaskJob):
    comptime Result = Int
    var counter: Pointer[Int, MutUntrackedOrigin]
    var cancel_first: Bool

    __async def run(mut self, task: TaskContext[Int]) -> TaskOutcome[Int]:
        if self.cancel_first:
            _ = task.handle().cancel()
        var child = task.spawn(Release(self.counter))
        var result = __await task.finish_join(child)
        if not result.is_success():
            return TaskOutcome[Int].failed(
                1, "finalizer join discarded its result"
            )
        var value = result.take_value()
        if not task.is_cancelled():
            return TaskOutcome[Int].failed(2, "parent cancellation was cleared")
        return TaskOutcome[Int].success(value)


def main() raises:
    for mode in range(3):
        var count = OwnedPointer(Int(0))
        var executor = Executor[Int]()
        var parent = executor.spawn(
            Parent(
                count.ptr().unsafe_origin_cast[MutUntrackedOrigin](), mode == 0
            )
        )
        # Parent suspends on the owned child; child suspends on its timer.
        _ = executor.turn(0)
        if mode == 1:
            assert_true(parent.cancel())
            _ = executor.turn(0)
            assert_equal(count[], 0)
        elif mode == 2:
            executor.request_stop()
        assert_true(executor.run())
        var result = parent.take_result()
        assert_true(result.is_success())
        assert_equal(result.take_value(), 23 if mode == 2 else 17)
        assert_equal(count[], 1)
        assert_equal(executor.worker[].active, 0)
        assert_equal(executor.worker[].roots_reclaimed, 2)
        executor.close()
        _ = count^
    print(
        "PASS finalizer join: cancellation before/after wait, executor shutdown"
        " and exact release"
    )
