"""Two scoped native tasks exchanging integers through a bounded channel."""
from runtime.channel import Channel
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome


struct Produce(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Int]

    def __init__(out self, channel: Channel[Int, Int]):
        self.channel = channel

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        for value in range(16):
            var sent = __await self.channel.send(context, value)
            if not sent.is_success():
                return TaskOutcome[Int].cancelled()
        self.channel.close()
        return TaskOutcome[Int].success(16)


struct Consume(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Int]

    def __init__(out self, channel: Channel[Int, Int]):
        self.channel = channel

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var sum = 0
        for _ in range(16):
            var received = __await self.channel.receive(context)
            if not received.is_success():
                return TaskOutcome[Int].failed(
                    received.error.code, received.error.message
                )
            sum += received.take_value()
        return TaskOutcome[Int].success(sum)


def main():
    var scope = Executor[Int](real_time=True)
    var channel = Channel[Int, Int](scope, capacity=2)
    var producer = scope.spawn(Produce(channel))
    var consumer = scope.spawn(Consume(channel))
    if scope.run():
        var produced = scope.take_result(producer)
        var consumed = scope.take_result(consumer)
        if produced.is_success() and consumed.is_success():
            print(
                "Sent",
                produced.take_value(),
                "values; sum =",
                consumed.take_value(),
            )
        else:
            print("Pipeline failed or was cancelled")
    scope.close()
