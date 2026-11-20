# Channel behaviour. No `await` inside `for` loops (Mojo 1.1.0).

from std.memory import alloc, dealloc, Layout
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.runtime import (
    Channel,
    Runtime,
    Status,
    now_ns,
    sleep_ms,
    spawn,
    yield_now,
)


struct Log(Movable):
    var items: List[Int]

    def __init__(out self):
        self.items = List[Int]()


comptime LogPtr = Pointer[Log, MutUntrackedOrigin]


def new_log() -> LogPtr:
    var a = alloc(Layout[Log].single())
    a.unsafe_ptr().unsafe_write(Log())
    return LogPtr(unsafe_from_address=Int(a^.unsafe_leak()))


def free_log(p: LogPtr):
    p.unsafe_deinit_pointee()
    p.unsafe_free()


def log_string(p: LogPtr) -> String:
    var s = String()
    var i = 0
    while i < len(p[].items):
        if i > 0:
            s += ","
        s += String(p[].items[i])
        i += 1
    return s


# --------------------------------------------------------------- basics

__async def producer(ch: Channel[Int], start: Int, n: Int) -> Int:
    var i = 0
    while i < n:
        var st = __await ch.reserve()
        if not st.ok():
            return i
        ch.push(start + i)
        i += 1
    return n


__async def consume_all(ch: Channel[Int], log: LogPtr) -> Int:
    # One `append` after the if/else, not one in each arm: on Mojo 1.1.0 the
    # same call in both arms after an await fails to lower (crashers/c05).
    var count = 0
    var done = False
    while not done:
        var st = __await ch.ready()
        var v = -st.code
        if st.ok():
            v = ch.pop()
            count += 1
        else:
            done = True
        log[].items.append(v)
    return count


__async def one_to_one(log: LogPtr) -> Int:
    var ch = Channel[Int].create(2)
    var c = spawn(consume_all(ch, log))
    var sent = __await spawn(producer(ch, 100, 5)).join()
    ch.close()
    var got = __await c^.join()
    ch.free()
    return sent * 100 + got


def test_fifo_and_close() raises:
    var log = new_log()
    var rt = Runtime()
    assert_equal(rt.block_on(one_to_one(log)), 505)
    # Values in order, then CLOSED (-3) once drained.
    assert_equal(log_string(log), "100,101,102,103,104,-3")
    free_log(log)


