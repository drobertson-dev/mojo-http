"""Deterministic scheduler behavior, using heap-owned observation storage."""

from std.collections import List
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from runtime.scheduling import TaskId

comptime Events = Pointer[List[Int], MutUntrackedOrigin]
comptime TaskIds = Pointer[List[TaskHandle[Int]], MutUntrackedOrigin]


struct ParkTwice(TaskJob):
    comptime Result = Int
    var events: Events

    def __init__(out self, events: Events):
        self.events = events

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        for i in range(2):
            self.events[].append(i)
            if not __await context.park():
                return TaskOutcome[Int].cancelled()
        self.events[].append(2)
        return TaskOutcome[Int].success(2)


struct Counter(TaskJob):
    comptime Result = Int
    var count: Int

    def __init__(out self, count: Int):
        self.count = count

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        for _ in range(self.count):
            if not __await context.yield_now():
                return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(self.count)


@no_inline
__async def nested_leaf(
    context: TaskContext[Int], events: Events, id: Int
) -> Int:
    # Keep a real child frame so both hot-resume suspension sites are tested.
    events[].append(id * 10 + 1)
    if not __await context.yield_now():
        return -1
    events[].append(id * 10 + 2)
    if not __await context.yield_now():
        return -1
    events[].append(id * 10 + 3)
    return id


struct Nested(TaskJob):
    comptime Result = Int
    var events: Events
    var id: Int

    def __init__(out self, events: Events, id: Int):
        self.events = events
        self.id = id

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.events[].append(self.id * 10)
        var result = __await nested_leaf(context, self.events, self.id)
        self.events[].append(self.id * 10 + 9)
        return TaskOutcome[Int].success(result)


struct BudgetJob(TaskJob):
    comptime Result = Int
    var events: Events
    var id: Int
    var use_sleep: Bool

    def __init__(out self, events: Events, id: Int, use_sleep: Bool):
        self.events = events
        self.id = id
        self.use_sleep = use_sleep

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        for i in range(4):
            self.events[].append(self.id * 10 + i)
            if self.use_sleep:
                if not __await context.sleep_until(0):
                    return TaskOutcome[Int].cancelled()
            elif not __await context.checkpoint():
                return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(self.id)


struct Sleeper(TaskJob):
    comptime Result = Int
    var deadline: Int

    def __init__(out self, deadline: Int):
        self.deadline = deadline

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not __await context.sleep_until(self.deadline):
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(self.deadline)


struct RepeatedCompletedJoiner(TaskJob):
    comptime Result = Int
    var ids: TaskIds
    var events: Events
    var id: Int
    var offset: Int

    def __init__(out self, ids: TaskIds, events: Events, id: Int, offset: Int):
        self.ids = ids
        self.events = events
        self.id = id
        self.offset = offset

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        for i in range(4):
            var result = __await context.join(self.ids[][self.offset + i])
            if result.is_success():
                self.events[].append(self.id * 10 + i + result.take_value())
            else:
                self.events[].append(-1)
        return TaskOutcome[Int].success(self.id)


struct CompletedJoiner(TaskJob):
    comptime Result = Int
    var target: TaskHandle[Int]
    var events: Events
    var id: Int

    def __init__(out self, target: TaskHandle[Int], events: Events, id: Int):
        self.target = target
        self.events = events
        self.id = id

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.events[].append(self.id * 10)
        var result = __await context.join(self.target)
        if result.is_success():
            self.events[].append(self.id * 10 + 1 + result.take_value())
        else:
            self.events[].append(-1)
        return TaskOutcome[Int].success(self.id)


struct Joiner(TaskJob):
    comptime Result = Int
    var target: TaskHandle[Int]

    def __init__(out self, target: TaskHandle[Int]):
        self.target = target

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var result = __await context.join(self.target)
        if result.is_success():
            return TaskOutcome[Int].success(result.take_value() + 100)
        return result^


def test_duplicate_and_stale_waits() raises:
    # The owner outlives executor.close(); only raw heap pointers cross awaits.
    var observations = OwnedPointer(List[Int]())
    var events = observations.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int]()
    var id = executor.spawn(ParkTwice(events))
    assert_equal(executor.turn(0, 1), 1)
    var first = executor.wait_token(id).value()
    assert_true(executor.wake(first))
    assert_true(not executor.wake(first))
    assert_equal(len(executor.worker[].ready), 1)
    assert_equal(executor.turn(0, 1), 1)
    var second = executor.wait_token(id).value()
    assert_true(first != second)
    assert_true(not executor.wake(first))
    assert_equal(len(executor.worker[].ready), 0)
    assert_true(executor.wake(second))
    assert_true(executor.run())
    var result = executor.take_result(id)
    assert_equal(result.take_value(), 2)
    assert_equal(len(events[]), 3)
    assert_true(not executor.wake(second))
    var reused = executor.spawn(ParkTwice(events))
    assert_equal(reused.id.slot, id.id.slot)
    assert_true(reused.id.generation != id.id.generation)
    assert_equal(executor.turn(0, 1), 1)
    assert_true(not executor.wake(first))
    assert_true(not executor.wake(second))
    assert_true(not executor.cancel(id))
    assert_equal(len(executor.worker[].ready), 0)
    assert_true(executor.cancel(reused))
    assert_true(executor.run())
    assert_equal(executor.take_result(reused).kind, TaskOutcome[Int].CANCELLED)
    executor.close()
    _ = executor^
    _ = observations^


