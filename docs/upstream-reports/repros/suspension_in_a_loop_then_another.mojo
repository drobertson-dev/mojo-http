# Report 31: a child coroutine, awaited by name, that suspends in a loop and
# once more after the loop.
# Expected: result 42 after 4 resumptions.

from std.builtin._coroutine import AnyCoroutine, Coroutine, _suspend_async, _coro_resume_fn


@always_inline
def _addr(h: AnyCoroutine) -> Int:
    var cell = h
    return Pointer(to=cell).unsafe_bitcast[Int]()[]


@always_inline
def _handle(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


comptime Slot = Pointer[Int, MutUntrackedOrigin]


struct Park:
    """An awaitable that leaves the suspended coroutine's handle in a slot."""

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


def run(var coro: Coroutine[Int, ...], s: Slot, mut resumes: Int) -> Int:
    """Start `coro` and resume whatever parks in `s` until nothing does."""
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    while result == -1 and s[] != 0 and resumes < 20:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    s[] = 0
    return result


@no_inline
__async def child(s: Slot, turns: Int) -> Int:
    var i = 0
    while i < turns:
        __await Park(s)
        i += 1
    __await Park(s)
    return 42


__async def root(s: Slot, turns: Int) -> Int:
    return __await child(s, turns)


def main():
    var slot = 0
    var s = Pointer(to=slot).unsafe_origin_cast[MutUntrackedOrigin]()
    var resumes = 0
    var result = run(root(s, 3), s, resumes)
    print("result", result, "after", resumes, "resumptions")
    print("OK" if result == 42 and resumes == 4 else "BROKEN")
