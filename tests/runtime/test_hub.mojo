# The hub (runtime/hub.mojo): messages between tasks, on one worker and
# across workers on native threads; a mailbox's bound, its deadline,
# cancellation, closing, and a group stopped with readers waiting.

from std.atomic import Atomic, Ordering
from std.memory.alloc import unsafe_alloc
from std.testing import assert_equal, assert_true, TestSuite
from std.time import sleep

from mojo_http.runtime import Hub, Mailbox, Runtime, Status, WorkerGroup, now_ns, sleep_ms, spawn, yield_now

comptime _Notes = Pointer[List[String], MutUntrackedOrigin]


@no_inline
def note(dest: Int, var s: String):
    _Notes(unsafe_from_address=dest)[].append(s^)


@no_inline
def hub_at(addr: Int) -> Hub:
    return Pointer[Hub, MutUntrackedOrigin](unsafe_from_address=addr)[]


@no_inline
def said(box: Mailbox, st: Status) -> String:
    """`topic=text` for a message, else the status."""
    if st == Status.OK:
        return String(box.topic(), "=", box.text())
    return String(st)


@no_inline
def number(i: Int) -> String:
    return String(i)


# ------------------------------------------------------------ one worker


__async def in_order(hub_addr: Int, dest: Int) -> Int:
    var hub = hub_at(hub_addr)
    var box = hub.subscribe("a")
    note(dest, String(box.ok(), " ", hub.subscribers("a"), " ", hub.subscribers("b")))  # 0
    note(dest, String(hub.publish("a", "one"), hub.publish("a", "two"), hub.publish("b", "none"), " ", box.pending()))  # 1
    var s1 = __await box.next()
    note(dest, said(box, s1))  # 2
    var s2 = __await box.next()
    note(dest, said(box, s2))  # 3
    var s3 = __await box.next(now_ns() + 20_000_000)
    note(dest, said(box, s3))  # 4
    _ = box^
    note(dest, String(hub.subscribers("a"), " ", hub.publish("a", "late")))  # 5
    return 0


def test_messages_in_order_then_a_deadline() raises:
    var hub = Hub()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(in_order(Int(Pointer(to=hub)), Int(Pointer(to=out))))
    _ = rt^
    _ = hub^
    assert_equal(len(out), 6)
    assert_equal(out[0], "True 1 0")
    assert_equal(out[1], "110 2")
    assert_equal(out[2], "a=one")
    assert_equal(out[3], "a=two")
    assert_equal(out[4], String(Status.TIMED_OUT))
    assert_equal(out[5], "0 0")


@no_inline
def publish_numbers(hub_addr: Int, topic: StaticString, n: Int) -> Int:
    var hub = hub_at(hub_addr)
    var took = 0
    for i in range(n):
        took += hub.publish(topic, String(i))
    return took


__async def bounded(hub_addr: Int, dest: Int) -> Int:
    var hub = hub_at(hub_addr)
    var box = hub.subscribe("n", 4)
    note(dest, String(publish_numbers(hub_addr, "n", 10), " ", box.pending(), " ", box.dropped()))  # 0
    var k = 0
    while k < 4:
        var st = __await box.next()
        note(dest, said(box, st))  # 1-4
        k += 1
    note(dest, String(box.pending()))  # 5
    return 0


def test_a_full_mailbox_drops_its_oldest() raises:
    var hub = Hub()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(bounded(Int(Pointer(to=hub)), Int(Pointer(to=out))))
    _ = rt^
    _ = hub^
    assert_equal(len(out), 6)
    assert_equal(out[0], "10 4 6")
    assert_equal(out[1], "n=6")
    assert_equal(out[4], "n=9")
    assert_equal(out[5], "0")


__async def several(hub_addr: Int, dest: Int) -> Int:
    var hub = hub_at(hub_addr)
    var names = List[String]()
    names.append("x")
    names.append("y")
    names.append("x")
    var box = hub.subscribe(names)
    note(dest, String(hub.subscribers("x"), hub.subscribers("y"), hub.publish("y", "1"), hub.publish("x", "2")))  # 0
    var s1 = __await box.next()
    note(dest, said(box, s1))  # 1
    var s2 = __await box.next()
    note(dest, said(box, s2))  # 2
    return 0


def test_one_mailbox_for_several_topics() raises:
    var hub = Hub()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(several(Int(Pointer(to=hub)), Int(Pointer(to=out))))
    _ = rt^
    _ = hub^
    assert_equal(len(out), 3)
    assert_equal(out[0], "1111")
    assert_equal(out[1], "y=1")
    assert_equal(out[2], "x=2")


__async def reader(hub_addr: Int, dest: Int) -> Int:
    var hub = hub_at(hub_addr)
    var box = hub.subscribe("r")
    var st = __await box.next()
    note(dest, said(box, st))
    var again = __await box.next()
    note(dest, said(box, again))
    return 0


