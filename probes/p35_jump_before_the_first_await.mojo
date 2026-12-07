# Probe 35: a jump before the first await that is the only way to a later
# one (this project's toolchain before its patch 0060; found 2026-11-30 in a
# review of patches 0047 to 0053).
# STOCK: no build
# LEVELS: -O0 -O1 -O3
#
# A child that is awaited by name and not inlined is resumed in a function
# made from its body with the first state taken out. Control flow of the
# first state that holds no suspension was taken out whole, and a jump
# inside it went with it: the raise that enters an `except` clause, the
# step from one case of a `match` to the next. Where that jump was the only way into code
# the child is resumed in, nothing led there any more, the code was erased
# as unreached with its suspension points, and a resume at one of them
# found no case and began the function again:
#
#   A: `try: may_raise(); await ...` with an `except` clause that awaits.
#      Right while nothing raises; a child parked in the handler never
#      finished.
#   B: the handler does not await, and the await after the `try` is
#      reached only through it.
#   C: a `match` with a case that does not await before one that does.
#
# These are everyday shapes. Until patches 0047 and 0050 such children did
# not build at all, which hid it. Now the nodes between such a jump and
# the node it goes to stay in the resume function, emptied.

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


@no_inline
def may(k: Int) raises -> Int:
    if k == 2:
        raise Error("two")
    return 1


@no_inline
__async def handler_awaits(s: Slot, k: Int) -> Int:
    var acc = 1
    try:
        acc += may(k)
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
        acc += may(k)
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


__async def a_then_b(s: Slot) -> Int:
    var a = __await handler_awaits(s, 5)  # 12
    var b = __await handler_awaits(s, 2)  # 101
    return a * 1000 + b


__async def after_the_try(s: Slot) -> Int:
    var a = __await await_after_the_try(s, 5)  # 12
    var b = __await await_after_the_try(s, 2)  # 101
    return a * 1000 + b


__async def every_case(s: Slot) -> Int:
    var total = 0
    for k in range(5):
        total += __await a_later_case_awaits(s, k)  # 11, 102, 1003, 1004, 10005
    return total


def run(var coro: Coroutine[Int, ...], s: Slot, name: StaticString, expect: Int, parks: Int):
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while result == -1 and s[] != 0 and resumes < 16:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    s[] = 0
    print(name, "result", result, "(expect", String(expect, "),"), "resumes", resumes, "(expect", String(parks, ")"))
    if result == expect and resumes == parks:
        print(name, "-> OK")
    else:
        print(name, "-> BROKEN")


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    run(a_then_b(s), s, "A, a handler that awaits:", 12101, 2)
    run(after_the_try(s), s, "B, an await after the try:", 12101, 2)
    run(every_case(s), s, "C, a match whose later case awaits:", 12125, 9)
