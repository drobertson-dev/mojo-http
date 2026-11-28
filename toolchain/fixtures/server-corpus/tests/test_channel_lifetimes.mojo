"""Owned channel values and cancellation release exactly once."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskJob, TaskContext
from runtime.channel import Channel, CHANNEL_CLOSED
from runtime.outcome import TaskOutcome


struct Value(Movable):
    var drops: Pointer[Int, MutUntrackedOrigin]
    var number: Int

    def __init__(
        out self, drops: Pointer[Int, MutUntrackedOrigin], number: Int
    ):
        self.drops = drops
        self.number = number

    def __deinit__(deinit self):
        self.drops[] += 1


@no_inline
def sent_result(var result: TaskOutcome[Bool]) -> TaskOutcome[Int]:
    if result.is_success():
        return TaskOutcome[Int].success(1)
    if result.kind == TaskOutcome[Bool].CANCELLED:
        return TaskOutcome[Int].cancelled()
    return TaskOutcome[Int].failed(result.error.code, result.error.message)


@no_inline
def received_result(var result: TaskOutcome[Value]) -> TaskOutcome[Int]:
    if result.is_success():
        var value = result.take_value()
        return TaskOutcome[Int].success(value.number)
    if result.kind == TaskOutcome[Value].CANCELLED:
        return TaskOutcome[Int].cancelled()
    return TaskOutcome[Int].failed(result.error.code, result.error.message)


struct Sender(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Value]
    var drops: Pointer[Int, MutUntrackedOrigin]
    var number: Int

    def __init__(
        out self,
        channel: Channel[Int, Value],
        drops: Pointer[Int, MutUntrackedOrigin],
        number: Int,
    ):
        self.channel = channel
        self.drops = drops
        self.number = number

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return sent_result(
            __await self.channel.send(context, Value(self.drops, self.number))
        )


struct Receiver(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Value]

    def __init__(out self, channel: Channel[Int, Value]):
        self.channel = channel

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return received_result(__await self.channel.receive(context))


def test_owned_payloads() raises:
    var owner = OwnedPointer(Int(0))
    var drops = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var ex = Executor[Int]()
    var ch = Channel[Int, Value](ex, 1)
    var first = ex.spawn(Sender(ch, drops, 42))
    assert_true(ex.run())
    assert_equal(ex.take_result(first).kind, TaskOutcome[Int].SUCCESS)
    assert_equal(drops[], 0)
    var blocked = ex.spawn(Sender(ch, drops, 43))
    _ = ex.turn(0, 1)
    assert_equal(ch.waiting_senders(), 1)
    assert_true(ex.cancel(blocked))
    assert_true(ex.run())
    assert_equal(ex.take_result(blocked).kind, TaskOutcome[Int].CANCELLED)
    assert_equal(drops[], 1)
    var receiver = ex.spawn(Receiver(ch))
    assert_true(ex.run())
    var result = ex.take_result(receiver)
    assert_equal(result.take_value(), 42)
    assert_equal(drops[], 2)
    ch.close()
    var rejected = ex.spawn(Sender(ch, drops, 44))
    assert_true(ex.run())
    assert_equal(ex.take_result(rejected).error.code, CHANNEL_CLOSED)
    assert_equal(drops[], 3)
    ex.close()
    assert_equal(drops[], 3)
    _ = owner^


def test_scope_discards_buffer_and_cancelled_item() raises:
    var owner = OwnedPointer(Int(0))
    var drops = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var ex = Executor[Int]()
    var ch = Channel[Int, Value](ex, 1)
    _ = ex.spawn(Sender(ch, drops, 1))
    _ = ex.spawn(Sender(ch, drops, 2))
    _ = ex.turn(0, 2)
    assert_equal(drops[], 0)
    assert_equal(ch.size(), 1)
    assert_equal(ch.waiting_senders(), 1)
    ex.close()
    assert_equal(drops[], 2)
    _ = ex^
    ch.close()
    assert_equal(ch.size(), 0)
    _ = owner^


def test_repeated_owned_transfers() raises:
    var owner = OwnedPointer(Int(0))
    var drops = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var ex = Executor[Int]()
    var ch = Channel[Int, Value](ex, 1)
    for i in range(1000):
        var receiver = ex.spawn(Receiver(ch))
        var sender = ex.spawn(Sender(ch, drops, i))
        assert_true(ex.run())
        var result = ex.take_result(receiver)
        assert_equal(result.take_value(), i)
        assert_equal(ex.take_result(sender).kind, TaskOutcome[Int].SUCCESS)
        assert_equal(drops[], i + 1)
    assert_equal(ch.waiting_senders(), 0)
    assert_equal(ch.waiting_receivers(), 0)
    ex.close()
    assert_equal(drops[], 1000)
    _ = owner^


def main() raises:
    test_owned_payloads()
    test_scope_discards_buffer_and_cancelled_item()
    test_repeated_owned_transfers()
    print("PASS 3 channel lifetime groups; 1,000 owned transfers")
