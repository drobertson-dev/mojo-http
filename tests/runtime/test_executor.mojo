# Executor behaviour: spawn/join, fairness, timers, cancellation, errors.
# NOTE: no `await` inside `for` loops anywhere (Mojo 1.1.0 miscompiles it).

from std.ffi import external_call, c_int
from std.memory import alloc, dealloc, Layout
from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.platform.clock import monotonic_ns

from mojo_http.runtime import (
    WorkerGroup,
    Channel,
    Runtime,
    Status,
    cancel_requested,
    current_executor,
    now_ns,
    sleep_ms,
    sleep_ns,
    spawn,
    spawn_raising,
    yield_now,
)


# ------------------------------------------------------------------ helpers

struct Log(Movable):
    """Shared event log, heap-allocated and passed to tasks by address."""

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


# ---------------------------------------------------------------- spawn/join

__async def add(a: Int, b: Int) -> Int:
    return a + b


def test_block_on_value() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(add(40, 2)), 42)


__async def square_after_yield(x: Int) -> Int:
    _ = __await yield_now()
    return x * x


__async def fan_out_in() -> Int:
    var h1 = spawn(square_after_yield(2))
    var h2 = spawn(square_after_yield(3))
    var h3 = spawn(square_after_yield(4))
    var a = __await h1^.join()
    var b = __await h2^.join()
    var c = __await h3^.join()
    return a + b + c


def test_spawn_join() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(fan_out_in()), 4 + 9 + 16)


__async def join_already_finished() -> Int:
    var h = spawn(add(1, 2))
    # Let the child run to completion before we join.
    _ = __await yield_now()
    _ = __await yield_now()
    var finished = 100 if h.is_finished() else 0
    return finished + __await h^.join()


def test_join_finished_task() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(join_already_finished()), 103)


__async def returns_string(n: Int) -> String:
    _ = __await yield_now()
    return String("task-") + String(n)


__async def join_string() -> String:
    var h = spawn(returns_string(7))
    return __await h^.join()


def test_non_trivial_result() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(join_string()), "task-7")


# ---------------------------------------------------------------- fairness

__async def stepper(id: Int, steps: Int, log: LogPtr):
    var i = 0
    while i < steps:
        log[].items.append(id * 10 + i)
        _ = __await yield_now()
        i += 1


__async def two_steppers(log: LogPtr):
    var a = spawn(stepper(1, 3, log))
    var b = spawn(stepper(2, 3, log))
    __await a^.join()
    __await b^.join()


def test_yield_round_robin() raises:
    var log = new_log()
    var rt = Runtime()
    rt.block_on(two_steppers(log))
    assert_equal(log_string(log), "10,20,11,21,12,22")
    free_log(log)


# ------------------------------------------------------------------ timers

