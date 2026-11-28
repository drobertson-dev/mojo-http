"""Public task and wake handles must reject another executor's local IDs."""
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskJob, TaskContext, TaskHandle, WAITING
from runtime.outcome import TaskOutcome


struct Parked(TaskJob):
    comptime Result = Int

    def __init__(out self):
        pass

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not __await context.park():
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(42)


struct Joiner(TaskJob):
    comptime Result = Int
    var target: TaskHandle[Int]

    def __init__(out self, target: TaskHandle[Int]):
        self.target = target

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return __await context.join(self.target)


struct SelfJoin(TaskJob):
    comptime Result = Int

    def __init__(out self):
        pass

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return __await context.join(context.handle())


def test_foreign_handles() raises:
    var first = Executor[Int]()
    var second = Executor[Int]()
    var a = first.spawn(Parked())
    var b = second.spawn(Parked())
    assert_true(a.id == b.id)
    assert_true(a != b)
    _ = first.turn(0)
    _ = second.turn(0)
    var wa = first.wait_token(a).value()
    var wb = second.wait_token(b).value()
    assert_true(wa.generation == wb.generation)
    assert_true(wa != wb)
    assert_true(not second.cancel(a))
    assert_true(not second.wait_token(a))
    assert_true(not second.wake(wa))
    assert_equal(second.take_result(a).error.code, 4)
    var foreign_join = second.spawn(Joiner(a))
    _ = second.turn(0)
    assert_equal(second.take_result(foreign_join).error.code, 4)
    assert_equal(second.worker[].record(b.id)[].state, WAITING)
    assert_true(not second.worker[].record(b.id)[].cancelled)
    assert_equal(first.worker[].record(a.id)[].joiners.count, 0)
    assert_true(second.wake(wb))
    assert_true(second.run())
    var result = b.take_result()
    assert_equal(result.take_value(), 42)
    assert_true(not b.valid())
    assert_true(not second.wake(wb))
    first.close()
    _ = first^
    assert_true(not a.valid())
    assert_true(not a.cancel())
    assert_equal(a.take_result().error.code, 1)
    # Retained handles keep the closed control block from being reused.
    var third = Executor[Int]()
    var c = third.spawn(Parked())
    assert_true(a.id == c.id)
    assert_true(not a.belongs_to(third.worker))
    assert_true(not third.cancel(a))
    assert_true(not third.wake(wa))
    third.close()
    second.close()


def test_empty_and_self_handles() raises:
    var ex = Executor[Int]()
    var empty = TaskHandle[Int]()
    assert_true(not empty.valid())
    assert_true(not empty.cancel())
    assert_true(not empty.complete())
    assert_true(not ex.cancel(empty))
    assert_true(not ex.wait_token(empty))
    assert_equal(empty.take_result().error.code, 1)
    var task = ex.spawn(SelfJoin())
    assert_true(ex.run())
    assert_true(task.complete())
    assert_equal(ex.take_result(task).error.code, 3)
    ex.close()


def main() raises:
    test_foreign_handles()
    test_empty_and_self_handles()
    print(
        "PASS task handles: foreign cancel/join/result/wake, closed owners,"
        " empty and self joins"
    )
