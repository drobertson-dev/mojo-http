"""One repeated static site followed by a different second site."""
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
async def child(state: StatePtr) -> Int:
    var i = 0
    while i < 3:
        if not await Checkpoint(state):
            return -1
        i += 1
    if not await Checkpoint(state):
        return -2
    return 42

@no_inline
async def root(state: StatePtr) -> Int:
    return await child(state)

def main() raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(root(sp), state, 16)
    print("result", result, "suspensions", state.suspensions)
    assert_equal(result, 42)
    assert_equal(state.suspensions, 4)
