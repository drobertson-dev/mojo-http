from std.collections import List
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome

comptime Events = Pointer[List[Int], MutUntrackedOrigin]

@no_inline
def append_event(events: Events, value: Int):
    events[].append(value)

struct Job(TaskJob):
    comptime Result = Int
    var events: Events
    def __init__(out self, events: Events):
        self.events = events
    async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var events = self.events
        for i in range(2):
            append_event(events, i)
            if not await context.park():
                return TaskOutcome[Int].cancelled()
        append_event(events, 2)
        return TaskOutcome[Int].success(2)

def main() raises:
    var observations = OwnedPointer(List[Int]())
    var events = observations.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int]()
    for i in range(1000):
        var id = executor.spawn(Job(events))
        assert_equal(executor.turn(0, 1), 1)
        var first = executor.wait_token(id).value()
        assert_true(executor.wake(first))
        assert_true(not executor.wake(first))
        assert_equal(executor.turn(0, 1), 1)
        var second = executor.wait_token(id).value()
        assert_true(not executor.wake(first))
        assert_true(executor.wake(second))
        assert_true(executor.run())
        var result = executor.take_result(id)
        assert_equal(result.take_value(), 2)
        assert_equal(len(events[]), (i + 1) * 3)
        assert_equal(events[][len(events[]) - 1], 2)
        assert_true(not executor.wake(second))
    assert_equal(executor.worker[].roots_reclaimed, 1000)
    var cancelled = executor.spawn(Job(events))
    assert_equal(executor.turn(0), 1)
    assert_true(executor.cancel(cancelled))
    assert_true(executor.run())
    assert_equal(executor.take_result(cancelled).kind, TaskOutcome[Int].CANCELLED)
    executor.close()
    _ = observations^
    print("PASS 1,000 loop/heap-list lifecycles, stale/duplicate wake and cancellation")
