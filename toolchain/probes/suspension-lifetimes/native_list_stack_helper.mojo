"""Control for the native stack-lifetime probe: bounds checks are synchronous."""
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


@no_inline
def put_before(sh: SharedPtr):
    sh[].before[1] = 7


@no_inline
def put_after(sh: SharedPtr, ticks: Int):
    sh[].after[1] = ticks


__async def body(state: StatePtr, address: Int) -> Int:
    var sh = SharedPtr(unsafe_from_address=address)
    put_before(sh)
    var ticks = 0
    while True:
        _ = __await Checkpoint(state)
        ticks += 1
        if ticks == 3:
            put_after(sh, ticks)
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
    print("PASS native bounds checks through synchronous helpers")
