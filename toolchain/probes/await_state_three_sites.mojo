"""Three distinct sites in a hot-only child, including each cancellation exit."""
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
async def child(state: StatePtr) -> Int:
    if not await Checkpoint(state):
        return -1
    if not await Checkpoint(state):
        return -2
    if not await Checkpoint(state):
        return -3
    return 42

@no_inline
async def root(state: StatePtr) -> Int:
    return await child(state)

def main() raises:
    var failures = 0
    for stop in range(4):
        var state = DriverState()
        var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        var result = drive(root(sp), state, 16 if stop == 0 else stop)
        print("stop", stop, "result", result, "suspensions", state.suspensions)
        if result != (42 if stop == 0 else -stop) or state.suspensions != (3 if stop == 0 else stop):
            failures += 1
    assert_equal(failures, 0)
    print("PASS three-site hot child and all cancellation exits")