def test_nested_fifo() raises:
    var observations = OwnedPointer(List[Int]())
    var events = observations.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int]()
    var first = executor.spawn(Nested(events, 1))
    var second = executor.spawn(Nested(events, 2))
    assert_true(executor.run(1))
    var expected: List[Int] = [10, 11, 20, 21, 12, 22, 13, 19, 23, 29]
    assert_equal(len(events[]), len(expected))
    for i in range(len(expected)):
        assert_equal(events[][i], expected[i])
    var a = executor.take_result(first)
    var b = executor.take_result(second)
    assert_equal(a.take_value(), 1)
    assert_equal(b.take_value(), 2)
    assert_equal(executor.worker[].resumes, 6)
    executor.close()
    _ = executor^
    _ = observations^


def test_operation_budget() raises:
    for variant in range(2):
        var observations = OwnedPointer(List[Int]())
        var events = observations.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var executor = Executor[Int](operation_budget=2)
        _ = executor.spawn(BudgetJob(events, 1, variant == 1))
        _ = executor.spawn(BudgetJob(events, 2, variant == 1))
        assert_true(executor.run())
        var expected: List[Int] = [10, 11, 20, 21, 12, 13, 22, 23]
        assert_equal(len(events[]), len(expected))
        for i in range(len(expected)):
            assert_equal(events[][i], expected[i])
        assert_equal(executor.worker[].resumes, 6)
        assert_equal(len(executor.worker[].timers), 0)
        executor.close()
        _ = executor^
        _ = observations^


def test_timers_and_cancellation() raises:
    var executor = Executor[Int]()
    var early = executor.spawn(Sleeper(5))
    var late = executor.spawn(Sleeper(10))
    var cancelled = executor.spawn(Sleeper(1_000_000))
    assert_equal(executor.turn(0), 3)
    assert_equal(len(executor.worker[].timers), 3)
    assert_equal(executor.turn(4), 0)
    assert_equal(executor.turn(5), 1)
    var result = executor.take_result(early)
    assert_equal(result.take_value(), 5)
    var old = executor.wait_token(cancelled).value()
    assert_true(executor.cancel(cancelled))
    assert_equal(len(executor.worker[].timers), 1)
    assert_true(not executor.wake(old))
    assert_true(executor.run(1))
    assert_equal(executor.worker[].now, 10)
    var later = executor.take_result(late)
    assert_equal(later.take_value(), 10)
    assert_equal(
        executor.take_result(cancelled).kind, TaskOutcome[Int].CANCELLED
    )
    assert_equal(len(executor.worker[].timers), 0)
    executor.close()
    _ = executor^


def test_real_clock_timer() raises:
    var executor = Executor[Int](real_time=True)
    var deadline = perf_counter_ns() + 1_000_000
    var id = executor.spawn(Sleeper(deadline))
    assert_true(executor.run(1))
    assert_true(executor.worker[].now >= deadline)
    assert_true(perf_counter_ns() >= deadline)
    var result = executor.take_result(id)
    assert_equal(result.take_value(), deadline)
    executor.close()
    _ = executor^


def test_task_generation_retirement() raises:
    var executor = Executor[Int]()
    var id = executor.spawn(Counter(0))
    assert_true(executor.run())
    # Simulate the otherwise impractical generation boundary only after the
    # task completes, when no continuation can observe the replaced identity.
    executor.worker[].slots[id.id.slot].generation = ~UInt64(0)
    var final_id = TaskHandle(executor.worker, TaskId(id.id.slot, ~UInt64(0)))
    var result = executor.take_result(final_id)
    assert_equal(result.take_value(), 0)
    var replacement = executor.spawn(Counter(0))
    assert_true(replacement.id.slot != id.id.slot)
    assert_true(not executor.cancel(final_id))
    assert_true(not executor.cancel(id))
    assert_true(executor.run())
    executor.close()
    _ = executor^


