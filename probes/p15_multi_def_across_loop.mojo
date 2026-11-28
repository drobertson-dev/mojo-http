# Probe 15: a variable with more than one definition (initial value, then a
# reassignment in a `try`), used inside a loop that suspends.
#
# Found via the echo server: `var l = TcpListener(0, 0); try: l = bind(...)`
# followed by `while True: await l.accept()`. The listener's `gen` field read
# 0 on the FIRST iteration, before the coroutine had suspended at all: the
# loop reads the value from a frame slot that the reassignment never wrote.
# Assigning the variable exactly once (from a helper that handles failure)
# works.

from std.builtin._coroutine import AnyCoroutine, Coroutine, _suspend_async, _coro_resume_fn
from std.memory.alloc import alloc, dealloc, Layout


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


@fieldwise_init
struct Handle(TrivialRegisterPassable):
    var src: Int
    var gen: Int


@no_inline
def make(fail: Bool) raises -> Handle:
    if fail:
        raise Error("no")
    return Handle(1000, 7)


@no_inline
def make_or_null() -> Handle:
    try:
        return make(False)
    except:
        return Handle(0, 0)


__async def reassigned_in_try(s: Slot) -> Int:
    var h = Handle(0, 0)
    try:
        h = make(False)
    except:
        return -1
    var total = 0
    var i = 0
    while True:
        if i >= 3:
            return total
        total += h.src + h.gen
        __await Park(s)
        i += 1


__async def reassigned_plain(s: Slot) -> Int:
    var h = Handle(0, 0)
    h = make_or_null()
    var total = 0
    var i = 0
    while True:
        if i >= 3:
            return total
        total += h.src + h.gen
        __await Park(s)
        i += 1


__async def assigned_once(s: Slot) -> Int:
    var h = make_or_null()
    var total = 0
    var i = 0
    while True:
        if i >= 3:
            return total
        total += h.src + h.gen
        __await Park(s)
        i += 1


def drive(var coro: Coroutine[Int, ...], s: Slot) -> Int:
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var guard = 0
    while s[] != 0 and guard < 100:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        guard += 1
    coro^._unsafe_force_deinit()
    return result


def check(name: StaticString, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    check("reassigned in try, used in loop :", drive(reassigned_in_try(s), s), 3 * 1007)
    check("reassigned (no try), used in loop:", drive(reassigned_plain(s), s), 3 * 1007)
    check("assigned once, used in loop     :", drive(assigned_once(s), s), 3 * 1007)
    dealloc(cell^)
