from std.testing import assert_equal, assert_true
from runtime.coroutine_bridge import (
    Checkpoint,
    DriverState,
    drive,
    drive_raising,
)


comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]
comptime CounterPtr = Pointer[Int, MutUntrackedOrigin]


struct Tracked(Movable):
    var drops: CounterPtr
    var value: Int

    def __init__(out self, drops: CounterPtr, value: Int):
        self.drops = drops
        self.value = value

    def __deinit__(deinit self):
        self.drops[] += 1


__async def immediate(entered: CounterPtr) -> Int:
    entered[] += 1
    return 42


__async def leaf(state: StatePtr, mut borrowed: Int) -> Int:
    for _ in range(3):
        _ = __await Checkpoint(state)
        borrowed += 1
    return borrowed


__async def middle(state: StatePtr, mut borrowed: Int) -> Int:
    return 2 * __await leaf(state, borrowed)


__async def nested(state: StatePtr, mut borrowed: Int) -> Int:
    var first = __await middle(state, borrowed)
    _ = __await Checkpoint(state)
    var second = __await middle(state, borrowed)
    return first + second


__async def raising_child(state: StatePtr, drops: CounterPtr) raises -> Int:
    var tracked = Tracked(drops, 7)
    _ = __await Checkpoint(state)
    if tracked.value == 7:
        raise Error("expected probe failure")
    return tracked.value


__async def raising_success(state: StatePtr) raises -> Int:
    _ = __await Checkpoint(state)
    return 19


__async def cancellable_child(state: StatePtr, drops: CounterPtr) -> Int:
    var tracked = Tracked(drops, 11)
    var count = 0
    while __await Checkpoint(state):
        count += 1
    # Keeping the value live here makes premature frame destruction observable.
    return tracked.value + count


__async def cancellable_root(state: StatePtr, drops: CounterPtr) -> Int:
    var tracked = Tracked(drops, 100)
    return tracked.value + __await cancellable_child(state, drops)


__async def owned_result(state: StatePtr, drops: CounterPtr) -> Tracked:
    _ = __await Checkpoint(state)
    return Tracked(drops, 29)


__async def receive_owned(state: StatePtr, drops: CounterPtr) -> Int:
    var value = __await owned_result(state, drops)
    _ = __await Checkpoint(state)
    return value.value


def test_lazy_creation() raises:
    var entered = 0
    var ep = Pointer(to=entered).unsafe_origin_cast[MutUntrackedOrigin]()
    var coroutine = immediate(ep)
    var entered_before_resume = entered
    var state = DriverState()
    assert_equal(drive(coroutine^, state), 42)
    assert_equal(entered_before_resume, 0)
    assert_equal(entered, 1)
    assert_equal(state.resumes, 1)
    assert_equal(state.suspensions, 0)


def test_nested_borrow() raises:
    var state = DriverState()
    var pointer = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var borrowed = 10
    assert_equal(drive(nested(pointer, borrowed), state), 58)
    assert_equal(borrowed, 16)
    assert_equal(state.resumes, 8)
    assert_equal(state.suspensions, 7)
    assert_true(state.done)
    assert_true(not state.next)


def test_errors() raises:
    var drops = 0
    var dp = Pointer(to=drops).unsafe_origin_cast[MutUntrackedOrigin]()
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var caught = False
    try:
        _ = drive_raising(raising_child(sp, dp), state)
    except error:
        caught = True
        assert_equal(String(error), "expected probe failure")
    assert_true(caught)
    assert_equal(drops, 1)
    var successful = DriverState()
    var success_ptr = Pointer(to=successful).unsafe_origin_cast[
        MutUntrackedOrigin
    ]()
    assert_equal(drive_raising(raising_success(success_ptr), successful), 19)


def test_cancellation_and_cleanup() raises:
    for stop in range(5):
        var drops = 0
        var dp = Pointer(to=drops).unsafe_origin_cast[MutUntrackedOrigin]()
        var state = DriverState()
        var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        var expected_suspensions = max(1, stop)
        assert_equal(
            drive(cancellable_root(sp, dp), state, stop),
            110 + expected_suspensions,
        )
        assert_equal(drops, 2)
        assert_equal(state.suspensions, expected_suspensions)
        assert_true(state.done)
        assert_true(state.cancelled)


def test_repeated_lifetimes() raises:
    var drops = 0
    var dp = Pointer(to=drops).unsafe_origin_cast[MutUntrackedOrigin]()
    for _ in range(10_000):
        var state = DriverState()
        var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        assert_equal(drive(receive_owned(sp, dp), state), 29)
    assert_equal(drops, 10_000)


def main() raises:
    test_lazy_creation()
    test_nested_borrow()
    test_errors()
    test_cancellation_and_cleanup()
    test_repeated_lifetimes()
    print("PASS 5 coroutine groups; 10,000 repeated owned-result lifetimes")
