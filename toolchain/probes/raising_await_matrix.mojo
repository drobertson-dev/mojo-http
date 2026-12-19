"""Error/result ownership and nested native await regression coverage.

All untracked pointers refer to main/test stack values which stay alive until
our synchronous probe driver completes. Private machinery stays in the bridge.
"""
from std.testing import assert_equal, assert_true
from runtime.coroutine_bridge import Checkpoint, DriverState, drive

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

async def leaf(state: StatePtr, drops: CounterPtr, fail: Bool, suspend: Bool) raises -> Tracked:
    var sentry = Tracked(drops, 7)
    if suspend:
        _ = await Checkpoint(state)
    if fail:
        raise Error("expected nested error")
    return Tracked(drops, sentry.value + 35)

async def middle(state: StatePtr, drops: CounterPtr, fail: Bool, suspend: Bool) raises -> Tracked:
    var sentry = Tracked(drops, 1)
    var value = await leaf(state, drops, fail, suspend)
    if suspend:
        _ = await Checkpoint(state)
    value.value += sentry.value
    return value^

async def catch_and_continue(state: StatePtr, drops: CounterPtr, fail: Bool, suspend: Bool) -> Int:
    var total = 0
    try:
        var value = await middle(state, drops, fail, suspend)
        total = value.value
    except error:
        if String(error) != "expected nested error":
            return -1000
        total = 100
    # A second await after the catch exercises normal control-flow recovery.
    try:
        var value = await middle(state, drops, False, suspend)
        total += value.value
    except:
        return -2000
    return total

def main() raises:
    for _ in range(1_000):
        for fail in range(2):
            for suspend in range(2):
                var state = DriverState()
                var drops = 0
                var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
                var dp = Pointer(to=drops).unsafe_origin_cast[MutUntrackedOrigin]()
                var result = drive(catch_and_continue(sp, dp, fail != 0, suspend != 0), state)
                assert_equal(result, 143 if fail else 86)
                assert_equal(drops, 5 if fail else 6)
                assert_equal(state.suspensions, (3 if fail else 4) if suspend else 0)
                assert_true(state.done)
    print("PASS 4,000 raising-await lifecycles: immediate/suspended success/error, nested owned results, catch-and-continue")
