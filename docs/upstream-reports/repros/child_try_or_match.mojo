# Report 26: a child coroutine, awaited by name and not inlined, with a `try`
# or a `match` around its awaits.
# Expected: 2, then 12101, 12101, 12125.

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


@no_inline
def may(k: Int) raises -> Int:
    if k == 2:
        raise Error("two")
    return k + 1


@no_inline
__async def await_then_raise(s: Slot, k: Int) -> Int:
    var acc = k
    try:
        __await Park(s)
        acc = may(acc)
    except e:
        acc = 77
    return acc


@no_inline
__async def handler_awaits(s: Slot, k: Int) -> Int:
    var acc = 1
    try:
        acc += may(k) - k
        __await Park(s)
        acc += 10
    except e:
        __await Park(s)
        acc += 100
    return acc


@no_inline
__async def await_after_the_try(s: Slot, k: Int) -> Int:
    var acc = 1
    try:
        acc += may(k) - k
        __await Park(s)
        return acc + 10
    except e:
        acc += 100
    __await Park(s)
    return acc


@no_inline
__async def a_later_case_awaits(s: Slot, k: Int) -> Int:
    var acc = 1
    match k:
        case 0:
            acc += 10
            __await Park(s)
        case 1:
            acc += 100
        case 2 | 3:
            __await Park(s)
            acc += 1000
        case _:
            __await Park(s)
            acc += 10000
    __await Park(s)
    return acc + k


__async def first(s: Slot) -> Int:
    return __await await_then_raise(s, 1)


__async def second(s: Slot) -> Int:
    var a = __await handler_awaits(s, 5)  # 12
    var b = __await handler_awaits(s, 2)  # 101
    return a * 1000 + b


__async def third(s: Slot) -> Int:
    var a = __await await_after_the_try(s, 5)  # 12
    var b = __await await_after_the_try(s, 2)  # 101
    return a * 1000 + b


__async def fourth(s: Slot) -> Int:
    var total = 0
    for k in range(5):
        total += __await a_later_case_awaits(s, k)  # 11, 102, 1003, 1004, 10005
    return total


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    print(run(first(s), s))
    print(run(second(s), s), run(third(s), s), run(fourth(s), s))
