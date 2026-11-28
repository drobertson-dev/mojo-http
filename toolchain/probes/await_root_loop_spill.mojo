"""Root-only loop spill matrix through the immutable M0 bridge.

No child coroutine or hot ramp is involved. Select cases 1..5 in separate
processes so a failed assertion does not prevent checking the controls.
All driver storage remains alive until the scoped drive returns.
"""
from std.sys import argv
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

@no_inline
async def one_live_out(state: StatePtr) -> Int:
    var got = 0
    var reads = 0
    while reads < 5:
        if not await Checkpoint(state):
            return -10000
        got += opaque(10)
        reads += 1
    return got

@no_inline
async def return_inside(state: StatePtr) -> Int:
    var got = 0
    var reads = 0
    while True:
        if reads >= 5:
            return got * 100 + reads
        if not await Checkpoint(state):
            return -10000
        got += opaque(10)
        reads += 1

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
    var arguments = argv()
    assert_true(len(arguments) == 2)
    var selected = Int(arguments[1])
    assert_true(selected >= 1 and selected <= 5)
    var state = DriverState()
    var pointer = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = 0
    var expected = 5005
    var suspensions = 5
    if selected == 1:
        result = drive(two_live_out(pointer), state, 100)
    elif selected == 2:
        result = drive(one_live_out(pointer), state, 100)
        expected = 50
    elif selected == 3:
        result = drive(return_inside(pointer), state, 100)
    elif selected == 4:
        result = drive(extra_await(pointer), state, 100)
        suspensions = 6
    else:
        result = drive(dead_branch_reassign(pointer), state, 100)
        expected = 1007
        suspensions = 1
    print("case", selected, "result", result, "expected", expected, "suspensions", state.suspensions)
    assert_equal(result, expected)
    assert_equal(state.suspensions, suspensions)
    assert_equal(state.resumes, suspensions + 1)
    assert_true(state.done)
    assert_true(not state.next)
    print("PASS root-only spill case", selected)
