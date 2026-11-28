"""Cold-only and shared cold/hot resume paths must remain correct.

The same non-inlined shared_child specialization is both directly driven (cold)
and awaited (hot). It is intentionally separate from the hot-only primary probe.
"""
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
async def cold_only(state: StatePtr) -> Int:
    if not await Checkpoint(state):
        return -1
    if not await Checkpoint(state):
        return -2
    if not await Checkpoint(state):
        return -3
    return 123

@no_inline
async def shared_child(state: StatePtr) -> Int:
    if not await Checkpoint(state):
        return -1
    if not await Checkpoint(state):
        return -2
    return 42

@no_inline
async def shared_root(state: StatePtr) -> Int:
    return await shared_child(state)

def main() raises:
    var failures = 0
    var cold = DriverState()
    var cp = Pointer(to=cold).unsafe_origin_cast[MutUntrackedOrigin]()
    var cold_result = drive(cold_only(cp), cold, 16)
    print("cold-only", cold_result, cold.suspensions)
    if cold_result != 123 or cold.suspensions != 3:
        failures += 1
    var direct = DriverState()
    var dp = Pointer(to=direct).unsafe_origin_cast[MutUntrackedOrigin]()
    var direct_result = drive(shared_child(dp), direct, 16)
    print("shared-cold", direct_result, direct.suspensions)
    if direct_result != 42 or direct.suspensions != 2:
        failures += 1
    var nested = DriverState()
    var np = Pointer(to=nested).unsafe_origin_cast[MutUntrackedOrigin]()
    var nested_result = drive(shared_root(np), nested, 16)
    print("shared-hot", nested_result, nested.suspensions)
    if nested_result != 42 or nested.suspensions != 2:
        failures += 1
    assert_equal(failures, 0)
    print("PASS cold-only and both shared invocation paths")
