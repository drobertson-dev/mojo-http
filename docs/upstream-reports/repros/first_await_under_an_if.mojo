# Report 27: a child coroutine, awaited by name, whose first suspension is
# under an `if`.
# Expected: 1026 971089.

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


def mix(a: Int, b: Int) -> Int:
    return (a * 31 + b) & 0xFFFFFF


__async def both_arms(s: Slot) -> Int:
    var acc = 1
    var i = 0
    while i < 2:
        i += 1
        if ((acc >> 5) & 1) == 0:
            __await Park(s)
            acc = mix(acc, 2)
        else:
            __await Park(s)
            acc = mix(acc, 3)
    __await Park(s)
    return acc & 0xFFFF


@no_inline
__async def one_arm(s: Slot, k: Int) -> Int:
    var x = k * 31 + 3
    if k == 1:
        __await Park(s)
    var y = x * 31 + 1
    __await Park(s)
    return x + y


__async def first(s: Slot) -> Int:
    return __await both_arms(s)


__async def second(s: Slot) -> Int:
    var a = __await one_arm(s, 0)  # 97
    var b = __await one_arm(s, 1)  # 1089
    return a * 10000 + b


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    print(run(first(s), s), run(second(s), s))
