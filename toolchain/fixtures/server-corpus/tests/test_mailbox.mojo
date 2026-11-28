"""Bounded POD mailbox: FIFO, contention, stop and wake publication."""

from std.collections import List
from std.memory import OwnedPointer
from std.os import abort
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.threads import NativeThread, VoidPtr
from platform.poller import Poller, EVFILT_USER
from platform.socket import EBADF, EBUSY, close
from runtime.mailbox import (
    Mailbox,
    MailboxHandle,
    Message,
    OK,
    FULL,
    EMPTY,
    CLOSED,
)


def test_fifo_wrap_close() raises:
    var owner = Mailbox(3)
    var mailbox = owner.handle()
    var output = Message(91, 92, 93, 94)
    assert_equal(mailbox.capacity(), 3)
    assert_equal(mailbox.try_recv(output), EMPTY)
    assert_equal(output.a, 92)
    assert_true(not mailbox.has_data_or_closed())
    for round in range(200):
        for i in range(3):
            assert_equal(mailbox.try_send(Message(round, i, -i, round + i)), OK)
        assert_equal(mailbox.count(), 3)
        assert_equal(mailbox.try_send(Message()), FULL)
        for i in range(3):
            assert_equal(mailbox.try_recv(output), OK)
            assert_equal(output.kind, round)
            assert_equal(output.a, i)
            assert_equal(output.b, -i)
            assert_equal(output.c, round + i)
    assert_equal(mailbox.try_send(Message(5)), OK)
    assert_equal(mailbox.close(), 0)
    assert_equal(mailbox.close(), 0)
    assert_true(mailbox.has_data_or_closed())
    assert_true(mailbox.is_closed())
    assert_true(not mailbox.stopping())
    assert_equal(mailbox.try_send(Message()), CLOSED)
    assert_equal(mailbox.try_recv(output), OK)
    assert_equal(output.kind, 5)
    assert_equal(mailbox.try_recv(output), CLOSED)
    assert_equal(output.kind, 5)
    _ = owner^


def test_stop_full_and_publish() raises:
    var owner = Mailbox(1)
    var mailbox = owner.handle()
    assert_equal(mailbox.try_send(Message(42)), OK)
    assert_equal(mailbox.request_stop(), 0)
    assert_true(mailbox.stopping())
    assert_equal(mailbox.count(), 1)
    assert_equal(mailbox.try_send(Message()), CLOSED)
    var poller = Poller()
    assert_equal(mailbox.publish_wake_fd(poller.wake_fd()), 0)
    assert_equal(mailbox.publish_wake_fd(poller.wake_fd()), EBUSY)
    assert_true(poller.wait(100_000_000) > 0)
    assert_equal(poller.event(0).filter, EVFILT_USER)
    var output = Message()
    assert_equal(mailbox.try_recv(output), OK)
    assert_equal(output.kind, 42)
    assert_equal(mailbox.try_recv(output), CLOSED)
    mailbox.unpublish_wake_fd()
    assert_equal(mailbox.request_stop(), 0)
    assert_equal(poller.wait(0), 0)
    assert_equal(mailbox.last_wake_error(), 0)
    _ = poller^
    _ = owner^


def test_wake_errors_and_unpublish() raises:
    var owner = Mailbox(2)
    var mailbox = owner.handle()
    assert_equal(mailbox.publish_wake_fd(-1), EBADF)
    # A valid-width but nonexistent fd demonstrates explicit wake failure while
    # queue admission remains unambiguous: the message was accepted exactly once.
    assert_equal(mailbox.publish_wake_fd(0x7FFFFFFF), 0)
    assert_equal(mailbox.try_send(Message(7)), OK)
    assert_equal(mailbox.last_wake_error(), EBADF)
    var output = Message()
    assert_equal(mailbox.try_recv(output), OK)
    assert_equal(output.kind, 7)
    mailbox.unpublish_wake_fd()
    var poller = Poller()
    assert_equal(mailbox.publish_wake_fd(poller.wake_fd()), 0)
    assert_equal(mailbox.try_send(Message(8)), OK)
    assert_true(poller.wait(100_000_000) > 0)
    mailbox.unpublish_wake_fd()
    var fd = poller.release_descriptor()
    assert_equal(close(fd), 0)
    assert_equal(mailbox.close(), 0)
    assert_equal(mailbox.try_recv(output), OK)
    assert_equal(output.kind, 8)
    assert_equal(mailbox.try_recv(output), CLOSED)
    # Diagnostic history remains sticky even after a later successful wake.
    assert_equal(mailbox.last_wake_error(), EBADF)
    _ = poller^
    _ = owner^


