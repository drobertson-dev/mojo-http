from runtime.coroutine_bridge import DriverState, Checkpoint, drive
from std.testing import assert_equal


def destroy(var text: String):
    print(text)


def main() raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var text = String("borrowed closure storage")

    __async def child() {imm text, imm sp} -> Int:
        _ = __await Checkpoint(sp)
        return text.byte_length()

    var coroutine = child()

    assert_equal(drive(coroutine^, state), 24)
    destroy(text^)
