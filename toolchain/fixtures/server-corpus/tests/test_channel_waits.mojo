"""Channel notification/deadline races and cancellation use the same wait token."""
from std.collections import Optional
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskJob, TaskContext
from runtime.channel import (
    Channel,
    CHANNEL_CLOSED,
    CHANNEL_TIMEOUT,
    WRONG_WORKER,
)
from runtime.outcome import TaskOutcome


@no_inline
def sent_result(var sent: TaskOutcome[Bool]) -> TaskOutcome[Int]:
    if sent.is_success():
        return TaskOutcome[Int].success(1)
    if sent.kind == TaskOutcome[Bool].CANCELLED:
        return TaskOutcome[Int].cancelled()
    return TaskOutcome[Int].failed(sent.error.code, sent.error.message)


struct Sender(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Int]
    var value: Int
    var deadline: Optional[Int]

    def __init__(
        out self,
        channel: Channel[Int, Int],
        value: Int,
        deadline: Optional[Int] = None,
    ):
        self.channel = channel
        self.value = value
        self.deadline = deadline

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return sent_result(
            __await self.channel.send(context, self.value, self.deadline)
        )


struct Receiver(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Int]
    var deadline: Optional[Int]

    def __init__(
        out self, channel: Channel[Int, Int], deadline: Optional[Int] = None
    ):
        self.channel = channel
        self.deadline = deadline

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return __await self.channel.receive(context, self.deadline)


def test_backpressure_and_cancel() raises:
    var ex = Executor[Int]()
    var ch = Channel[Int, Int](ex, 1)
    var first = ex.spawn(Sender(ch, 11))
    assert_true(ex.run())
    assert_equal(ex.take_result(first).kind, TaskOutcome[Int].SUCCESS)
    var blocked = ex.spawn(Sender(ch, 22, 1000))
    assert_true(ex.run(1))  # Deterministic run advances to timeout.
    var timed = ex.take_result(blocked)
    assert_equal(timed.error.code, CHANNEL_TIMEOUT)
    assert_equal(ch.size(), 1)
    assert_equal(ch.waiting_senders(), 0)
    var cancelled = ex.spawn(Sender(ch, 33, 2000))
    _ = ex.turn(ex.worker[].now, 1)
    var stale = ex.wait_token(cancelled).value()
    assert_equal(ch.waiting_senders(), 1)
    assert_true(ex.cancel(cancelled))
    assert_equal(ch.waiting_senders(), 0)
    assert_equal(len(ex.worker[].timers), 0)
    assert_true(not ex.wake(stale))
    assert_true(ex.run())
    assert_equal(ex.take_result(cancelled).kind, TaskOutcome[Int].CANCELLED)
    var receiver = ex.spawn(Receiver(ch))
    assert_true(ex.run())
    var got = ex.take_result(receiver)
    assert_equal(got.take_value(), 11)
    ex.close()


def test_success_cancels_timer() raises:
    var ex = Executor[Int]()
    var ch = Channel[Int, Int](ex, 1)
    var receiver = ex.spawn(Receiver(ch, 5))
    _ = ex.turn(0, 1)
    var old = ex.wait_token(receiver).value()
    var sender = ex.spawn(Sender(ch, 42))
    _ = ex.turn(4, 1)
    assert_equal(len(ex.worker[].timers), 0)
    assert_equal(ch.waiting_receivers(), 0)
    assert_true(not ex.wake(old))
    _ = ex.turn(5, 1)
    var got = ex.take_result(receiver)
    assert_equal(got.take_value(), 42)
    assert_equal(ex.take_result(sender).kind, TaskOutcome[Int].SUCCESS)
    ex.close()


def test_timeout_wins() raises:
    var ex = Executor[Int]()
    var ch = Channel[Int, Int](ex, 1)
    var receiver = ex.spawn(Receiver(ch, 5))
    _ = ex.turn(0, 1)
    var old = ex.wait_token(receiver).value()
    var sender = ex.spawn(Sender(ch, 7))
    _ = ex.turn(5, 1)  # Timer wins registration before queued sender runs.
    assert_true(ex.run())
    assert_equal(ex.take_result(receiver).error.code, CHANNEL_TIMEOUT)
    assert_equal(ex.take_result(sender).kind, TaskOutcome[Int].SUCCESS)
    assert_true(not ex.wake(old))
    assert_equal(ch.size(), 1)
    assert_equal(ch.waiting_receivers(), 0)
    assert_equal(len(ex.worker[].timers), 0)
    ex.close()


def test_close_and_scope_handles() raises:
    var ex = Executor[Int]()
    var ch = Channel[Int, Int](ex, 1)
    var receiver = ex.spawn(Receiver(ch, 500))
    _ = ex.turn(0, 1)
    ch.close()
    assert_equal(ch.waiting_receivers(), 0)
    assert_equal(len(ex.worker[].timers), 0)
    assert_true(ex.run())
    assert_equal(ex.take_result(receiver).error.code, CHANNEL_CLOSED)
    var sender = ex.spawn(Sender(ch, 1))
    assert_true(ex.run())
    assert_equal(ex.take_result(sender).error.code, CHANNEL_CLOSED)
    ex.close()
    ch.close()
    assert_equal(ch.size(), 0)
    _ = ex^  # Channel keeps only the closed worker control block alive.
    assert_equal(ch.waiting_senders(), 0)
    assert_equal(ch.waiting_receivers(), 0)


def test_close_drains_and_rejects_blocked_send() raises:
    var ex = Executor[Int]()
    var ch = Channel[Int, Int](ex, 1)
    _ = ex.spawn(Sender(ch, 8))
    _ = ex.turn(0, 1)
    var blocked = ex.spawn(Sender(ch, 9))
    _ = ex.turn(0, 1)
    assert_equal(ch.waiting_senders(), 1)
    ch.close()
    assert_true(ex.run())
    assert_equal(ex.take_result(blocked).error.code, CHANNEL_CLOSED)
    var receiver = ex.spawn(Receiver(ch))
    assert_true(ex.run())
    var got = ex.take_result(receiver)
    assert_equal(got.take_value(), 8)
    var empty = ex.spawn(Receiver(ch))
    assert_true(ex.run())
    assert_equal(ex.take_result(empty).error.code, CHANNEL_CLOSED)
    ex.close()


def test_foreign_worker() raises:
    var owner = Executor[Int]()
    var other = Executor[Int]()
    var ch = Channel[Int, Int](owner, 1)
    var id = other.spawn(Receiver(ch))
    assert_true(other.run())
    assert_equal(other.take_result(id).error.code, WRONG_WORKER)
    other.close()
    owner.close()


def test_cancel_receiver() raises:
    var ex = Executor[Int]()
    var ch = Channel[Int, Int](ex, 1)
    var receiver = ex.spawn(Receiver(ch, 500))
    _ = ex.turn(0, 1)
    var stale = ex.wait_token(receiver).value()
    assert_true(ex.cancel(receiver))
    assert_equal(ch.waiting_receivers(), 0)
    assert_equal(len(ex.worker[].timers), 0)
    assert_true(not ex.wake(stale))
    assert_true(ex.run())
    assert_equal(ex.take_result(receiver).kind, TaskOutcome[Int].CANCELLED)
    ex.close()


def main() raises:
    test_backpressure_and_cancel()
    test_success_cancels_timer()
    test_timeout_wins()
    test_close_and_scope_handles()
    test_close_drains_and_rejects_blocked_send()
    test_foreign_worker()
    test_cancel_receiver()
    print("PASS 7 channel wait, deadline, close and ownership groups")
