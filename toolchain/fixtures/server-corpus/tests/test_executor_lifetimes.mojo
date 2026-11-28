"""Owned task state, root results, cancellation, and scope cleanup."""

from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob, Worker
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle


struct Counts:
    var payloads: Int
    var locals: Int
    var values: Int
    var payloads_during_resume: Int
    var payloads_before_root_reclaimed: Int
    var locals_during_resume: Int

    def __init__(out self):
        self.payloads = 0
        self.locals = 0
        self.values = 0
        self.payloads_during_resume = 0
        self.payloads_before_root_reclaimed = 0
        self.locals_during_resume = 0


comptime CountsPtr = Pointer[Counts, MutUntrackedOrigin]


struct OwnedValue(Movable):
    var counts: CountsPtr
    var value: Int

    def __init__(out self, counts: CountsPtr, value: Int):
        self.counts = counts
        self.value = value

    def __deinit__(deinit self):
        self.counts[].values += 1


comptime WorkerPtr = Pointer[Worker[OwnedValue], MutUntrackedOrigin]


struct ScopeValue(Movable):
    var counts: CountsPtr
    var worker: WorkerPtr
    var value: Int

    def __init__(out self, counts: CountsPtr, worker: WorkerPtr):
        self.counts = counts
        self.worker = worker
        self.value = 7

    def __deinit__(deinit self):
        self.counts[].locals += 1
        if self.worker[].running:
            self.counts[].locals_during_resume += 1


__async def make_owned(
    context: TaskContext[OwnedValue], counts: CountsPtr
) -> OwnedValue:
    _ = __await context.yield_now()
    return OwnedValue(counts, 29)


struct ImmediateOwnedJob(TaskJob):
    comptime Result = OwnedValue
    var counts: CountsPtr
    var worker: WorkerPtr

    def __init__(out self, counts: CountsPtr, worker: WorkerPtr):
        self.counts = counts
        self.worker = worker

    def __deinit__(deinit self):
        self.counts[].payloads += 1
        if self.worker[].running:
            self.counts[].payloads_during_resume += 1
        if self.worker[].roots_reclaimed < self.counts[].payloads:
            self.counts[].payloads_before_root_reclaimed += 1

    @no_inline
    __async def run(
        mut self, context: TaskContext[OwnedValue]
    ) -> TaskOutcome[OwnedValue]:
        # Counts is heap-owned until after the executor closes. The task's
        # context retains Worker until its root and payload are destroyed.
        var local = ScopeValue(self.counts, self.worker)
        if context.is_cancelled():
            return TaskOutcome[OwnedValue].cancelled()
        return TaskOutcome[OwnedValue].success(
            OwnedValue(self.counts, local.value)
        )


struct NestedOwnedJob(TaskJob):
    comptime Result = OwnedValue
    var counts: CountsPtr
    var worker: WorkerPtr

    def __init__(out self, counts: CountsPtr, worker: WorkerPtr):
        self.counts = counts
        self.worker = worker

    def __deinit__(deinit self):
        self.counts[].payloads += 1
        if self.worker[].running:
            self.counts[].payloads_during_resume += 1
        if self.worker[].roots_reclaimed < self.counts[].payloads:
            self.counts[].payloads_before_root_reclaimed += 1

    @no_inline
    __async def run(
        mut self, context: TaskContext[OwnedValue]
    ) -> TaskOutcome[OwnedValue]:
        # Counts is heap-owned until after the executor closes. The task's
        # context retains Worker until its root and payload are destroyed.
        var local = ScopeValue(self.counts, self.worker)
        var result = __await make_owned(context, self.counts)
        if not __await context.yield_now():
            return TaskOutcome[OwnedValue].cancelled()
        result.value += local.value
        return TaskOutcome[OwnedValue].success(result^)