__async def cancelled_then_published(hub_addr: Int, dest: Int) -> Int:
    var hub = hub_at(hub_addr)
    var h = spawn(reader(hub_addr, dest))
    _ = __await yield_now()
    note(dest, String(hub.subscribers("r")))  # 0
    h.cancel()
    _ = __await h^.join()  # the reader notes CANCELLED twice (1, 2) and ends
    note(dest, String(hub.subscribers("r"), " ", hub.publish("r", "nobody")))  # 3
    return 0


def test_a_cancelled_reader_and_its_mailbox_gone() raises:
    var hub = Hub()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(cancelled_then_published(Int(Pointer(to=hub)), Int(Pointer(to=out))))
    _ = rt^
    _ = hub^
    assert_equal(len(out), 4)
    assert_equal(out[0], "1")
    assert_equal(out[1], String(Status.CANCELLED))
    assert_equal(out[2], String(Status.CANCELLED))
    assert_equal(out[3], "0 0")


__async def woken_by_a_message(hub_addr: Int, dest: Int) -> Int:
    var hub = hub_at(hub_addr)
    var h = spawn(reader(hub_addr, dest))
    _ = __await sleep_ms(5)
    note(dest, String(hub.publish("r", "first")))  # 0, then the reader's 1
    _ = __await sleep_ms(5)
    hub.close()  # the reader's second `next`: CLOSED (2)
    _ = __await h^.join()
    var late = hub.subscribe("r")
    note(dest, String(late.ok(), " ", hub.publish("r", "x")))  # 3
    var st = __await late.next()
    note(dest, String(st))  # 4
    return 0


def test_a_waiting_reader_woken_then_the_hub_closed() raises:
    var hub = Hub()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(woken_by_a_message(Int(Pointer(to=hub)), Int(Pointer(to=out))))
    _ = rt^
    _ = hub^
    assert_equal(len(out), 5)
    assert_equal(out[0], "1")
    assert_equal(out[1], "r=first")
    assert_equal(out[2], String(Status.CLOSED))
    assert_equal(out[3], "False 0")
    assert_equal(out[4], String(Status.CLOSED))


# ---------------------------------------------------------- across workers

comptime WORKERS = 4
comptime EACH = 2000


struct Shared(Movable):
    var hub: Hub
    var got: List[Int]
    """Per worker: messages received."""
    var bad: List[Int]
    """Per worker: messages out of their publisher's order."""
    var done: Atomic[Int]
    var publish_too: Bool

    def __init__(out self, publish_too: Bool):
        self.hub = Hub()
        self.got = List[Int](length=WORKERS, fill=0)
        self.bad = List[Int](length=WORKERS, fill=0)
        self.done = Atomic[Int](0)
        self.publish_too = publish_too


comptime _SharedPtr = Pointer[Shared, MutUntrackedOrigin]


@no_inline
def shared_hub(arg: Int) -> Hub:
    return _SharedPtr(unsafe_from_address=arg)[].hub


@no_inline
def subscribe_all(arg: Int) -> Mailbox:
    return shared_hub(arg).subscribe("all", 100_000)


@no_inline
def everyone_in(arg: Int) -> Bool:
    return shared_hub(arg).subscribers("all") == WORKERS


@no_inline
def publishes(arg: Int) -> Bool:
    return _SharedPtr(unsafe_from_address=arg)[].publish_too


@no_inline
def publish_mine(arg: Int, worker: Int):
    """`worker:i` for each i, in order."""
    var hub = shared_hub(arg)
    for i in range(EACH):
        _ = hub.publish("all", String(worker, ":", i))


@no_inline
def tally(arg: Int, worker: Int, box: Mailbox, mut last: List[Int]) -> Bool:
    """Count the message; whether it was the last one expected here."""
    var s = _SharedPtr(unsafe_from_address=arg)
    var text = String(box.text())
    var colon = text.find(":").or_else(-1)
    var from_worker = -1
    var index = -1
    try:
        from_worker = Int(text[byte=:colon])
        index = Int(text[byte = colon + 1 :])
    except:
        pass
    if from_worker < 0 or from_worker >= len(last) or index != last[from_worker] + 1:
        s[].bad[worker] += 1
    else:
        last[from_worker] = index
    s[].got[worker] += 1
    var want = EACH * (WORKERS if s[].publish_too else 1)
    if s[].got[worker] == want:
        _ = s[].done.fetch_add[ordering=Ordering.acquire_release](1)
        return True
    return False


@no_inline
def fresh_last() -> List[Int]:
    return List[Int](length=WORKERS + 1, fill=-1)


__async def publisher(worker: Int, arg: Int) -> Int:
    while not everyone_in(arg):
        _ = __await sleep_ms(1)
    publish_mine(arg, worker)
    return 0


__async def member(worker: Int, arg: Int) -> Int:
    """Subscribes, publishes its own run if the test says so, and reads
    until it has everything; then waits to be stopped."""
    var box = subscribe_all(arg)
    var last = fresh_last()
    if publishes(arg):
        spawn(publisher(worker, arg)).detach()
    while True:
        var st = __await box.next()
        if st != Status.OK:
            return 0 if st == Status.CANCELLED else 1
        _ = tally(arg, worker, box, last)


