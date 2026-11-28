"""Out-of-band drain survives full inboxes, shortens deadlines and escalates."""
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns, sleep
from runtime.executor import Executor, TaskJob, TaskContext, TaskHandle
from runtime.mailbox import Mailbox, Message, OK, FULL
from runtime.outcome import TaskOutcome
from runtime.workers import WorkerGroup, WorkerContext


struct Wait(TaskJob):
    comptime Result = Int
    var worker: WorkerContext
    var mode: Int

    def __init__(out self, worker: WorkerContext, mode: Int):
        self.worker = worker
        self.mode = mode

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var drained = __await self.worker.wait_drain(context)
        if not drained.is_success():
            return TaskOutcome[Int].cancelled()
        self.worker.acknowledge_admission_closed()
        if self.mode:
            _ = __await context.sleep_until(perf_counter_ns() + 60_000_000_000)
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(drained.take_value())


def entry(
    worker: WorkerContext, ex: Executor[Int], mode: Int
) raises -> TaskHandle[Int]:
    return ex.spawn(Wait(worker, mode))


def main() raises:
    var box = Mailbox(1)
    var handle = box.handle()
    assert_equal(handle.try_send(Message()), OK)
    assert_equal(handle.try_send(Message()), FULL)
    _ = handle.request_drain(100)
    _ = handle.request_drain(200)
    assert_equal(handle.control().drain_deadline, 100)
    _ = handle.request_drain(50)
    assert_equal(handle.control().drain_deadline, 50)
    assert_true(not handle.stopping())
    _ = box^
    var group = WorkerGroup.start[entry](2, mailbox_capacity=1)
    var deadline = perf_counter_ns() + 3_000_000_000
    assert_equal(group.send(0, Message()), OK)
    assert_equal(group.send(0, Message()), FULL)
    group.drain(deadline)
    group.drain(deadline + 1_000_000_000)
    assert_equal(group.join(), 0)
    assert_true(group.admission_closed())
    for i in range(2):
        assert_equal(group.result(i).value, deadline)
    _ = group^
    for stop in range(2):
        var pending = WorkerGroup.start[entry](2, 1)
        pending.drain(perf_counter_ns() + 60_000_000_000)
        var began = perf_counter_ns()
        if stop:
            pending.stop()
        else:
            pending.drain(began + 30_000_000)
        assert_equal(pending.join(), 0)
        assert_true(perf_counter_ns() - began < 2_000_000_000)
        for i in range(2):
            assert_true(pending.result(i).cancelled)
        _ = pending^
    print(
        "PASS worker drain: full inbox, early publication, stable deadline, shortening and stop escalation"
    )