__async def sleeper(id: Int, ms: Int, log: LogPtr):
    _ = __await sleep_ms(ms)
    log[].items.append(id)
    log[].items.append(now_ns() // 1_000_000)


__async def three_sleepers(log: LogPtr) -> Int:
    var a = spawn(sleeper(1, 30, log))
    var b = spawn(sleeper(2, 10, log))
    var c = spawn(sleeper(3, 20, log))
    __await a^.join()
    __await b^.join()
    __await c^.join()
    return now_ns()


def test_sleep_order_virtual_time() raises:
    var log = new_log()
    var rt = Runtime(manual_clock=True)
    var end = rt.block_on(three_sleepers(log))
    # (id, wake time in ms) pairs in wake order; virtual time jumps, no real wait.
    assert_equal(log_string(log), "2,10,3,20,1,30")
    assert_equal(end, 30 * 1_000_000)
    free_log(log)


__async def equal_deadlines(log: LogPtr):
    var a = spawn(sleeper(1, 5, log))
    var b = spawn(sleeper(2, 5, log))
    var c = spawn(sleeper(3, 5, log))
    __await a^.join()
    __await b^.join()
    __await c^.join()


def test_equal_deadlines_fifo() raises:
    var log = new_log()
    var rt = Runtime(manual_clock=True)
    rt.block_on(equal_deadlines(log))
    assert_equal(log_string(log), "1,5,2,5,3,5")
    free_log(log)


__async def real_sleep() -> Int:
    var t0 = now_ns()
    _ = __await sleep_ms(20)
    return now_ns() - t0


def test_real_clock_sleep() raises:
    var rt = Runtime()
    var elapsed = rt.block_on(real_sleep())
    assert_true(elapsed >= 20_000_000, String("slept only ", elapsed, " ns"))
    assert_true(elapsed < 200_000_000, String("slept too long: ", elapsed, " ns"))


# ------------------------------------------------------------ cancellation

__async def long_sleeper(log: LogPtr) -> Int:
    var st = __await sleep_ms(3_600_000)
    log[].items.append(st.code)
    return now_ns()


__async def cancel_a_sleeper(log: LogPtr) -> Int:
    var h = spawn(long_sleeper(log))
    _ = __await yield_now()  # let it start sleeping
    h.cancel()
    return __await h^.join()


def test_cancel_wakes_sleeper() raises:
    var log = new_log()
    var rt = Runtime(manual_clock=True)
    var woke_at = rt.block_on(cancel_a_sleeper(log))
    assert_equal(log_string(log), String(Status.CANCELLED.code))
    # Woken by the cancel, not by the (hour-long) deadline.
    assert_equal(woke_at, 0)
    free_log(log)


__async def spinner(log: LogPtr) -> Int:
    var n = 0
    while not cancel_requested():
        n += 1
        var st = __await yield_now()
        if not st.ok():
            log[].items.append(st.code)
            break
    return n


__async def cancel_a_spinner(log: LogPtr) -> Int:
    var h = spawn(spinner(log))
    var i = 0
    while i < 5:
        _ = __await yield_now()
        i += 1
    h.cancel()
    return __await h^.join()


def test_cancel_observed_at_yield() raises:
    var log = new_log()
    var rt = Runtime()
    var spins = rt.block_on(cancel_a_spinner(log))
    assert_true(spins >= 4 and spins <= 6, String("spins=", spins))
    assert_equal(log_string(log), String(Status.CANCELLED.code))
    free_log(log)


__async def cancel_before_first_run(log: LogPtr) -> Int:
    var h = spawn(long_sleeper(log))
    h.cancel()  # still READY: flag is seen at its first wait
    return __await h^.join()


def test_cancel_before_start() raises:
    var log = new_log()
    var rt = Runtime(manual_clock=True)
    _ = rt.block_on(cancel_before_first_run(log))
    assert_equal(log_string(log), String(Status.CANCELLED.code))
    free_log(log)


# ----------------------------------------------------------------- errors

__async def fails_after_sleep(code: Int) raises -> Int:
    # Takes an Int, not a String: spawned tasks may not borrow (a String
    # argument would be a reference into the spawner's frame).
    _ = __await sleep_ms(1)
    raise Error("kaboom-", code)


__async def succeeds_raising() raises -> Int:
    _ = __await sleep_ms(1)
    return 5


__async def join_raising(log: LogPtr) -> Int:
    var bad = spawn_raising(fails_after_sleep(7))
    var good = spawn_raising(succeeds_raising())
    var total = 0
    try:
        total += __await bad^.join()
    except e:
        log[].items.append(String(e).byte_length())
    try:
        total += __await good^.join()
    except e:
        log[].items.append(-1)
    return total


def test_raising_tasks() raises:
    var log = new_log()
    var rt = Runtime(manual_clock=True)
    assert_equal(rt.block_on(join_raising(log)), 5)
    assert_equal(log_string(log), "8")  # len("kaboom-7")
    free_log(log)


def test_block_on_raising() raises:
    var rt = Runtime(manual_clock=True)
    var caught = False
    try:
        _ = rt.block_on_raising(fails_after_sleep(1))
    except e:
        caught = String(e) == "kaboom-1"
    assert_true(caught)
    var rt2 = Runtime(manual_clock=True)
    assert_equal(rt2.block_on_raising(succeeds_raising()), 5)


# ------------------------------------------------------------ scale/detach

__async def tick(counter: Pointer[Int, MutUntrackedOrigin], ms: Int):
    _ = __await sleep_ms(ms)
    counter[] += 1


__async def many_waiters(n: Int, counter: Pointer[Int, MutUntrackedOrigin]):
    var i = 0
    while i < n:
        spawn(tick(counter, i % 97)).detach()
        i += 1


def test_many_waiting_tasks() raises:
    var cell = alloc(Layout[Int].single())
    var counter = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    counter[] = 0
    var rt = Runtime(manual_clock=True)
    rt.block_on(many_waiters(10_000, counter))
    var count = counter[]
    dealloc(cell^)
    var ex = rt.executor()
    assert_equal(count, 10_000)
    assert_equal(ex[].live, 0)
    assert_equal(ex[].spawned, 10_001)
    assert_equal(ex[].completed, 10_001)
    _ = rt^  # `ex` does not keep `rt` alive (found by the ASAN lane)


def test_records_are_recycled() raises:
    var cell = alloc(Layout[Int].single())
    var counter = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    counter[] = 0
    var rt = Runtime(manual_clock=True)
    rt.block_on(many_waiters(100, counter))
    rt.block_on(many_waiters(100, counter))
    var count = counter[]
    dealloc(cell^)
    var ex = rt.executor()
    # Second batch reuses the first batch's records.
    assert_true(len(ex[]._records) <= 101, String(len(ex[]._records)))
    assert_equal(count, 200)
    _ = rt^


__async def nap() -> Int:
    _ = __await sleep_ms(50)
    return 1


def test_poll_failure_stops_run() raises:
    # A hard poll failure must end `run` with the errno, not spin forever.
    var rt = Runtime()
    var ex = rt.executor()
    # Teardown must not close the descriptor again (it may be reused).
    var fd = ex[].io.poller.release_descriptor()
    _ = external_call["close", c_int](c_int(fd))
    rt.spawn(nap()).detach()
    assert_false(rt.run())
    assert_equal(ex[].io_error, 9)  # EBADF
    _ = rt^


struct Owner(Movable):
    """Counts its destruction at an address."""

    var at: Int

    def __init__(out self, at: Int):
        self.at = at

    def __deinit__(deinit self):
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=self.at)[] += 1


