from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome


struct Counter(TaskJob):
    comptime Result = Int
    var count: Int

    def __init__(out self, count: Int):
        self.count = count

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        for _ in range(self.count):
            if not __await context.yield_now():
                return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(self.count)


def main() raises:
    var executor = Executor[Int]()
    var first = executor.spawn(Counter(3))
    var second = executor.spawn(Counter(4))
    assert_true(executor.run())
    var a = executor.take_result(first)
    var b = executor.take_result(second)
    assert_equal(a.take_value(), 3)
    assert_equal(b.take_value(), 4)
    assert_equal(executor.worker[].resumes, 9)
    assert_equal(executor.worker[].roots_reclaimed, 2)
    executor.close()
    print("PASS executor owned jobs and FIFO yielding")
