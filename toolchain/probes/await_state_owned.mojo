"""Owned child results, guard cleanup and cancellation at each checkpoint.

Counter and driver pointers borrow main's live stack until drive returns.
Synchronous accessors isolate the separately known field/GEP lowering defect.
"""
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]
comptime IntPtr = Pointer[Int, MutUntrackedOrigin]

struct Tracked(Movable):
    var created: IntPtr
    var dropped: IntPtr
    var value: Int

    def __init__(out self, created: IntPtr, dropped: IntPtr, value: Int):
        self.created = created
        self.dropped = dropped
        self.value = value
        created[] += 1

    def __deinit__(deinit self):
        self.dropped[] += 1

@no_inline
def read_value(value: Tracked) -> Int:
    return value.value

@no_inline
async def child(state: StatePtr, created: IntPtr, dropped: IntPtr) -> Tracked:
    var sentry = Tracked(created, dropped, 7)
    if not await Checkpoint(state):
        return Tracked(created, dropped, -10)
    if not await Checkpoint(state):
        return Tracked(created, dropped, -20)
    return Tracked(created, dropped, read_value(sentry))

@no_inline
async def root(state: StatePtr, created: IntPtr, dropped: IntPtr) -> Int:
    var sentry = Tracked(created, dropped, 100)
    var result = await child(state, created, dropped)
    if read_value(result) < 0:
        return read_value(result)
    if not await Checkpoint(state):
        return read_value(result) + read_value(sentry) - 1000
    return read_value(result) + read_value(sentry)

def main() raises:
    var failures = 0
    for iteration in range(1000):
        for stop in range(4):
            var created = 0
            var dropped = 0
            var cp = Pointer(to=created).unsafe_origin_cast[MutUntrackedOrigin]()
            var dp = Pointer(to=dropped).unsafe_origin_cast[MutUntrackedOrigin]()
            var state = DriverState()
            var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
            var result = drive(root(sp, cp, dp), state, 16 if stop == 0 else stop)
            var expected = 107
            if stop == 1:
                expected = -10
            elif stop == 2:
                expected = -20
            elif stop == 3:
                expected = -893
            if iteration == 0:
                print("stop", stop, "result", result, "suspensions", state.suspensions, "created", created, "dropped", dropped)
            if result != expected or state.suspensions != (3 if stop == 0 else stop) or created != 3 or dropped != 3:
                failures += 1
    assert_equal(failures, 0)
    print("PASS 4000 owned-result/guard lifecycles")