__async def nap_owning(at: Int) -> Int:
    var o = Owner(at)
    _ = __await sleep_ms(50)
    _ = o^
    return 1


__async def wait_owning(ch: Channel[Int], at: Int) -> Int:
    """Waits for an item nobody sends."""
    var o = Owner(at)
    var st = __await ch.ready()
    _ = o^
    return 1 if st.ok() else 0


__async def deaf_owning(at: Int) -> Int:
    """Told to stop, it goes round again: a task that never returns."""
    var o = Owner(at)
    var turns = 0
    while turns >= 0:
        _ = __await sleep_ms(1)
        _ = __await yield_now()
        turns += 1
    _ = o^
    return turns


def test_tasks_left_at_a_runtimes_end_are_stopped_and_their_locals_destroyed() raises:
    # A poll that fails ends `run` with a task asleep: the runtime's end
    # stops the task, and what it held is destroyed, once.
    var counts = List[Int](length=3, fill=0)
    var at = Int(counts.unsafe_ptr())
    var rt = Runtime()
    var ex = rt.executor()
    var fd = ex[].io.poller.release_descriptor()
    _ = external_call["close", c_int](c_int(fd))
    rt.spawn(nap_owning(at)).detach()
    assert_false(rt.run())
    assert_equal(counts[0], 0)
    _ = rt^
    assert_equal(counts[0], 1)
    # A run that stalls (a task waiting for what never comes): the same.
    var rt2 = Runtime(manual_clock=True)
    var ch = Channel[Int].create_on(rt2.executor(), 1)
    rt2.spawn(wait_owning(ch, at + 8)).detach()
    assert_false(rt2.run())
    assert_equal(counts[1], 0)
    _ = rt2^
    assert_equal(counts[1], 1)
    ch.free()
    # A task that doesn't stop when told, but does give way, is given up
    # on after `WIND_DOWN_RESUMES`: the runtime's end returns, and that
    # task's locals are left. (One that never gives way either keeps
    # running here, as it would at a stop.)
    var rt3 = Runtime()
    var ex3 = rt3.executor()
    var fd3 = ex3[].io.poller.release_descriptor()
    _ = external_call["close", c_int](c_int(fd3))
    rt3.spawn(deaf_owning(at + 16)).detach()
    assert_false(rt3.run())
    var began = monotonic_ns()
    _ = rt3^
    assert_true(monotonic_ns() - began < 2_000_000_000)
    assert_equal(counts[2], 0)
    # More tasks than `WIND_DOWN_RESUMES`, each of which returns when it is
    # told to: every one has its turn.
    var many = List[Int](length=1, fill=0)
    var rt4 = Runtime(manual_clock=True)
    var ch4 = Channel[Int].create_on(rt4.executor(), 1)
    spawn_waiters(rt4, ch4, Int(many.unsafe_ptr()), 5000)
    assert_false(rt4.run())
    assert_equal(many[0], 0)
    _ = rt4^
    assert_equal(many[0], 5000)
    ch4.free()


@no_inline
def spawn_waiters(mut rt: Runtime, ch: Channel[Int], at: Int, n: Int):
    for _ in range(n):
        rt.spawn(wait_owning(ch, at)).detach()


@no_inline
def thread_id() -> Int:
    return external_call["pthread_self", Int]()