struct ParkedOwnedJob(TaskJob):
    comptime Result = OwnedValue
    var counts: CountsPtr
    var worker: WorkerPtr

    def __init__(out self, counts: CountsPtr, worker: WorkerPtr):
        self.counts = counts
        self.worker = worker

    def __deinit__(deinit self):
        self.counts[].payloads += 1
        if self.worker[].running:
            self.counts[].payloads_during_resume += 1
        if self.worker[].roots_reclaimed < self.counts[].payloads:
            self.counts[].payloads_before_root_reclaimed += 1

    @no_inline
    __async def run(
        mut self, context: TaskContext[OwnedValue]
    ) -> TaskOutcome[OwnedValue]:
        # Counts is heap-owned until after the executor closes. The task's
        # context retains Worker until its root and payload are destroyed.
        var local = ScopeValue(self.counts, self.worker)
        if not __await context.park():
            return TaskOutcome[OwnedValue].cancelled()
        return TaskOutcome[OwnedValue].success(
            OwnedValue(self.counts, local.value)
        )


struct SleepingOwnedJob(TaskJob):
    comptime Result = OwnedValue
    var counts: CountsPtr
    var worker: WorkerPtr

    def __init__(out self, counts: CountsPtr, worker: WorkerPtr):
        self.counts = counts
        self.worker = worker

    def __deinit__(deinit self):
        self.counts[].payloads += 1
        if self.worker[].running:
            self.counts[].payloads_during_resume += 1
        if self.worker[].roots_reclaimed < self.counts[].payloads:
            self.counts[].payloads_before_root_reclaimed += 1

    @no_inline
    __async def run(
        mut self, context: TaskContext[OwnedValue]
    ) -> TaskOutcome[OwnedValue]:
        # Counts is heap-owned until after the executor closes. The task's
        # context retains Worker until its root and payload are destroyed.
        var local = ScopeValue(self.counts, self.worker)
        if not __await context.sleep_until(1_000_000):
            return TaskOutcome[OwnedValue].cancelled()
        return TaskOutcome[OwnedValue].success(
            OwnedValue(self.counts, local.value)
        )


struct FailedOwnedJob(TaskJob):
    comptime Result = OwnedValue
    var counts: CountsPtr
    var worker: WorkerPtr

    def __init__(out self, counts: CountsPtr, worker: WorkerPtr):
        self.counts = counts
        self.worker = worker

    def __deinit__(deinit self):
        self.counts[].payloads += 1
        if self.worker[].running:
            self.counts[].payloads_during_resume += 1
        if self.worker[].roots_reclaimed < self.counts[].payloads:
            self.counts[].payloads_before_root_reclaimed += 1

    @no_inline
    __async def run(
        mut self, context: TaskContext[OwnedValue]
    ) -> TaskOutcome[OwnedValue]:
        # Counts is heap-owned until after the executor closes. The task's
        # context retains Worker until its root and payload are destroyed.
        var local = ScopeValue(self.counts, self.worker)
        _ = __await context.yield_now()
        if local.value == 7:
            return TaskOutcome[OwnedValue].failed(
                91, "expected explicit failure"
            )
        return TaskOutcome[OwnedValue].success(
            OwnedValue(self.counts, local.value)
        )


struct OwnedJoiner(TaskJob):
    comptime Result = OwnedValue
    var target: TaskHandle[OwnedValue]

    def __init__(out self, target: TaskHandle[OwnedValue]):
        self.target = target

    @no_inline
    __async def run(
        mut self, context: TaskContext[OwnedValue]
    ) -> TaskOutcome[OwnedValue]:
        return __await context.join(self.target)


def consume(var value: OwnedValue) -> Int:
    return value.value


def test_repeated_owned_results() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[OwnedValue]()
    for i in range(1000):
        var id = executor.spawn(NestedOwnedJob(counts, executor.worker))
        assert_true(executor.run(1))
        assert_equal(counts[].payloads, i + 1)
        assert_equal(counts[].locals, i + 1)
        assert_equal(counts[].values, i)
        var result = executor.take_result(id)
        assert_equal(consume(result.take_value()), 36)
        assert_equal(counts[].values, i + 1)
        assert_equal(
            executor.take_result(id).kind, TaskOutcome[OwnedValue].FAILED
        )
    assert_equal(executor.worker[].roots_reclaimed, 1000)
    assert_equal(counts[].payloads_during_resume, 0)
    assert_equal(counts[].payloads_before_root_reclaimed, 0)
    assert_equal(counts[].locals_during_resume, 1000)
    executor.close()
    assert_equal(counts[].values, 1000)
    _ = executor^
    _ = owner^


