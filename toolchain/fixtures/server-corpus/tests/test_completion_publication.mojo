"""A result is unavailable until root and job reclamation have finished."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob, TaskHandle
from runtime.outcome import TaskOutcome


struct Counts:
    var drops: Int
    var result_code: Int
    var was_complete: Bool
    var cancelled: Bool

    def __init__(out self):
        self.drops = 0
        self.result_code = 0
        self.was_complete = False
        self.cancelled = False


struct Reentrant(TaskJob):
    comptime Result = Int
    var counts: Pointer[Counts, MutUntrackedOrigin]
    var handle: TaskHandle[Int]

    def __init__(out self, counts: Pointer[Counts, MutUntrackedOrigin]):
        self.counts = counts
        self.handle = TaskHandle[Int]()

    def __deinit__(deinit self):
        self.counts[].drops += 1
        if self.counts[].drops == 1:
            self.counts[].was_complete = self.handle.complete()
            self.counts[].cancelled = self.handle.cancel()
            var result = self.handle.take_result()
            self.counts[].result_code = result.error.code

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.handle = context.handle()
        return TaskOutcome[Int].success(42)


def main() raises:
    var counts = OwnedPointer(Counts())
    var ex = Executor[Int]()
    var task = ex.spawn(
        Reentrant(counts.ptr().unsafe_origin_cast[MutUntrackedOrigin]())
    )
    assert_true(ex.run())
    assert_equal(counts[].drops, 1)
    assert_equal(counts[].result_code, 2)
    assert_true(not counts[].was_complete)
    assert_true(not counts[].cancelled)
    assert_true(task.complete())
    var result = ex.take_result(task)
    assert_equal(result.take_value(), 42)
    ex.close()
    _ = counts^
    print("PASS result publication follows root and payload reclamation")
