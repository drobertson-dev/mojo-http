"""Root-only extra_await spill probe, immutable scoped bridge."""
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
async def extra_await(state: StatePtr) -> Int:
    var got = 0
    var reads = 0
    while reads < 5:
        if not await Checkpoint(state):
            return -10000
        got += opaque(10)
        reads += 1
    if not await Checkpoint(state):
        return -10000
    return got * 100 + reads


def main() raises:
    var state = DriverState()
    var pointer = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(extra_await(pointer), state, 100)
    print("case extra", "result", result, "expected", 5005, "suspensions", state.suspensions)
    assert_equal(result, 5005)
    assert_equal(state.suspensions, 6)
    assert_equal(state.resumes, 7)
    assert_true(state.done)
    assert_true(not state.next)
    print("PASS root-only spill case extra")
