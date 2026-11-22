"""Root-only dead_branch_reassign spill probe, immutable scoped bridge."""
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
async def dead_branch_reassign(state: StatePtr) -> Int:
    var src = opaque(1000)
    var generation = opaque(7)
    var pending = True
    var rounds = 0
    while True:
        if not pending:
            return src + generation
        if rounds >= 1:
            pending = False
        else:
            if not await Checkpoint(state):
                return -10000
            rounds += 1
            var code = opaque(0)
            if code != 0:
                use(src, generation)
                src = 0
                generation = 0

def main() raises:
    var state = DriverState()
    var pointer = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(dead_branch_reassign(pointer), state, 100)
    print("case reassign", "result", result, "expected", 1007, "suspensions", state.suspensions)
    assert_equal(result, 1007)
    assert_equal(state.suspensions, 1)
    assert_equal(state.resumes, 2)
    assert_true(state.done)
    assert_true(not state.next)
    print("PASS root-only spill case reassign")
