"""Two first-suspension branches whose source-order site numbers have a gap."""
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
async def child(state: StatePtr, selected: Bool) -> Int:
    if selected:
        if not await Checkpoint(state):
            return -11
        if not await Checkpoint(state):
            return -12
        return 101
    else:
        if not await Checkpoint(state):
            return -21
        return 202

@no_inline
async def root(state: StatePtr, selected: Bool) -> Int:
    return await child(state, selected)

def main() raises:
    var failures = 0
    for selected in range(2):
        var state = DriverState()
        var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        var result = drive(root(sp, selected != 0), state, 16)
        print("selected", selected, "result", result, "suspensions", state.suspensions)
        if result != (101 if selected else 202) or state.suspensions != (2 if selected else 1):
            failures += 1
    assert_equal(failures, 0)
