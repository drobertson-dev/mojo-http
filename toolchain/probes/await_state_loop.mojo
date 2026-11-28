"""Two static suspension sites revisited by an explicit-while back edge.

Explicit induction avoids the separately known for-range induction defect.
The driver bounds an old compiler's repeated state at sixteen checkpoints.
"""
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
async def repeated_pair(state: StatePtr) -> Int:
    var i = 0
    var total = 0
    while i < 3:
        if not await Checkpoint(state):
            return -100 - i
        total += 10
        if not await Checkpoint(state):
            return -200 - i
        total += i
        i += 1
    return total

@no_inline
async def root(state: StatePtr) -> Int:
    return await repeated_pair(state)

def main() raises:
    var failures = 0
    for stop in range(7):
        var state = DriverState()
        var pointer = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        var bound = 16 if stop == 0 else stop
        var result = drive(root(pointer), state, bound)
        var expected = 33
        if stop > 0:
            expected = -100 - (stop - 1) // 2 if stop % 2 == 1 else -200 - (stop - 1) // 2
        print("stop", stop, "result", result, "suspensions", state.suspensions)
        if result != expected or state.suspensions != (6 if stop == 0 else stop):
            failures += 1
    assert_equal(failures, 0)
    print("PASS repeated sites and cancellation at each of six checkpoints")
