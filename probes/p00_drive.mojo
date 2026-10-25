# Probe 00: can we drive a compiler-generated coroutine ourselves,
# without AsyncRT, and park/resume it from a nested await?

from std.builtin._coroutine import (
    AnyCoroutine,
    Coroutine,
    _suspend_async,
    _coro_resume_fn,
)
from std.sys import size_of


struct Handle(TrivialRegisterPassable):
    var raw: AnyCoroutine

    def __init__(out self, raw: AnyCoroutine):
        self.raw = raw

    def to_int(self) -> Int:
        var cell = self
        return Pointer(to=cell).unsafe_bitcast[Int]()[]

    @staticmethod
    def from_int(addr: Int) -> Handle:
        var cell = addr
        return Pointer(to=cell).unsafe_bitcast[Handle]()[]


struct Park:
    """Awaitable that stores the suspended (innermost) handle into a slot."""

    var slot: Pointer[Int, MutUntrackedOrigin]

    def __init__(out self, slot: Pointer[Int, MutUntrackedOrigin]):
        self.slot = slot

    @always_inline
    def __await__(self):
        var slot = self.slot

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            slot[] = Handle(hdl).to_int()

        _suspend_async(body)


# Mojo 1.2.0 no longer inlines this child on its own; non-inlined, its
# destructible temporaries before the first suspension (the print) hit
# crashers/c01. Inlining keeps the probe inside the envelope.
@always_inline
__async def leaf(slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    print("  leaf: before park")
    __await Park(slot)
    print("  leaf: resumed")
    return 5


__async def outer(slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    print("  outer: start")
    var v = __await leaf(slot)
    print("  outer: leaf returned", v)
    return v * 2


def main():
    print("size_of[Handle] =", size_of[Handle]())
    var parked: Int = 0
    var slot = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    var result: Int = -1
    var coro = outer(slot)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    print("root handle =", Handle(coro._handle).to_int())
    print("resume root")
    _coro_resume_fn(coro._handle)
    print("back in main; parked handle =", parked, " result =", result)
    print("resume parked (innermost)")
    _coro_resume_fn(Handle.from_int(parked).raw)
    print("back in main; result =", result)
    coro^._unsafe_force_deinit()
    print("done")
