"""Completion notifications are broadcast and remain bounded during slot reuse."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskJob, TaskContext
from runtime.outcome import TaskOutcome
from runtime.scope import ChildScope, SCOPE_TIMEOUT


struct Child(TaskJob):
    comptime Result = Int
    var deadline: Int

    def __init__(out self, deadline: Int):
        self.deadline = deadline

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not __await context.sleep_until(self.deadline):
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(7)


struct Observe(TaskJob):
    comptime Result = Int
    var scope: Pointer[ChildScope[Int], MutUntrackedOrigin]
    var consume: Bool
    var deadline: Int

    def __init__(
        out self,
        scope: Pointer[ChildScope[Int], MutUntrackedOrigin],
        consume: Bool,
        deadline: Int,
    ):
        self.scope = scope
        self.consume = consume
        self.deadline = deadline

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var ready = __await self.scope[].wait(context, self.deadline)
        if not ready.is_success():
            return TaskOutcome[Int].failed(ready.error.code, "wait ended")
        var available = ready.take_value()
        if self.consume and available:
            var next = self.scope[].take_ready()
            var child = next.take()
            return TaskOutcome[Int].success(child.result.take_value())
        return TaskOutcome[Int].success(Int(available))


def test_broadcast_and_timer_precedence() raises:
    for same_deadline in range(2):
        var ex = Executor[Int]()
        var scope = OwnedPointer(ChildScope(ex))
        var pointer = scope.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var child = ex.spawn(Child(10))
        assert_true(scope[].track(child))
        var deadline = 10 if same_deadline else 100
        var first = ex.spawn(Observe(pointer, True, deadline))
        var second = ex.spawn(Observe(pointer, False, deadline))
        assert_true(ex.run())
        var a = first.take_result()
        var b = second.take_result()
        if same_deadline:
            assert_equal(a.error.code, SCOPE_TIMEOUT)
            assert_equal(b.error.code, SCOPE_TIMEOUT)
            var ready = scope[].take_ready()
            assert_true(Bool(ready))
        else:
            assert_equal(a.take_value(), 7)
            assert_equal(b.take_value(), 0)
        assert_equal(scope[]._state[].group.waiters.count, 0)
        assert_equal(scope[].pending(), 0)
        ex.close()
        _ = scope^


struct Churn(TaskJob):
    comptime Result = Int

    def __init__(out self):
        pass

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var children = ChildScope(context)
        var total = 0
        for i in range(2048):
            _ = children.spawn(context, Child(context.worker[].now + 1), i)
            var ready = __await children.wait(context)
            if not ready.is_success():
                _ = __await children.join_all(context, cancel=True)
                return TaskOutcome[Int].failed(1, "churn wait failed")
            var next = children.take_ready()
            var child = next.take()
            total += child.tag
        var waiters = children._state[].group.waiters.count
        _ = children^
        if waiters:
            return TaskOutcome[Int].failed(2, "stale waiter")
        return TaskOutcome[Int].success(total)


def test_generation_churn() raises:
    var ex = Executor[Int]()
    var task = ex.spawn(Churn())
    assert_true(ex.run())
    var result = task.take_result()
    assert_equal(result.take_value(), 2048 * 2047 // 2)
    assert_equal(ex.worker[].roots_reclaimed, 2049)
    assert_true(len(ex.worker[].slots) <= 2)
    ex.close()


def main() raises:
    test_broadcast_and_timer_precedence()
    test_generation_churn()
    print(
        "PASS child scope observers: broadcast, consumed completion, deadline precedence, 2048 generations"
    )
