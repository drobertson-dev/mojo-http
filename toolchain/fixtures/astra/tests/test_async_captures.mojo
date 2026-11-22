"""Capture values, writeback and ownership through completed coroutine roots.

Each DriverState and captured owner stays in scope until drive returns. Untracked
driver pointers are used only inside that scope. The heap-owned drop counter
outlives every captured payload and closure.
"""

from std.memory import OwnedPointer
from std.testing import assert_equal
from runtime.coroutine_bridge import DriverState, Checkpoint, drive
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome

comptime DropsPtr = Pointer[Int, MutUntrackedOrigin]


struct Payload(Movable):
    var drops: DropsPtr
    var text: String
    var words: Array[Int, 256]

    def __init__(out self, drops: DropsPtr, seed: Int):
        self.drops = drops
        self.text = String(
            "heap-backed captured payload beyond short string storage"
        )
        self.words = Array[Int, 256](fill=seed)

    def __deinit__(deinit self):
        self.drops[] += 1


def test_immediate() raises:
    for i in range(1_000):
        var a = i
        var b = Int32(2)
        var fixed = 42

        __async def update() {mut a, mut b, imm fixed} -> Int:
            a += fixed
            b += 7
            return a + Int(b)

        var state = DriverState()
        assert_equal(drive(update(), state), i + 51)
        assert_equal(a, i + 42)
        assert_equal(b, Int32(9))


def test_mixed_suspension() raises:
    for i in range(1_000):
        var state = DriverState()
        var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        var count = i
        var text = String("heap-backed text used through two suspension points")
        var original_size = text.byte_length()
        var words = Array[Int, 256](fill=3)

        @no_inline
        __async def update(
            add: Int,
        ) {mut count, mut text, imm words, imm sp} -> Int:
            count += words[17]
            text += ".first"
            _ = __await Checkpoint(sp)
            count += add
            text += ".second"
            _ = __await Checkpoint(sp)
            return count + text.byte_length() + words[255]

        assert_equal(drive(update(7), state), i + 10 + original_size + 13 + 3)
        assert_equal(count, i + 10)
        assert_equal(text.byte_length(), original_size + 13)
        assert_equal(state.suspensions, 2)
        _ = update^
        _ = words^
        _ = text^
        _ = state^


@no_inline
def owned_capture(drops: DropsPtr, seed: Int, cancel: Bool) raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var payload = Payload(drops, seed)

    @no_inline
    __async def consume(add: Int) {var payload^, imm sp} -> Int:
        var before = payload.words[0] + payload.text.byte_length()
        if not __await Checkpoint(sp):
            return -1
        return before + payload.words[255] + payload.text.byte_length() + add

    var before_drops = drops[]
    var result = drive(consume(3), state, 1 if cancel else -1)
    assert_equal(result, -1 if cancel else 2 * (seed + 56) + 3)
    assert_equal(drops[], before_drops)
    _ = consume^
    _ = state^


def test_owned_captures() raises:
    var owner = OwnedPointer(Int(0))
    var drops = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    for i in range(1_000):
        owned_capture(drops, i, i % 2 == 1)
        assert_equal(drops[], i + 1)
    _ = owner^


@no_inline
def copied_capture(seed: Int) raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var text = String(
        "heap-backed copied closure text that survives suspension"
    )
    var original_size = text.byte_length()

    __async def copy() {var text, var seed, imm sp} -> Int:
        text += ".copy"
        _ = __await Checkpoint(sp)
        return text.byte_length() + seed

    text += ".caller"
    assert_equal(drive(copy(), state), original_size + 5 + seed)
    assert_equal(text.byte_length(), original_size + 7)
    _ = copy^
    _ = text^
    _ = state^


def test_nested_raising() raises:
    for i in range(1_000):
        var state = DriverState()
        var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        var count = i
        var text = String(
            "heap-backed nested captured value that raises after suspension"
        )

        @no_inline
        __async def child(
            fail: Bool,
        ) raises {mut count, imm text, imm sp} -> Int:
            count += 1
            _ = __await Checkpoint(sp)
            if fail:
                raise Error(text)
            count += 10
            return count

        @no_inline
        __async def parent() {imm child} -> Int:
            try:
                _ = __await child(True)
            except:
                pass
            try:
                return __await child(False)
            except:
                return -1

        assert_equal(drive(parent(), state), i + 12)
        assert_equal(count, i + 12)
        assert_equal(state.suspensions, 2)
        _ = parent^
        _ = child^
        _ = text^
        _ = state^


struct CaptureJob(TaskJob):
    comptime Result = Int
    var drops: DropsPtr
    var seed: Int

    def __init__(out self, drops: DropsPtr, seed: Int):
        self.drops = drops
        self.seed = seed

    def __deinit__(deinit self):
        self.drops[] += 1

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var text = String("captured text owned by the job's running coroutine")

        @no_inline
        __async def child(delta: Int) {mut self, mut text, imm context} -> Int:
            self.seed += delta
            text += ".first"
            if not __await context.yield_now():
                return -1
            self.seed += delta
            text += ".second"
            if not __await context.yield_now():
                return -1
            return self.seed + text.byte_length()

        var result = __await child(3)
        if context.is_cancelled():
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(result)


def test_executor_captures() raises:
    var owner = OwnedPointer(Int(0))
    var drops = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var executor = Executor[Int]()
    for i in range(1_000):
        var task = executor.spawn(CaptureJob(drops, i))
        assert_equal(executor.turn(0, 1), 1)
        if i % 2 == 1:
            assert_equal(executor.cancel(task), True)
        assert_equal(executor.run(1), True)
        var result = executor.take_result(task)
        if i % 2 == 1:
            assert_equal(result.kind, TaskOutcome[Int].CANCELLED)
        else:
            assert_equal(result.kind, TaskOutcome[Int].SUCCESS)
            assert_equal(result.take_value(), i + 6 + 63)
        assert_equal(drops[], i + 1)
    assert_equal(executor.worker[].roots_reclaimed, 1_000)
    executor.close()
    _ = executor^
    _ = owner^


def main() raises:
    test_immediate()
    test_mixed_suspension()
    test_owned_captures()
    for i in range(1_000):
        copied_capture(i)
    test_nested_raising()
    test_executor_captures()
    print("PASS 6 async capture groups; 6,000 lifecycles and exact owned drops")
