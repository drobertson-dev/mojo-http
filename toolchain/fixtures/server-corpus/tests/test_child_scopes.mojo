"""Completion-driven child scopes: identity, ownership and cancelled cleanup."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskJob, TaskContext, TaskHandle
from runtime.outcome import TaskOutcome
from runtime.scope import ChildScope, ScopedJob, run_scoped, SCOPE_TIMEOUT


struct Child(TaskJob):
    comptime Result = Int
    var value: Int
    var deadline: Int
    var fail: Bool

    def __init__(out self, value: Int, deadline: Int = 0, fail: Bool = False):
        self.value = value
        self.deadline = deadline
        self.fail = fail

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not __await context.sleep_until(self.deadline):
            return TaskOutcome[Int].cancelled()
        if self.fail:
            return TaskOutcome[Int].failed(self.value, "child failure")
        return TaskOutcome[Int].success(self.value)


struct Parent(TaskJob):
    comptime Result = Int
    var mode: Int

    def __init__(out self, mode: Int):
        self.mode = mode

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var children = ChildScope(context)
        _ = children.spawn(context, Child(3, 30), 3)
        _ = children.spawn(context, Child(1, 10), 1)
        _ = children.spawn(context, Child(2, 20), 2)
        if self.mode == 1:
            var expired = __await children.wait(context, 5)
            if expired.error.code != SCOPE_TIMEOUT:
                children.cancel()
                _ = __await children.join_all(context)
                return TaskOutcome[Int].failed(1, "missing timeout")
        if self.mode == 2:
            var joined = __await children.join_all(context)
            return joined^
        var order = 0
        while children.pending():
            var wait = __await children.wait(context)
            if not wait.is_success():
                _ = __await children.join_all(context, cancel=True)
                return TaskOutcome[Int].cancelled()
            var ready = children.take_ready()
            if ready:
                var child = ready.take()
                order = order * 10 + child.tag
                if not child.result.is_success():
                    _ = __await children.join_all(context, cancel=True)
                    return TaskOutcome[Int].failed(2, "child failed")
        return TaskOutcome[Int].success(order)


def test_order_timeout_and_cleanup() raises:
    for mode in range(2):
        var ex = Executor[Int]()
        var task = ex.spawn(Parent(mode))
        assert_true(ex.run())
        var result = ex.take_result(task)
        assert_equal(result.take_value(), 123)
        assert_equal(ex.worker[].active, 0)
        assert_equal(ex.worker[].roots_reclaimed, 4)
        ex.close()
    var ex = Executor[Int]()
    var task = ex.spawn(Parent(2))
    _ = ex.turn(0)
    assert_true(ex.cancel(task))
    assert_true(ex.run())
    assert_equal(ex.take_result(task).kind, TaskOutcome[Int].CANCELLED)
    assert_equal(ex.worker[].active, 0)
    assert_equal(ex.worker[].roots_reclaimed, 4)
    ex.close()


def test_foreign_external_consumption_and_shutdown() raises:
    var ex = Executor[Int]()
    var foreign = Executor[Int]()
    var scope = ChildScope(ex)
    var a = ex.spawn(Child(8))
    var b = ex.spawn(Child(9))
    var other = foreign.spawn(Child(10))
    assert_true(scope.track(a, 8))
    assert_true(scope.track(b, 9))
    assert_true(not scope.track(other))
    assert_true(not scope.track(a))
    assert_true(ex.run())
    assert_equal(scope.active(), 0)
    assert_equal(scope.pending(), 2)
    var first = ex.take_result(a)
    assert_equal(first.take_value(), 8)
    assert_equal(scope.pending(), 1)
    var pending = scope.take_ready()
    var ready = pending.take()
    assert_equal(ready.tag, 9)
    assert_true(ready.task == b)
    assert_equal(ready.result.take_value(), 9)
    assert_equal(scope.pending(), 0)
    assert_true(not scope.take_ready())
    var c = ex.spawn(Child(11, 100))
    assert_true(scope.track(c))
    ex.close()
    assert_equal(scope.pending(), 0)
    assert_equal(scope.active(), 0)
    _ = ex^
    _ = scope^
    foreign.close()


struct Body(ScopedJob):
    comptime Result = Int
    var fail: Bool

    def __init__(out self, fail: Bool):
        self.fail = fail

    __async def run(
        mut self, context: TaskContext[Int], children: ChildScope[Int]
    ) -> TaskOutcome[Int]:
        _ = children.spawn(context, Child(77, 1, self.fail))
        _ = children.spawn(context, Child(88, 100))
        return TaskOutcome[Int].success(42)


struct Wrapped(TaskJob):
    comptime Result = Int
    var fail: Bool

    def __init__(out self, fail: Bool):
        self.fail = fail

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return __await run_scoped(Body(self.fail), context)


def test_wrapper_propagates_errors_after_join() raises:
    for fail in range(2):
        var ex = Executor[Int]()
        var task = ex.spawn(Wrapped(Bool(fail)))
        assert_true(ex.run())
        var result = ex.take_result(task)
        if fail:
            assert_equal(result.error.code, 77)
        else:
            assert_equal(result.take_value(), 42)
        assert_equal(ex.worker[].active, 0)
        assert_equal(ex.worker[].roots_reclaimed, 3)
        ex.close()


def test_manual_scope_before_first_resume() raises:
    for close in range(2):
        var ex = Executor[Int]()
        var task = ex.spawn(Parent(2))
        if close:
            ex.close()
        else:
            assert_true(ex.cancel(task))
            assert_true(ex.run())
            assert_equal(ex.take_result(task).kind, TaskOutcome[Int].CANCELLED)
            ex.close()
        assert_equal(ex.worker[].roots_reclaimed, 1)
        _ = ex^


def main() raises:
    test_order_timeout_and_cleanup()
    test_foreign_external_consumption_and_shutdown()
    test_wrapper_propagates_errors_after_join()
    test_manual_scope_before_first_resume()
    print(
        "PASS child scopes: completion order, deadlines, cancelled cleanup, foreign IDs, external joins and error propagation"
    )
