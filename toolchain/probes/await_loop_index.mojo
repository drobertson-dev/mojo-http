"""Bounded for-range induction failure; no task runtime is involved."""
from std.testing import assert_equal
from runtime.coroutine_bridge import DriverState, Checkpoint, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]
@no_inline
async def root(state: StatePtr) -> Int:
    var total = 0
    for i in range(3):
        if not await Checkpoint(state):
            return -100
        total += 10 + i
    return total

def main() raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(root(sp), state, 20)
    print("result", result, "suspensions", state.suspensions)
    assert_equal(result, 33)
    assert_equal(state.suspensions, 3)
