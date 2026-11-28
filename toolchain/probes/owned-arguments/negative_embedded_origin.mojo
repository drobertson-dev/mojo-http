from runtime.coroutine_bridge import DriverState, Checkpoint, drive


struct View[origin: MutOrigin](Movable):
    var ptr: Pointer[String, Self.origin]

    def __init__(out self, ptr: Pointer[String, Self.origin]):
        self.ptr = ptr


__async def consume[
    origin: MutOrigin
](
    var value: View[origin], state: Pointer[DriverState, MutUntrackedOrigin]
) -> Int:
    _ = __await Checkpoint(state)
    return value.ptr[].byte_length()


def destroy(var value: String):
    print(value)


def main() raises:
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var number = String("embedded")
    var view = View(Pointer(to=number))
    var coroutine = consume(view^, sp)
    destroy(number^)
    print(drive(coroutine^, state))
