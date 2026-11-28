# Shared scaffolding for the crasher repros: a slot-based inline awaitable.
from std.builtin._coroutine import AnyCoroutine, _suspend_async, _coro_resume_fn


@always_inline
def _addr(h: AnyCoroutine) -> Int:
    var cell = h
    return Pointer(to=cell).unsafe_bitcast[Int]()[]


comptime Slot = Pointer[Int, MutUntrackedOrigin]


struct Park:
    var slot: Slot

    def __init__(out self, slot: Slot):
        self.slot = slot

    @always_inline
    def __await__(self):
        var slot = self.slot

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            slot[] = _addr(hdl)

        _suspend_async(body)
