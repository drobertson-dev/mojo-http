"""Pre-suspension destruction, with completion and cooperative cancellation.

The heap owner remains live through each drive and all counter observations.
Private coroutine entry points remain in the immutable bridge.
"""
from std.memory import alloc, dealloc, Layout
from std.testing import assert_equal
from std.os import abort
from runtime.coroutine_bridge import Checkpoint, DriverState, drive

comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]
comptime IntPtr = Pointer[Int, MutUntrackedOrigin]

struct Guard(Movable):
    var dropped: IntPtr
    def __init__(out self, dropped: IntPtr):
        self.dropped = dropped
    def __deinit__(deinit self):
        self.dropped[] += 1

@no_inline
def require_destroyed(dropped: IntPtr):
    if dropped[] != 1:
        abort("guard must be destroyed before the first suspension")

@no_inline
async def child(x: Int, state: StatePtr, dropped: IntPtr) -> Int:
    var sentry = Guard(dropped)
    var text = String("a") + String(x)
    var n = text.byte_length()
    _ = sentry^
    require_destroyed(dropped)
    if not await Checkpoint(state):
        return -n
    return x + n

@no_inline
async def root(x: Int, state: StatePtr, dropped: IntPtr) -> Int:
    return await child(x, state, dropped)

def main() raises:
    var failures = 0
    var owner = alloc(Layout[Int].single())
    var dropped = owner.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    dropped[] = 0
    for i in range(1000):
        dropped[] = 0
        var state = DriverState()
        var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        var stop = 1 if i % 2 else 8
        var result = drive(root(41, sp, dropped), state, stop)
        if result != (-3 if stop == 1 else 44) or state.suspensions != 1 or dropped[] != 1:
            failures += 1
    dealloc(owner^)
    assert_equal(failures, 0)
    print("PASS 1000 pre-suspension cleanup lifecycles")
