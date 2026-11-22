"""Root-only two_live_out spill probe, immutable scoped bridge."""
from std.testing import assert_equal, assert_true
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
def opaque(value: Int) -> Int:
    return value

@no_inline
def use(first: Int, second: Int):
    if first == -12345 and second == -12345:
        print("unreachable marker")

@no_inline
async def two_live_out(state: StatePtr) -> Int:
    var got = 0
    var reads = 0
    while reads < 5:
        if not await Checkpoint(state):
            return -10000
        got += opaque(10)
        reads += 1
    return got * 100 + reads


def main() raises:
    var state = DriverState()
    var pointer = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(two_live_out(pointer), state, 100)
    print("case two", "result", result, "expected", 5005, "suspensions", state.suspensions)
    assert_equal(result, 5005)
    assert_equal(state.suspensions, 5)
    assert_equal(state.resumes, 6)
    assert_true(state.done)
    assert_true(not state.next)
    print("PASS root-only spill case two")
