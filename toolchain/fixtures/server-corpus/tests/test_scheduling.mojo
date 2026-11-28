from std.collections import List
from std.testing import assert_equal, assert_true
from runtime.scheduling import ReadyQueue, TaskId, TimerHeap, TimerId, WaitToken


def test_identities() raises:
    assert_true(TaskId() == TaskId(-1, 0))
    assert_true(TaskId(1, 2) != TaskId(1, 3))
    assert_true(TaskId(1, 2) != TaskId(2, 2))
    assert_true(WaitToken() == WaitToken(TaskId(), 0))
    assert_true(WaitToken(TaskId(1, 2), 3) != WaitToken(TaskId(1, 2), 4))
    assert_true(WaitToken(TaskId(1, 2), 3) != WaitToken(TaskId(1, 3), 3))
    assert_true(TimerId() == TimerId(-1, 0))
    assert_true(TimerId(1, 2) != TimerId(1, 3))


def test_fifo() raises:
    var queue = ReadyQueue()
    assert_true(not queue.dequeue())
    # Repeated partial drains force wrapping, then growth from a wrapped state.
    var next = 0
    var expected = 0
    for round in range(20):
        for _ in range(round * 9 + 1):
            queue.enqueue(TaskId(next, 1))
            next += 1
        for _ in range(round * 3):
            assert_true(queue.dequeue().value() == TaskId(expected, 1))
            expected += 1
        assert_equal(len(queue), next - expected)
    while expected < next:
        assert_true(queue.dequeue().value() == TaskId(expected, 1))
        expected += 1
    assert_true(not queue.dequeue())
    var capacity = len(queue._storage)
    for round in range(100):
        for i in range(capacity):
            queue.enqueue(TaskId(i, UInt64(round)))
        for i in range(capacity):
            assert_true(queue.dequeue().value() == TaskId(i, UInt64(round)))
    assert_equal(len(queue._storage), capacity)


def token(i: Int) -> WaitToken:
    return WaitToken(TaskId(i, 1), UInt64(i + 1))


def test_timer_removals() raises:
    var timers = TimerHeap()
    assert_true(not timers.next_deadline())
    assert_true(not timers.pop_due(999))
    assert_true(not timers.cancel(TimerId()))
    var ids = List[TimerId]()
    for i in range(31):
        ids.append(timers.schedule((i * 13) % 31, token(i)))
    # Root, interior, leaf, repeated cancellation, and unknown slot.
    assert_true(timers.cancel(ids[0]))
    assert_true(timers.cancel(ids[2]))
    assert_true(timers.cancel(ids[30]))
    assert_true(not timers.cancel(ids[2]))
    assert_true(not timers.cancel(TimerId(1000, 1)))
    var count = 0
    for deadline in range(31):
        # Multiplication by 12 is the inverse of 13 modulo 31.
        var i = (deadline * 12) % 31
        if i == 0 or i == 2 or i == 30:
            assert_true(not timers.pop_due(deadline))
        else:
            assert_equal(timers.next_deadline().value(), deadline)
            assert_true(timers.pop_due(deadline).value() == token(i))
            count += 1
    assert_equal(count, 28)
    assert_equal(len(timers), 0)
    assert_true(not timers.next_deadline())
    for i in range(31):
        assert_true(not timers.cancel(ids[i]))


def test_timer_ties_and_reuse() raises:
    var timers = TimerHeap()
    var ids = List[TimerId]()
    for i in range(100):
        ids.append(timers.schedule(10, token(i)))
    assert_true(timers.cancel(ids[20]))
    var replacement = timers.schedule(10, token(100))
    assert_equal(replacement.slot, ids[20].slot)
    assert_true(replacement.generation != ids[20].generation)
    assert_true(not timers.cancel(ids[20]))
    assert_true(not timers.pop_due(9))
    for i in range(101):
        if i != 20:
            assert_true(timers.pop_due(10).value() == token(i))
    assert_equal(len(timers), 0)
    var capacity = len(timers._slots)
    for _ in range(1000):
        var id = timers.schedule(1_000_000, token(1))
        assert_equal(len(timers), 1)
        assert_true(timers.cancel(id))
        assert_equal(len(timers), 0)
    assert_equal(len(timers._slots), capacity)


struct ReferenceTimer(ImplicitlyCopyable):
    var id: TimerId
    var deadline: Int
    var token: WaitToken
    var live: Bool

    def __init__(out self, id: TimerId, deadline: Int, token: WaitToken):
        self.id = id
        self.deadline = deadline
        self.token = token
        self.live = True


def next_reference(reference: List[ReferenceTimer]) -> Int:
    var earliest = -1
    for i in range(len(reference)):
        if reference[i].live:
            if (
                earliest < 0
                or reference[i].deadline < reference[earliest].deadline
            ):
                earliest = i
    return earliest


def random(mut state: UInt64) -> Int:
    state = state * 6364136223846793005 + 1442695040888963407
    return Int((state >> 33) & 0x7FFFFFFF)


def test_timer_reference() raises:
    var timers = TimerHeap()
    var reference = List[ReferenceTimer]()
    var seed = UInt64(20260926)
    var count = 0
    for operation in range(6000):
        var action = random(seed) % 5
        if action < 2 or len(reference) == 0:
            var deadline = random(seed) % 50 - 10
            var wait = token(operation)
            var id = timers.schedule(deadline, wait)
            reference.append(ReferenceTimer(id, deadline, wait))
            count += 1
        elif action < 4:
            var i = random(seed) % len(reference)
            var was_live = reference[i].live
            assert_equal(timers.cancel(reference[i].id), was_live)
            if was_live:
                reference[i].live = False
                count -= 1
        else:
            var now = random(seed) % 50 - 10
            var earliest = next_reference(reference)
            var actual = timers.pop_due(now)
            if earliest >= 0 and reference[earliest].deadline <= now:
                assert_true(actual.value() == reference[earliest].token)
                reference[earliest].live = False
                count -= 1
            else:
                assert_true(not actual)
        assert_equal(len(timers), count)
        var earliest = next_reference(reference)
        var deadline = timers.next_deadline()
        if earliest >= 0:
            assert_equal(deadline.value(), reference[earliest].deadline)
        else:
            assert_true(not deadline)
    while count > 0:
        var earliest = next_reference(reference)
        assert_true(timers.pop_due(100).value() == reference[earliest].token)
        reference[earliest].live = False
        count -= 1
    assert_equal(len(timers), 0)


def test_generation_retirement() raises:
    var timers = TimerHeap()
    var id = timers.schedule(0, token(0))
    # Reach the otherwise impractical wrap boundary without billions of runs.
    timers._slots[id.slot].generation = ~UInt64(0)
    var final_id = TimerId(id.slot, ~UInt64(0))
    assert_true(timers.cancel(final_id))
    var replacement = timers.schedule(0, token(1))
    assert_true(replacement.slot != id.slot)
    assert_true(not timers.cancel(final_id))
    assert_true(not timers.cancel(id))
    assert_true(timers.pop_due(0).value() == token(1))


def main() raises:
    test_identities()
    test_fifo()
    test_timer_removals()
    test_timer_ties_and_reuse()
    test_timer_reference()
    test_generation_retirement()
    print("PASS 6 scheduling groups; 6,000 deterministic timer operations")
