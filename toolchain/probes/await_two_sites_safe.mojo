"""Supported source shape: force the multi-site nested child into its parent."""
from std.testing import assert_equal
from runtime.coroutine_bridge import DriverState, Checkpoint, drive

comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@always_inline
async def child(state: StatePtr) -> Int:
    if not await Checkpoint(state):
        return -1
    if not await Checkpoint(state):
        return -2
    return 42

@no_inline
async def root(state: StatePtr) -> Int:
    return await child(state)

def main() raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    # Cancel after eight checkpoints, making a repeated-resume error bounded.
    var result = drive(root(sp), state, 8)
    print("result", result, "suspensions", state.suspensions)
    assert_equal(result, 42)
    assert_equal(state.suspensions, 2)
