from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskJob, TaskContext
from runtime.channel import Channel
from runtime.outcome import TaskOutcome


struct Producer(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Int]

    def __init__(out self, channel: Channel[Int, Int]):
        self.channel = channel

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var channel = self.channel
        for i in range(100):
            var sent = __await channel.send(context, i)
            if not sent.is_success():
                return TaskOutcome[Int].cancelled()
        channel.close()
        return TaskOutcome[Int].success(100)


struct Consumer(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Int]

    def __init__(out self, channel: Channel[Int, Int]):
        self.channel = channel

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var channel = self.channel
        var sum = 0
        for _ in range(100):
            var item = __await channel.receive(context)
            if not item.is_success():
                return TaskOutcome[Int].failed(
                    item.error.code, item.error.message
                )
            sum += item.take_value()
        return TaskOutcome[Int].success(sum)


def test_immediate_operations_observe_budget() raises:
    var executor = Executor[Int](operation_budget=2)
    var channel = Channel[Int, Int](executor, 100)
    var first = executor.spawn(Producer(channel))
    var second = executor.spawn(Producer(channel))
    _ = executor.turn(0, 1)
    assert_equal(channel.size(), 1)
    _ = executor.turn(0, 1)
    assert_equal(channel.size(), 2)
    assert_true(executor.cancel(first))
    assert_true(executor.cancel(second))
    assert_true(executor.run())
    assert_equal(executor.take_result(first).kind, TaskOutcome[Int].CANCELLED)
    assert_equal(executor.take_result(second).kind, TaskOutcome[Int].CANCELLED)
    executor.close()


def main() raises:
    test_immediate_operations_observe_budget()
    var executor = Executor[Int]()
    var channel = Channel[Int, Int](executor, 2)
    var producer = executor.spawn(Producer(channel))
    var consumer = executor.spawn(Consumer(channel))
    assert_true(executor.run())
    var produced = executor.take_result(producer)
    var consumed = executor.take_result(consumer)
    assert_equal(produced.take_value(), 100)
    assert_equal(consumed.take_value(), 4950)
    assert_equal(channel.size(), 0)
    assert_equal(channel.waiting_senders(), 0)
    assert_equal(channel.waiting_receivers(), 0)
    executor.close()
    assert_equal(channel.size(), 0)
    print("PASS bounded producer/consumer backpressure")
