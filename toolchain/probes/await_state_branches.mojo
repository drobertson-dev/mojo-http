"""Branch numbering regression for the hot-resume state-store patch.

Both branches are exercised. Driver/selector storage remains live through drive.
A cancellation threshold bounds state-repetition failures on the old compiler.
"""
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive

comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]
comptime IntPtr = Pointer[Int, MutUntrackedOrigin]

@no_inline
def choose(pointer: IntPtr) -> Bool:
    return pointer[] != 0

@no_inline
async def early_branch(state: StatePtr, selection: IntPtr) -> Int:
    # In source order, one arm has a second site before the other arm's first.
    # A hot ramp that renumbers only its retained first sites can disagree with
    # the full resume function's numbering.
    if choose(selection):
        if not await Checkpoint(state):
            return -11
        if not await Checkpoint(state):
            return -12
    else:
        if not await Checkpoint(state):
            return -21
    if not await Checkpoint(state):
        return -30
    return 101 if choose(selection) else 202

@no_inline
async def late_branch(state: StatePtr, selection: IntPtr) -> Int:
    if not await Checkpoint(state):
        return -1
    if choose(selection):
        if not await Checkpoint(state):
            return -11
        if not await Checkpoint(state):
            return -12
    else:
        if not await Checkpoint(state):
            return -21
    if not await Checkpoint(state):
        return -30
    return 303 if choose(selection) else 404

@no_inline
async def early_root(state: StatePtr, selection: IntPtr) -> Int:
    return await early_branch(state, selection)

@no_inline
async def late_root(state: StatePtr, selection: IntPtr) -> Int:
    return await late_branch(state, selection)

def main() raises:
    var failures = 0
    for selected in range(2):
        var selection = selected
        var pointer = Pointer(to=selection).unsafe_origin_cast[MutUntrackedOrigin]()
        var early = DriverState()
        var ep = Pointer(to=early).unsafe_origin_cast[MutUntrackedOrigin]()
        var early_result = drive(early_root(ep, pointer), early, 16)
        print("early", selected, "result", early_result, "suspensions", early.suspensions)
        if early_result != (101 if selected else 202) or early.suspensions != (3 if selected else 2):
            failures += 1
        var late = DriverState()
        var lp = Pointer(to=late).unsafe_origin_cast[MutUntrackedOrigin]()
        var late_result = drive(late_root(lp, pointer), late, 16)
        print("late", selected, "result", late_result, "suspensions", late.suspensions)
        if late_result != (303 if selected else 404) or late.suspensions != (4 if selected else 3):
            failures += 1
        # The coroutines read the selector through an untracked pointer:
        # mention it here, or its lifetime ends where the pointer was made.
        _ = selection
    assert_equal(failures, 0)
    print("PASS four early/late branch paths")
