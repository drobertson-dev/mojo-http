from runtime.coroutine_bridge import DriverState, Checkpoint, drive


__async def borrow(
    value: String, state: Pointer[DriverState, MutUntrackedOrigin]
) -> Int:
    _ = __await Checkpoint(state)
    return value.byte_length()


def destroy(var value: String):
    print(value)


def main() raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var text = String("borrowed")
    var handler: __async def(String, Pointer[DriverState, MutUntrackedOrigin]) thin -> Int = borrow
    var coroutine = handler(text, sp)
    from std.testing import assert_equal
    assert_equal(drive(coroutine^, state), 8)
    destroy(text^)
    print("PASS indirect borrow")