def test_joins() raises:
    var executor = Executor[Int]()
    var immediate = executor.spawn(Counter(0))
    var immediate_join = executor.spawn(Joiner(immediate))
    assert_true(executor.run())
    assert_equal(executor.worker[].resumes, 2)
    var immediate_result = executor.take_result(immediate_join)
    assert_equal(immediate_result.take_value(), 100)
    assert_equal(executor.take_result(immediate).kind, TaskOutcome[Int].FAILED)
    var pending = executor.spawn(Sleeper(5))
    var pending_join = executor.spawn(Joiner(pending))
    assert_equal(executor.turn(0), 2)
    assert_equal(executor.worker[].record(pending.id)[].joiners.count, 1)
    assert_true(executor.run())
    var pending_result = executor.take_result(pending_join)
    assert_equal(pending_result.take_value(), 105)
    var target = executor.spawn(Sleeper(20))
    var cancelled_join = executor.spawn(Joiner(target))
    assert_equal(executor.turn(5), 2)
    assert_true(executor.cancel(cancelled_join))
    assert_equal(executor.worker[].record(target.id)[].joiners.count, 0)
    assert_true(executor.run())
    assert_equal(
        executor.take_result(cancelled_join).kind, TaskOutcome[Int].CANCELLED
    )
    var target_result = executor.take_result(target)
    assert_equal(target_result.take_value(), 20)
    executor.close()
    _ = executor^


def test_completed_join_budget() raises:
    var observations = OwnedPointer(List[Int]())
    var events = observations.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int](operation_budget=1)
    var first = executor.spawn(Counter(0))
    var second = executor.spawn(Counter(0))
    assert_true(executor.run())
    _ = executor.spawn(CompletedJoiner(first, events, 1))
    _ = executor.spawn(CompletedJoiner(second, events, 2))
    assert_true(executor.run())
    # Both consumers must enter before either finishes its already-ready join.
    var expected: List[Int] = [10, 20, 11, 21]
    assert_equal(len(events[]), len(expected))
    for i in range(len(expected)):
        assert_equal(events[][i], expected[i])
    assert_equal(executor.worker[].resumes, 6)
    executor.close()
    _ = executor^
    _ = observations^


def test_repeated_completed_joins() raises:
    var observations = OwnedPointer(List[Int]())
    var events = observations.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var targets_owner = OwnedPointer(List[TaskHandle[Int]]())
    var targets = targets_owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int](operation_budget=2)
    for _ in range(8):
        targets[].append(executor.spawn(Counter(0)))
    assert_true(executor.run())
    var before = executor.worker[].resumes
    var first = executor.spawn(RepeatedCompletedJoiner(targets, events, 1, 0))
    var second = executor.spawn(RepeatedCompletedJoiner(targets, events, 2, 4))
    for _ in range(6):
        assert_equal(executor.turn(0, 1), 1)
    assert_equal(executor.worker[].active, 0)
    assert_equal(executor.worker[].resumes - before, 6)
    var expected: List[Int] = [10, 20, 11, 12, 21, 22, 13, 23]
    assert_equal(len(events[]), len(expected))
    for i in range(len(expected)):
        assert_equal(events[][i], expected[i])
    var first_result = executor.take_result(first)
    var second_result = executor.take_result(second)
    assert_equal(first_result.take_value(), 1)
    assert_equal(second_result.take_value(), 2)
    for i in range(8):
        assert_equal(
            executor.take_result(targets[][i]).kind, TaskOutcome[Int].FAILED
        )
    executor.close()
    _ = executor^
    _ = targets_owner^
    _ = observations^


def test_many_parked_no_scan() raises:
    var observations = OwnedPointer(List[Int]())
    var events = observations.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int]()
    for _ in range(2048):
        _ = executor.spawn(ParkTwice(events))
    assert_equal(executor.turn(0, 2048), 2048)
    assert_equal(len(executor.worker[].ready), 0)
    assert_true(not executor.run())
    var active = executor.spawn(Counter(40))
    var before = executor.worker[].task_lookups
    assert_equal(executor.turn(0, 20), 20)
    assert_true(executor.worker[].task_lookups - before <= 100)
    assert_equal(executor.worker[].active, 2049)
    assert_true(not executor.run())
    var result = executor.take_result(active)
    assert_equal(result.take_value(), 40)
    assert_equal(executor.worker[].active, 2048)
    executor.close()
    assert_equal(executor.worker[].active, 0)
    assert_equal(executor.worker[].roots_reclaimed, 2049)
    _ = executor^
    _ = observations^


def main() raises:
    test_duplicate_and_stale_waits()
    test_nested_fifo()
    test_operation_budget()
    test_timers_and_cancellation()
    test_real_clock_timer()
    test_task_generation_retirement()
    test_joins()
    test_completed_join_budget()
    test_repeated_completed_joins()
    test_many_parked_no_scan()
    print("PASS 10 executor scheduling groups; 2,048 parked tasks")
