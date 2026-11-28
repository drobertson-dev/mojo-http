"""An external driver must preserve deadlines, cancellation and root ownership."""
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns, sleep
from runtime.executor import Executor, TaskContext, TaskHandle, TaskJob
from runtime.outcome import TaskOutcome
from runtime.workers import InlineWorker, WorkerContext
from platform.threads import current_thread


struct Job(TaskJob):
    comptime Result = Int
    var thread: UInt
    var delay: Int

    def __init__(out self, delay: Int):
        self.thread = current_thread()
        self.delay = delay

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not __await context.sleep_until(perf_counter_ns() + self.delay):
            return TaskOutcome[Int].cancelled()
        if current_thread() != self.thread:
            return TaskOutcome[Int].failed(1, "task moved threads")
        return TaskOutcome[Int].success(42)


def entry(worker: WorkerContext, executor: Executor[Int], delay: Int) raises -> TaskHandle[Int]:
    assert_equal(worker.id(), 0)
    return executor.spawn(Job(delay))


def main() raises:
    var worker = InlineWorker.start[entry](2_000_000)
    assert_true(worker.poll_fd() >= 0)
    var began = perf_counter_ns()
    var delay = worker.drive()
    assert_true(delay > 0)
    assert_true(perf_counter_ns() - began < 100_000_000)
    sleep(0.003)
    while worker.drive() != -2:
        pass
    assert_equal(worker.close(), 0)
    assert_equal(worker.close(), 0)
    assert_equal(worker.poll_fd(), -1)
    var cancelled = InlineWorker.start[entry](60_000_000_000)
    assert_true(cancelled.drive() > 0)
    cancelled.stop()
    while cancelled.drive() != -2:
        pass
    assert_equal(cancelled.close(), 0)
    var draining = InlineWorker.start[entry](60_000_000_000)
    _ = draining.drive()
    draining.drain(perf_counter_ns())
    while draining.drive() != -2:
        pass
    assert_equal(draining.close(), 0)
    print("PASS inline worker")