struct Producer:
    var mailbox: MailboxHandle
    var id: Int
    var count: Int
    var stopped: Bool

    def __init__(out self, mailbox: MailboxHandle, id: Int, count: Int):
        self.mailbox = mailbox
        self.id = id
        self.count = count
        self.stopped = False


def produce(argument: VoidPtr) abi("C") -> VoidPtr:
    var state = argument.value().unsafe_bitcast[Producer]()
    var deadline = perf_counter_ns() + 10_000_000_000
    var i = 0
    while i < state[].count:
        var status = state[].mailbox.try_send(Message(state[].id, i, ~i, i * 7))
        if status == OK:
            i += 1
        elif status == CLOSED:
            state[].stopped = True
            return VoidPtr()
        elif status != FULL:
            abort("invalid producer status")
        if perf_counter_ns() >= deadline:
            abort("bounded producer timed out")
    return VoidPtr()


def join_all(mut threads: List[NativeThread]):
    for i in range(len(threads)):
        if threads[i].is_joinable() and threads[i].join() != 0:
            abort("test thread join failed")


def test_concurrent_producers() raises:
    var owner = Mailbox(7)
    var mailbox = owner.handle()
    var states = List[OwnedPointer[Producer]]()
    var threads = List[NativeThread]()
    var startup_error = 0
    for id in range(4):
        states.append(OwnedPointer(Producer(mailbox, id, 5_000)))
        threads.append(NativeThread())
        var state = states[id].ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        startup_error = threads[id].start(
            produce, VoidPtr(state.unsafe_bitcast[NoneType]())
        )
        if startup_error != 0:
            break
    if startup_error != 0:
        _ = mailbox.request_stop()
        join_all(threads)
        raise Error("producer startup failed after joining started threads")
    var next = Array[Int, 4](fill=0)
    var output = Message()
    var received = 0
    var bad = False
    var deadline = perf_counter_ns() + 10_000_000_000
    while received < 20_000:
        var status = mailbox.try_recv(output)
        if status == OK:
            if output.kind < 0 or output.kind >= 4:
                bad = True
                break
            if (
                output.a != next[output.kind]
                or output.b != ~output.a
                or output.c != output.a * 7
            ):
                bad = True
                break
            next[output.kind] += 1
            received += 1
        elif status != EMPTY:
            bad = True
            break
        if perf_counter_ns() >= deadline:
            bad = True
            break
    if bad:
        _ = mailbox.request_stop()
    join_all(threads)
    assert_true(not bad)
    assert_equal(received, 20_000)
    for i in range(4):
        assert_equal(next[i], 5_000)
        assert_true(not states[i][].stopped)
    assert_equal(mailbox.count(), 0)
    _ = threads^
    _ = states^
    _ = owner^


def test_close_while_producer_full() raises:
    var owner = Mailbox(1)
    var mailbox = owner.handle()
    assert_equal(mailbox.try_send(Message(99)), OK)
    var state_owner = OwnedPointer(Producer(mailbox, 0, 10_000))
    var state = state_owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var thread = NativeThread()
    assert_equal(
        thread.start(produce, VoidPtr(state.unsafe_bitcast[NoneType]())), 0
    )
    assert_equal(mailbox.request_stop(), 0)
    if thread.join() != 0:
        abort("close/full test failed to join")
    assert_true(state[].stopped)
    var output = Message()
    assert_equal(mailbox.try_recv(output), OK)
    assert_equal(output.kind, 99)
    assert_equal(mailbox.try_recv(output), CLOSED)
    _ = state_owner^
    _ = owner^


def test_cross_thread_notification() raises:
    var owner = Mailbox(2)
    var mailbox = owner.handle()
    var poller = Poller()
    assert_equal(mailbox.publish_wake_fd(poller.wake_fd()), 0)
    var state_owner = OwnedPointer(Producer(mailbox, 3, 1))
    var state = state_owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var thread = NativeThread()
    assert_equal(
        thread.start(produce, VoidPtr(state.unsafe_bitcast[NoneType]())), 0
    )
    var count = poller.wait(100_000_000)
    if thread.join() != 0:
        abort("notification test failed to join")
    mailbox.unpublish_wake_fd()
    assert_true(count > 0)
    assert_equal(poller.event(0).filter, EVFILT_USER)
    var output = Message()
    assert_equal(mailbox.try_recv(output), OK)
    assert_equal(output.kind, 3)
    assert_equal(mailbox.last_wake_error(), 0)
    _ = state_owner^
    _ = poller^
    _ = owner^


