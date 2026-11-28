"""Scoped job owners survive child cleanup; completed groups retire before results."""
from std.collections import Optional
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskJob, TaskContext
from runtime.outcome import TaskOutcome
from runtime.scope import ChildScope, ScopedJob, run_scoped
from runtime.storage import ErasedOwned
from runtime.scheduling import TaskId


struct Counts:
    var alive: Int
    var dropped: Int
    var observed: Int
    var entered: Int

    def __init__(out self):
        self.alive = 0
        self.dropped = 0
        self.observed = 0
        self.entered = 0


struct Shared:
    var counts: Pointer[Counts, MutUntrackedOrigin]

    def __init__(out self, counts: Pointer[Counts, MutUntrackedOrigin]):
        self.counts = counts
        counts[].alive += 1

    def __deinit__(deinit self):
        self.counts[].alive -= 1
        self.counts[].dropped += 1


struct Observe(TaskJob):
    comptime Result = Int
    var shared: Pointer[Shared, MutUntrackedOrigin]

    def __init__(out self, shared: Pointer[Shared, MutUntrackedOrigin]):
        self.shared = shared

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var continuing = __await context.sleep_until(100)
        var counts = self.shared[].counts
        if counts[].alive != 1:
            return TaskOutcome[Int].failed(
                77, "body owner ended before child cleanup"
            )
        counts[].observed += 1
        if not continuing:
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(1)


struct OwnedBody(ScopedJob):
    comptime Result = Int
    var shared: OwnedPointer[Shared]

    def __init__(out self, counts: Pointer[Counts, MutUntrackedOrigin]):
        self.shared = OwnedPointer(Shared(counts))

    __async def run(
        mut self, context: TaskContext[Int], children: ChildScope[Int]
    ) -> TaskOutcome[Int]:
        self.shared[].counts[].entered += 1
        _ = children.spawn(
            context,
            Observe(self.shared.ptr().unsafe_origin_cast[MutUntrackedOrigin]()),
        )
        return TaskOutcome[Int].success(42)


struct Parent(TaskJob):
    comptime Result = Int
    var counts: Pointer[Counts, MutUntrackedOrigin]

    def __init__(out self, counts: Pointer[Counts, MutUntrackedOrigin]):
        self.counts = counts

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return __await run_scoped(OwnedBody(self.counts), context)


def test_owned_body_cleanup() raises:
    var counts = OwnedPointer(Counts())
    var pointer = counts.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    for cancelled in range(2):
        var ex = Executor[Int]()
        var root = ex.spawn(Parent(pointer))
        _ = ex.turn(0)
        assert_equal(counts[].alive, 1)
        if cancelled:
            assert_true(ex.cancel(root))
        assert_true(ex.run())
        var result = ex.take_result(root)
        if cancelled:
            assert_equal(result.kind, TaskOutcome[Int].CANCELLED)
        else:
            assert_equal(result.take_value(), 42)
        assert_equal(counts[].alive, 0)
        assert_equal(counts[].observed, cancelled + 1)
        assert_equal(counts[].dropped, cancelled + 1)
        ex.close()
    _ = counts^


def test_cancel_before_first_resume() raises:
    var counts = OwnedPointer(Counts())
    var pointer = counts.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    for close in range(2):
        var ex = Executor[Int]()
        var root = ex.spawn(Parent(pointer))
        if close:
            ex.close()
        else:
            assert_true(ex.cancel(root))
            assert_true(ex.run())
            assert_equal(ex.take_result(root).kind, TaskOutcome[Int].CANCELLED)
            ex.close()
        assert_equal(counts[].alive, 0)
        assert_equal(counts[].observed, 0)
        assert_equal(counts[].entered, 0)
        assert_equal(counts[].dropped, close + 1)
        assert_equal(ex.worker[].roots_reclaimed, 1)
        _ = ex^
    _ = counts^


struct Value(TaskJob):
    comptime Result = ErasedOwned

    def __init__(out self):
        pass

    __async def run(
        mut self, context: TaskContext[ErasedOwned]
    ) -> TaskOutcome[ErasedOwned]:
        _ = context
        return TaskOutcome[ErasedOwned].success(ErasedOwned(Int(7)))


struct ReturnScope(TaskJob):
    comptime Result = ErasedOwned
    var children: Optional[ChildScope[ErasedOwned]]

    def __init__(out self, var children: ChildScope[ErasedOwned]):
        self.children = children^

    __async def run(
        mut self, context: TaskContext[ErasedOwned]
    ) -> TaskOutcome[ErasedOwned]:
        _ = context
        return TaskOutcome[ErasedOwned].success(
            ErasedOwned(self.children.take())
        )


def test_shutdown_detaches_before_any_result_destructor() raises:
    var ex = Executor[ErasedOwned]()
    var scope = ChildScope(ex)
    var placeholder = ex.spawn(Value())
    var child = ex.spawn(Value())
    assert_true(scope.track(child))
    assert_true(ex.run())
    _ = ex.take_result(placeholder)
    # Reuse the earlier slot for the result that owns this scope. At close its
    # destructor runs before the still-unconsumed child result in the next slot.
    var owner = ex.spawn(ReturnScope(scope^))
    assert_true(owner.id.slot < child.id.slot)
    assert_true(ex.run())
    ex.close()
    assert_equal(ex.worker[].active, 0)
    _ = ex^


def test_unawaited_wait_outlives_closed_owner() raises:
    var ex = Executor[Int]()
    var scope = ChildScope(ex)
    var operation = scope.wait(TaskContext(ex.worker, TaskId()))
    _ = scope^
    ex.close()
    _ = ex^
    _ = operation^


def main() raises:
    test_owned_body_cleanup()
    test_cancel_before_first_resume()
    test_shutdown_detaches_before_any_result_destructor()
    test_unawaited_wait_outlives_closed_owner()
    print(
        "PASS child scope lifetimes: owned body, cancelled cleanup, result destruction order, escaped operation"
    )
