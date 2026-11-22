"""Bounded reduction of a caller loop around a polling-loop awaitable."""
from std.memory import OwnedPointer
from std.testing import assert_equal
from runtime.coroutine_bridge import DriverState, Checkpoint, drive

comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]
comptime CountPtr = Pointer[Int, MutUntrackedOrigin]

@no_inline
def poll(count: CountPtr) -> Bool:
    count[] += 1
    return count[] <= 2

struct AwaitTwice(Movable):
    var state: StatePtr
    var count: OwnedPointer[Int]
    var pointer: CountPtr

    def __init__(out self, state: StatePtr):
        self.state = state
        self.count = OwnedPointer(0)
        self.pointer = self.count.ptr().unsafe_origin_cast[MutUntrackedOrigin]()

    @no_inline
    def ptr(self) -> CountPtr:
        return self.pointer

    @always_inline
    def __await__(self) -> Int:
        var p = self.ptr()
        while poll(p):
            if not Checkpoint(self.state).__await__():
                return -1
        return 10

@no_inline
def operation(state: StatePtr) -> AwaitTwice:
    return AwaitTwice(state)

@no_inline
async def root(state: StatePtr) -> Int:
    var total = 0
    var i = 0
    while i < 3:
        var value = await operation(state)
        if value < 0:
            return -100
        total += value + i
        i += 1
    return total

def main() raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(root(sp), state, 20)
    print("result", result, "suspensions", state.suspensions)
    assert_equal(result, 33)
    assert_equal(state.suspensions, 6)