def test_publish_close_race() raises:
    var owner = Mailbox(7)
    var mailbox = owner.handle()
    var state_owner = OwnedPointer(Producer(mailbox, 0, 5_000))
    var state = state_owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var thread = NativeThread()
    assert_equal(
        thread.start(produce, VoidPtr(state.unsafe_bitcast[NoneType]())), 0
    )
    var received = 0
    var bad = False
    var output = Message()
    var deadline = perf_counter_ns() + 10_000_000_000
    # The sender keeps running while this thread publishes, unpublishes and
    # closes successive pollers. Numeric descriptor reuse happens naturally.
    while received < 5_000:
        var poller = Poller()
        if mailbox.publish_wake_fd(poller.wake_fd()) != 0:
            bad = True
        for _ in range(32):
            var status = mailbox.try_recv(output)
            if status == OK:
                if output.a != received:
                    bad = True
                received += 1
            elif status != EMPTY:
                bad = True
        mailbox.unpublish_wake_fd()
        _ = poller^
        if bad or perf_counter_ns() >= deadline:
            bad = True
            _ = mailbox.request_stop()
            break
    if thread.join() != 0:
        abort("publish/close race failed to join")
    assert_true(not bad)
    assert_equal(received, 5_000)
    assert_equal(mailbox.last_wake_error(), 0)
    assert_true(not state[].stopped)
    _ = state_owner^
    _ = owner^


struct Receiver:
    var mailbox: MailboxHandle
    var seen: Array[Int, 2_048]

    def __init__(out self, mailbox: MailboxHandle):
        self.mailbox = mailbox
        self.seen = Array[Int, 2_048](fill=0)


def receive_all(argument: VoidPtr) abi("C") -> VoidPtr:
    var state = argument.value().unsafe_bitcast[Receiver]()
    var deadline = perf_counter_ns() + 10_000_000_000
    var output = Message()
    while True:
        var status = state[].mailbox.try_recv(output)
        if status == OK:
            if output.a < 0 or output.a >= 2_048:
                abort("concurrent receiver got malformed message")
            state[].seen[output.a] += 1
        elif status == CLOSED:
            break
        elif status != EMPTY:
            abort("invalid receiver status")
        if perf_counter_ns() >= deadline:
            abort("bounded receiver timed out")
    return VoidPtr()


def test_concurrent_receivers() raises:
    var owner = Mailbox(5)
    var mailbox = owner.handle()
    var first_owner = OwnedPointer(Receiver(mailbox))
    var second_owner = OwnedPointer(Receiver(mailbox))
    var first = first_owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var second = second_owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var threads = List[NativeThread]()
    threads.append(NativeThread())
    threads.append(NativeThread())
    var first_error = threads[0].start(
        receive_all, VoidPtr(first.unsafe_bitcast[NoneType]())
    )
    var second_error = threads[1].start(
        receive_all, VoidPtr(second.unsafe_bitcast[NoneType]())
    )
    if first_error != 0 or second_error != 0:
        _ = mailbox.close()
        join_all(threads)
        raise Error("concurrent receiver startup failed")
    var i = 0
    var bad = False
    var deadline = perf_counter_ns() + 10_000_000_000
    while i < 2_048:
        var status = mailbox.try_send(Message(0, i))
        if status == OK:
            i += 1
        elif status != FULL:
            bad = True
            break
        if perf_counter_ns() >= deadline:
            bad = True
            break
    _ = mailbox.close()
    join_all(threads)
    assert_true(not bad)
    for j in range(2_048):
        assert_equal(first[].seen[j] + second[].seen[j], 1)
    assert_equal(mailbox.count(), 0)
    _ = threads^
    _ = first_owner^
    _ = second_owner^
    _ = owner^


def main() raises:
    test_fifo_wrap_close()
    test_stop_full_and_publish()
    test_wake_errors_and_unpublish()
    test_concurrent_producers()
    test_close_while_producer_full()
    test_cross_thread_notification()
    test_publish_close_race()
    test_concurrent_receivers()
    print(
        "PASS 8 mailbox groups; FIFO, close/stop, wake ownership, concurrent"
        " send/receive"
    )