__async def slow_consumer(ch: Channel[Int], log: LogPtr) -> Int:
    _ = __await sleep_ms(10)
    var n = 0
    while n < 4:
        _ = __await ch.ready()
        log[].items.append(ch.pop())
        log[].items.append(now_ns() // 1_000_000)
        n += 1
    return n


__async def backpressure(log: LogPtr) -> Int:
    # Capacity 1: the producer can only run one item ahead of the consumer.
    var ch = Channel[Int].create(1)
    var c = spawn(slow_consumer(ch, log))
    var t0 = now_ns()
    _ = __await ch.reserve()  # room in the buffer
    ch.push(1)
    _ = __await ch.reserve()  # blocks until the consumer (after 10ms) takes 1
    ch.push(2)
    var blocked_ms = (now_ns() - t0) // 1_000_000
    _ = __await ch.reserve()
    ch.push(3)
    _ = __await ch.reserve()
    ch.push(4)
    _ = __await c^.join()
    ch.free()
    return blocked_ms


def test_backpressure() raises:
    var log = new_log()
    var rt = Runtime(manual_clock=True)
    assert_equal(rt.block_on(backpressure(log)), 10)
    assert_equal(log_string(log), "1,10,2,10,3,10,4,10")
    free_log(log)


__async def fan_in(log: LogPtr) -> Int:
    var ch = Channel[Int].create(4)
    var c = spawn(consume_all(ch, log))
    var p1 = spawn(producer(ch, 10, 3))
    var p2 = spawn(producer(ch, 20, 3))
    var p3 = spawn(producer(ch, 30, 3))
    var total = __await p1^.join() + __await p2^.join() + __await p3^.join()
    ch.close()
    total += __await c^.join()
    ch.free()
    return total


def test_many_producers() raises:
    var log = new_log()
    var rt = Runtime()
    assert_equal(rt.block_on(fan_in(log)), 18)
    var items = log[].items.copy()
    free_log(log)
    assert_equal(len(items), 10)
    var sum = 0
    var i = 0
    while i < 9:
        sum += items[i]
        i += 1
    assert_equal(sum, (10 + 11 + 12) + (20 + 21 + 22) + (30 + 31 + 32))
    assert_equal(items[9], -3)


# ------------------------------------------------------- deadlines/cancel

__async def recv_with_deadline(ch: Channel[Int], ms: Int) -> Int:
    var st = __await ch.ready_until(now_ns() + ms * 1_000_000)
    if st.ok():
        return ch.pop()
    return -st.code


__async def deadline_expires() -> Int:
    var ch = Channel[Int].create(1)
    var got = __await spawn(recv_with_deadline(ch, 50)).join()
    var at = now_ns() // 1_000_000
    ch.free()
    return got * 1000 + at


def test_recv_timeout() raises:
    var rt = Runtime(manual_clock=True)
    # TIMED_OUT (2) at t=50ms
    assert_equal(rt.block_on(deadline_expires()), -2 * 1000 + 50)


__async def delayed_send(ch: Channel[Int], ms: Int, v: Int):
    _ = __await sleep_ms(ms)
    if (__await ch.reserve()).ok():
        ch.push(v)


__async def data_beats_deadline() -> Int:
    var ch = Channel[Int].create(1)
    var r = spawn(recv_with_deadline(ch, 50))
    spawn(delayed_send(ch, 20, 77)).detach()
    var got = __await r^.join()
    # Let the stale 50ms timer entry fire harmlessly.
    _ = __await sleep_ms(100)
    ch.free()
    return got


@no_inline
def parked(ch: Channel[Int]) -> Int:
    """The receivers the channel holds an entry for."""
    return len(ch._st()[].recv_waiters) // 3


__async def poll(ch: Channel[Int], times: Int) -> Int:
    """`times` waits, each given up at its deadline: how many were."""
    var i = 0
    var timed_out = 0
    while i < times:
        var st = __await ch.ready_until(now_ns() + 1_000_000)
        if st.code == Status.TIMED_OUT.code:
            timed_out += 1
        i += 1
    return timed_out


__async def take_one(ch: Channel[Int]) -> Int:
    if (__await ch.ready()).ok():
        return ch.pop()
    return -1


__async def waits_given_up() -> Int:
    """A wait that ends at its deadline leaves nothing behind in the
    channel: alone, and behind a receiver that is still waiting."""
    var ch = Channel[Int].create(1)
    var alone = spawn(poll(ch, 8))
    var polled = __await alone^.join()
    var left = parked(ch)
    var waiting = spawn(take_one(ch))
    _ = __await yield_now()
    var behind = spawn(poll(ch, 8))
    polled += __await behind^.join()
    var left_behind = parked(ch)
    ch.push(7)
    var got = __await waiting^.join()
    var at_end = parked(ch)
    ch.free()
    return polled * 100000 + left * 10000 + left_behind * 1000 + at_end * 100 + got


def test_a_wait_given_up_leaves_no_entry() raises:
    var rt = Runtime(manual_clock=True)
    # 16 timed out; none left alone; one (the receiver still waiting) with
    # the others behind it; none at the end; and that receiver got its 7.
    assert_equal(rt.block_on(waits_given_up()), 16 * 100000 + 0 + 1000 + 0 + 7)


def test_recv_data_before_deadline() raises:
    var rt = Runtime(manual_clock=True)
    assert_equal(rt.block_on(data_beats_deadline()), 77)


__async def cancel_receiver() -> Int:
    var ch = Channel[Int].create(1)
    var h = spawn(recv_with_deadline(ch, 1_000_000))
    _ = __await yield_now()
    h.cancel()
    var got = __await h^.join()
    ch.free()
    return got


def test_cancel_blocked_receiver() raises:
    var rt = Runtime(manual_clock=True)
    assert_equal(rt.block_on(cancel_receiver()), -Status.CANCELLED.code)


__async def send_to_closed() -> Int:
    var ch = Channel[Int].create(1)
    ch.close()
    var st = __await ch.reserve()
    ch.free()
    return st.code


def test_send_after_close() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(send_to_closed()), Status.CLOSED.code)


# ----------------------------------------------------------- fairness

__async def busy_consumer(ch: Channel[Int], log: LogPtr) -> Int:
    # The channel always has data ready, so recv never has to wait. The
    # budget still forces periodic yields.
    var n = 0
    while n < 300:
        var st = __await ch.ready()
        if not st.ok():
            break
        _ = ch.pop()
        n += 1
    log[].items.append(1)
    return n


__async def ticker(log: LogPtr) -> Int:
    var n = 0
    while n < 3:
        log[].items.append(2)
        _ = __await yield_now()
        n += 1
    return n


__async def budget_fairness(log: LogPtr) -> Int:
    var ch = Channel[Int].create(512)
    var i = 0
    while i < 300:
        _ = ch.try_send(i)
        i += 1
    var c = spawn(busy_consumer(ch, log))
    var t = spawn(ticker(log))
    var got = __await c^.join()
    _ = __await t^.join()
    ch.free()
    return got


def test_budget_forces_yield() raises:
    var log = new_log()
    var rt = Runtime()
    assert_equal(rt.block_on(budget_fairness(log)), 300)
    # The ticker must have run before the consumer finished all 300 items.
    var s = log_string(log)
    free_log(log)
    assert_true(s.startswith("2,"), s)


# ------------------------------------------------------- non-trivial T

__async def string_roundtrip() -> String:
    var ch = Channel[String].create(2)
    var hello = String("hello")
    _ = __await ch.reserve()
    ch.push(hello^)
    _ = __await ch.reserve()
    ch.push(String("world"))
    _ = __await ch.ready()
    var a = ch.pop()
    _ = __await ch.ready()
    var b = ch.pop()
    _ = ch.try_send(String("left in buffer"))  # freed by ch.free()
    ch.free()
    return a + " " + b


def test_string_values() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(string_roundtrip()), "hello world")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