@no_inline
def put(at: Int, slot: Int, value: Int):
    Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at + 8 * slot)[] = value


__async def parked_child(at: Int) -> Int:
    """Waits for what never comes; says which thread it is on before, and
    when it is told to stop."""
    var ch = Channel[Int].create(1)
    put(at, 0, thread_id())
    _ = __await ch.ready()
    put(at, 1, thread_id())
    ch.free()
    return 0


__async def root_leaving_a_child(worker: Int, at: Int) -> Int:
    spawn(parked_child(at)).detach()
    _ = __await yield_now()
    return 0


def test_a_workers_leftover_tasks_are_stopped_on_its_own_thread() raises:
    # A worker's root returns with a child parked for good: the worker's run
    # stalls and its thread ends. The child is stopped before that, on the
    # thread it ran on, not later on the thread that frees the group.
    var seen = List[Int](length=2, fill=0)
    var group = WorkerGroup.start[root_leaving_a_child](1, Int(seen.unsafe_ptr()))
    var failures = group.join()
    var here = thread_id()
    _ = group^
    assert_equal(failures, 0)
    assert_true(seen[0] != 0 and seen[0] != here)
    assert_equal(seen[1], seen[0])


__async def wait_far_items(ch: Channel[Int], n: Int) -> Int:
    # Every wait arms a timer an hour out and ends early (an item arrives).
    var got = 0
    while True:
        if got == n:
            return got
        var st = __await ch.ready_until(now_ns() + 3_600_000_000_000)
        if not st.ok():
            return got
        _ = ch.pop()
        got += 1


__async def feed(ch: Channel[Int], n: Int) -> Int:
    var i = 0
    while i < n:
        if ch.try_send(i):
            i += 1
        _ = __await yield_now()
    return i


__async def far_waits_then_sleep(n: Int) -> Int:
    var ch = Channel[Int].create(4)
    var got = spawn(wait_far_items(ch, n))
    _ = __await spawn(feed(ch, n)).join()
    var r = __await got^.join()
    ch.free()
    # Timers still fire after compactions.
    var st = __await sleep_ms(5)
    return r if st.ok() else -1


__async def one_entry_serves_later_waits() -> Int:
    """A task whose waits end early leaves one timer entry, which the waits
    after it use. Which check failed, or 0. (Virtual time.)"""
    var ex = current_executor()
    var ch = Channel[Int].create(4)
    # Three waits, each due later than the last, each ended by an item from
    # another task (which sends one whenever this one is waiting).
    var feeder = spawn(feed(ch, 3))
    _ = __await ch.ready_until(now_ns() + 100_000_000)
    _ = ch.pop()
    _ = __await ch.ready_until(now_ns() + 200_000_000)
    _ = ch.pop()
    _ = __await ch.ready_until(now_ns() + 300_000_000)
    _ = ch.pop()
    _ = __await feeder^.join()
    if len(ex[].timers) != 1:
        return 1  # the first wait's entry, and no other
    # A wait nothing ends: that entry comes up at 100 ms, finds this wait due
    # at 400, and goes back in for then.
    var st = __await ch.ready_until(now_ns() + 400_000_000)
    if st.ok():
        return 2
    if now_ns() != 400_000_000:
        return 3  # timed out when it was due, not when the old entry was
    # A wait due sooner than the task's entry: a new one, the old left behind.
    var again = spawn(feed(ch, 1))
    _ = __await ch.ready_until(now_ns() + 3_600_000_000_000)
    _ = ch.pop()
    _ = __await again^.join()
    var soon = __await ch.ready_until(now_ns() + 5_000_000)
    if soon.ok() or now_ns() != 405_000_000:
        return 4
    if len(ex[].timers) != 1 or ex[].stale_timers != 1:
        return 5  # the hour-long one is still queued, counted as left behind
    ch.free()
    return 0


def test_a_tasks_timer_entry_serves_its_later_waits() raises:
    var rt = Runtime(manual_clock=True)
    assert_equal(rt.block_on(one_entry_serves_later_waits()), 0)
    _ = rt^


def test_stale_timers_are_compacted() raises:
    # Lazy deletion alone keeps one heap entry per early-ended wait until its
    # deadline (here an hour): 20,000 entries. Compaction bounds it.
    var rt = Runtime(manual_clock=True)
    var n = 20_000
    assert_equal(rt.block_on(far_waits_then_sleep(n)), n)
    var ex = rt.executor()
    assert_true(len(ex[].timers) <= 2 * 1024 + 2, String(len(ex[].timers)))
    assert_true(ex[].stale_timers <= len(ex[].timers))
    _ = rt^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
