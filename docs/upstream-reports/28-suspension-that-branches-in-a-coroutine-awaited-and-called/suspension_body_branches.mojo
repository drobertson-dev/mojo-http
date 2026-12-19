# Report 28: an awaitable whose suspension holds an `if`, in a coroutine that
# is awaited in one place and called in another.
# Expected: 16 12011 102.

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


def run(var coro: Coroutine[Int, ...], s: Slot) -> Int:
    """Start `coro` and resume whatever parks in `s` until nothing does."""
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while result == -1 and s[] != 0 and resumes < 1000:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    s[] = 0
    return result


struct ParkEitherWay:
    """Parks the handle in `slot`, counting in `seen` which way it went."""

    var slot: Slot
    var seen: Slot
    var mode: Int

    def __init__(out self, slot: Slot, seen: Slot, mode: Int):
        self.slot = slot
        self.seen = seen
        self.mode = mode

    @always_inline
    def __await__(self):
        var slot = self.slot
        var seen = self.seen
        var mode = self.mode

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            if mode > 0:
                seen[] += 1
                slot[] = _addr(hdl)
            else:
                seen[] += 100
                slot[] = _addr(hdl)

        _suspend_async(body)


@no_inline
__async def leaf(s: Slot, seen: Slot, k: Int) -> Int:
    var acc = 1
    __await ParkEitherWay(s, seen, k)
    acc += 10
    __await Park(s)
    return acc + k


__async def root(s: Slot, seen: Slot) -> Int:
    var a = __await leaf(s, seen, 1)  # 12
    var b = __await leaf(s, seen, 0)  # 11
    return a * 1000 + b


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    var count = 0
    var seen = Pointer(to=count).unsafe_origin_cast[MutUntrackedOrigin]()
    var called = run(leaf(s, seen, 5), s)
    var awaited = run(root(s, seen), s)
    print(called, awaited, count)
