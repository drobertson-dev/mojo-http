from runtime.coroutine_bridge import DriverState, Checkpoint, drive
from std.testing import assert_equal


@no_inline
def destroy[T: Movable & Deinitable](var value: T):
    pass


def main() raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var text = String("owned closure storage")

    __async def child() {var text^, imm sp} -> Int:
        _ = __await Checkpoint(sp)
        return text.byte_length()

    var coroutine = child()

    assert_equal(drive(coroutine^, state), 21)
    destroy(child^)