def test_discarded_results_and_handles() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[OwnedValue]()
    # A TaskHandle[OwnedValue] has no destructive behavior; dropping it leaves scope ownership.
    _ = executor.spawn(NestedOwnedJob(counts, executor.worker))
    _ = executor.spawn(ImmediateOwnedJob(counts, executor.worker))
    assert_true(executor.run())
    assert_equal(counts[].payloads, 2)
    assert_equal(counts[].values, 0)
    executor.close()
    assert_equal(counts[].values, 2)
    executor.close()
    assert_equal(counts[].values, 2)
    _ = executor^
    _ = owner^


def test_owned_join() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[OwnedValue]()
    var source = executor.spawn(NestedOwnedJob(counts, executor.worker))
    var joiner = executor.spawn(OwnedJoiner(source))
    assert_true(executor.run())
    assert_equal(counts[].values, 0)
    var result = executor.take_result(joiner)
    assert_equal(consume(result.take_value()), 36)
    assert_equal(counts[].values, 1)
    assert_equal(
        executor.take_result(source).kind, TaskOutcome[OwnedValue].FAILED
    )
    executor.close()
    assert_equal(counts[].values, 1)
    _ = executor^
    _ = owner^


def test_cancelled_cleanup() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[OwnedValue]()
    var before_start = executor.spawn(ParkedOwnedJob(counts, executor.worker))
    assert_true(executor.cancel(before_start))
    assert_true(executor.run())
    assert_equal(
        executor.take_result(before_start).kind,
        TaskOutcome[OwnedValue].CANCELLED,
    )
    var suspended_owned = executor.spawn(
        NestedOwnedJob(counts, executor.worker)
    )
    assert_equal(executor.turn(0, 2), 2)
    assert_equal(counts[].values, 0)
    assert_true(executor.cancel(suspended_owned))
    assert_true(executor.run())
    assert_equal(
        executor.take_result(suspended_owned).kind,
        TaskOutcome[OwnedValue].CANCELLED,
    )
    assert_equal(counts[].values, 1)
    var parked = executor.spawn(ParkedOwnedJob(counts, executor.worker))
    var sleeping = executor.spawn(SleepingOwnedJob(counts, executor.worker))
    assert_equal(executor.turn(0), 2)
    assert_true(Bool(executor.wait_token(parked)))
    assert_true(Bool(executor.wait_token(sleeping)))
    assert_equal(len(executor.worker[].timers), 1)
    executor.close()
    assert_equal(executor.worker[].active, 0)
    assert_equal(len(executor.worker[].timers), 0)
    assert_equal(counts[].locals, 4)
    assert_equal(counts[].payloads, 4)
    assert_equal(counts[].values, 1)
    assert_equal(counts[].payloads_during_resume, 0)
    assert_equal(counts[].payloads_before_root_reclaimed, 0)
    assert_equal(counts[].locals_during_resume, 4)
    _ = executor^
    _ = owner^


def test_explicit_failure() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[OwnedValue]()
    var id = executor.spawn(FailedOwnedJob(counts, executor.worker))
    assert_true(executor.run())
    var result = executor.take_result(id)
    assert_equal(result.kind, TaskOutcome[OwnedValue].FAILED)
    assert_equal(result.error.code, 91)
    assert_equal(result.error.message, "expected explicit failure")
    assert_equal(counts[].values, 0)
    assert_equal(counts[].payloads, 1)
    assert_equal(counts[].locals, 1)
    executor.close()
    _ = executor^
    _ = owner^


def implicit_scope(counts: CountsPtr):
    var executor = Executor[OwnedValue]()
    _ = executor.spawn(ParkedOwnedJob(counts, executor.worker))
    _ = executor.turn(0)


def test_implicit_scope_cleanup() raises:
    var owner = OwnedPointer(Counts())
    var counts = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    implicit_scope(counts)
    assert_equal(counts[].payloads, 1)
    assert_equal(counts[].locals, 1)
    assert_equal(counts[].values, 0)
    assert_equal(counts[].payloads_during_resume, 0)
    _ = owner^


def main() raises:
    test_repeated_owned_results()
    test_discarded_results_and_handles()
    test_owned_join()
    test_cancelled_cleanup()
    test_explicit_failure()
    test_implicit_scope_cleanup()
    print("PASS 6 executor lifetime groups; 1,000 owned root results")
