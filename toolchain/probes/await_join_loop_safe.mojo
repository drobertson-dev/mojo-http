"""Supported explicit-while twin of the repeated-join for-loop failure."""

from std.collections import List
from std.os import abort
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.scheduling import TaskId

comptime Events = Pointer[List[Int], MutUntrackedOrigin]
comptime TaskIds = Pointer[List[TaskId], MutUntrackedOrigin]


@no_inline
def append_event(events: Events, value: Int):
    # A synchronous helper keeps List's internal pointers outside coroutine
    # lowering on Mojo 1.1.0; the caller retains the allocation until close.
    events[].append(value)



struct Counter(TaskJob):
    comptime Result = Int
    var count: Int

    def __init__(out self, count: Int):
        self.count = count

    @no_inline
    async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        for _ in range(self.count):
            if not await context.yield_now():
                return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(self.count)



@no_inline
def join_id(ids: TaskIds, offset: Int, index: Int) -> TaskId:
    return ids[][offset + index]


@no_inline
def append_joined(events: Events, id: Int, index: Int, var result: TaskOutcome[Int]):
    # Exercise access to the owned completion after await without bringing its
    # internal Optional storage into coroutine lowering on the pinned compiler.
    if result.is_success():
        events[].append(id * 10 + index + result.take_value())
    else:
        events[].append(-1)


struct CompletedJoiner(TaskJob):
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

    @always_inline
    async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var ids = self.ids
        var events = self.events
        var id = self.id
        var offset = self.offset
        var i = 0
        while i < 4:
            var result = await context.join(join_id(ids, offset, i))
            append_joined(events, id, i, result^)
            i += 1
        return TaskOutcome[Int].success(id)



def main() raises:
    var observations = OwnedPointer(List[Int]())
    var events = observations.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var targets_owner = OwnedPointer(List[TaskId]())
    var targets = targets_owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int](operation_budget=2)
    for _ in range(8):
        targets[].append(executor.spawn(Counter(0)))
    assert_true(executor.run())
    var first = executor.spawn(CompletedJoiner(targets, events, 1, 0))
    var second = executor.spawn(CompletedJoiner(targets, events, 2, 4))
    for i in range(10):
        _ = executor.turn(0, 1)
        print("turn", i, "active", executor.worker[].active, "events", len(events[]))
    for i in range(len(events[])):
        print("event", i, events[][i])
    var completed = executor.worker[].active == 0
    if not completed:
        # This negative compiler probe terminates without entering a miscompiled
        # cancellation loop. Production code must always complete cleanup.
        abort("join for-loop did not complete within ten resumptions")
    _ = executor.cancel(first)
    _ = executor.cancel(second)
    for _ in range(20):
        _ = executor.turn(0, 1)
    print("active after cancellation", executor.worker[].active)
    executor.close()
    assert_true(completed)
    var expected: List[Int] = [10, 20, 11, 12, 21, 22, 13, 23]
    assert_equal(len(events[]), len(expected))
    for i in range(len(expected)):
        assert_equal(events[][i], expected[i])
    _ = targets_owner^
    _ = observations^
    _ = executor^