def _wait_done(sh: _SharedPtr, want: Int, seconds: Int) -> Bool:
    for _ in range(seconds * 200):
        if sh[].done.load[ordering=Ordering.acquire]() >= want:
            return True
        sleep(0.005)
    return False


def test_published_from_a_thread_to_every_worker() raises:
    var sh = unsafe_alloc[Shared](1)
    sh.unsafe_write(Shared(False))
    var group = WorkerGroup.start[member](WORKERS, Int(sh))
    var hub = sh[].hub
    for _ in range(2000):
        if hub.subscribers("all") == WORKERS:
            break
        sleep(0.001)
    assert_equal(hub.subscribers("all"), WORKERS)
    # From this thread, which runs no executor: "4:i" (no worker is 4).
    var took = 0
    for i in range(EACH):
        took += hub.publish("all", String(WORKERS, ":", i))
    var finished = _wait_done(sh, WORKERS, 20)
    group.stop()
    var failures = group.join()
    var got = sh[].got.copy()
    var bad = sh[].bad.copy()
    _ = hub^
    sh.unsafe_deinit_pointee()
    sh.unsafe_free()
    assert_true(finished, "not every worker received everything")
    assert_equal(failures, 0)
    assert_equal(took, WORKERS * EACH)
    for w in range(WORKERS):
        assert_equal(got[w], EACH)
        assert_equal(bad[w], 0)


def test_every_worker_publishes_to_every_worker() raises:
    var sh = unsafe_alloc[Shared](1)
    sh.unsafe_write(Shared(True))
    var group = WorkerGroup.start[member](WORKERS, Int(sh))
    var finished = _wait_done(sh, WORKERS, 30)
    group.stop()
    var failures = group.join()
    var got = sh[].got.copy()
    var bad = sh[].bad.copy()
    sh.unsafe_deinit_pointee()
    sh.unsafe_free()
    assert_true(finished, "not every worker received everything")
    assert_equal(failures, 0)
    for w in range(WORKERS):
        # Each publisher's messages arrive in its own order, whatever the
        # order between publishers.
        assert_equal(got[w], WORKERS * EACH)
        assert_equal(bad[w], 0)


def test_a_group_stopped_with_readers_waiting() raises:
    var sh = unsafe_alloc[Shared](1)
    sh.unsafe_write(Shared(False))
    var group = WorkerGroup.start[member](WORKERS, Int(sh))
    var hub = sh[].hub
    for _ in range(2000):
        if hub.subscribers("all") == WORKERS:
            break
        sleep(0.001)
    group.stop()
    var failures = group.join()
    var left = hub.subscribers("all")
    var took = hub.publish("all", "after")
    _ = hub^
    sh.unsafe_deinit_pointee()
    sh.unsafe_free()
    assert_equal(failures, 0)
    assert_equal(left, 0)
    assert_equal(took, 0)


# ------------------------------------------- a reader that never has to wait


@no_inline
def turn_taken(cell: Int) -> Bool:
    """Count a turn of the other task in the Ints at `cell`; True once the
    reader has ended."""
    var c = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)
    c[unsafe_offset=0] += 1
    return c[unsafe_offset=1] != 0


@no_inline
def reader_ended(cell: Int):
    """Note how many turns the other task had by the reader's last message."""
    var c = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)
    c[unsafe_offset=2] = c[unsafe_offset=0]
    c[unsafe_offset=1] = 1


@no_inline
def not_a_message(cell: Int):
    Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)[unsafe_offset=3] += 1


__async def other_task(cell: Int) -> Int:
    """Another task on the reader's worker, ready whenever it is asked."""
    while True:
        if turn_taken(cell):
            return 0
        _ = __await yield_now()


comptime WAITING = 1000


__async def never_waits(hub_addr: Int, cell: Int) -> Int:
    """Reads WAITING messages that are all in its mailbox already."""
    var hub = hub_at(hub_addr)
    var box = hub.subscribe("w")
    var took = publish_numbers(hub_addr, "w", WAITING)
    var other = spawn(other_task(cell))
    var k = 0
    while k < took:
        if __await box.next() != Status.OK:
            not_a_message(cell)
        k += 1
    reader_ended(cell)
    _ = __await other^.join()
    return took


def test_a_reader_whose_messages_are_all_there_gives_way() raises:
    # A thousand messages wait in a mailbox, so no `next` has to wait.
    # Another task on the worker still gets its turns while they are read:
    # a message that is there counts against the task's budget of 128 a
    # turn, as a channel's does. Without that the other task first ran
    # after the last message, and a mailbox kept full from other workers
    # would have kept its reader's worker from everything else.
    var hub = Hub()
    var cell = [0, 0, 0, 0]  # the other task's turns, the reader ended, turns by then, not messages
    var rt = Runtime()
    var took = rt.block_on(never_waits(Int(Pointer(to=hub)), Int(cell.unsafe_ptr())))
    _ = rt^
    _ = hub^
    var turns = cell[2]
    assert_equal(took, WAITING)
    assert_equal(cell[3], 0, "every `next` gave a message")
    assert_true(turns >= WAITING // 128, String("the other task had ", turns, " turns while ", WAITING, " messages were read"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
