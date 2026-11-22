"""Handoff 7's bounds-check shape on the repository's scoped native driver.

The heap owner remains live until drive completes and the observations finish.
All private coroutine machinery stays in runtime.coroutine_bridge.
"""
from std.memory.alloc import unsafe_alloc
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive


struct Shared(Movable):
    var before: List[Int]
    var after: List[Int]

    def __init__(out self):
        self.before = List[Int](length=2, fill=0)
        self.after = List[Int](length=2, fill=0)


comptime SharedPtr = Pointer[Shared, MutUntrackedOrigin]
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]


__async def body(state: StatePtr, address: Int) -> Int:
    var sh = SharedPtr(unsafe_from_address=address)
    sh[].before[1] = 7
    var ticks = 0
    while True:
        _ = __await Checkpoint(state)
        ticks += 1
        if ticks == 3:
            sh[].after[1] = ticks
            return 0


def main() raises:
    var p = unsafe_alloc[Shared](1)
    p.unsafe_write(Shared())
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(body(sp, Int(p)), state)
    assert_equal(result, 0)
    assert_equal(p[].before[1], 7)
    assert_equal(p[].after[1], 3)
    assert_equal(state.suspensions, 3)
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    print("PASS native bounds checks across three suspensions")
