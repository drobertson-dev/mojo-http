# Probe 33: a resume after an await that nothing reaches (this project's
# toolchain before its patch 0048; found 2026-11-29 with generated programs).
# STOCK: no build
# LEVELS: -O0 -O1 -O3
#
# A coroutine's frame keeps the number of the suspension point it is parked
# at, and its resume function begins with a switch on that number. The
# number stored and the switch's cases were counted separately: one count
# when the coroutine was lowered, another, several passes later, over the
# suspension points still there. A suspension point that sat in code no path
# reaches (here: the `finally` clause's copy for the path on which the `try`
# body does not raise, once `parse(1)` is inlined and known to raise) was
# erased in between, and every suspension point after it stored a number one
# higher than the case it had been given.
#
#   restart: the second await stored a number with no case, and the switch's
#            default is the coroutine's first line: it began again, for ever.
#   later:   the second await's number was the third's case: the coroutine
#            went on after the third await, past the lines that make `names`.
#
# Wrong at -O1 and above without a word, and at -O0 in other shapes (an
# await in an `else` clause). Now the number is decided once, written on the
# suspension point, and read from there.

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


@always_inline
def parse(n: Int) raises -> Int:
    """Stands for any helper that raises on what turns out to be a constant."""
    if n < 100:
        raise Error("too small")
    return n


__async def restart(s: Slot, runs: Slot) -> Int:
    runs[] += 1
    var acc = 1
    try:
        acc += parse(1)
    except e:
        acc += 77
    finally:
        __await Park(s)
        acc += 33
    __await Park(s)
    return acc


__async def later(s: Slot, runs: Slot) -> Int:
    runs[] += 1
    var acc = 1
    try:
        acc += parse(1)
    except e:
        acc += 77
    finally:
        __await Park(s)
        acc += 33
    __await Park(s)
    var names = List[String]()
    names.append(String("a-name-long-enough-to-live-on-the-heap-") + String(acc))
    names.append(String("another-name-long-enough-for-the-heap-") + String(acc))
    __await Park(s)
    return acc + len(names) + names[1].byte_length()


__async def in_else(s: Slot, runs: Slot) -> Int:
    runs[] += 1
    var acc = 1
    try:
        acc += parse(1)
    except e:
        acc += 77
    else:
        __await Park(s)
        acc += 1000
    __await Park(s)
    acc += 1
    __await Park(s)
    return acc


def run(var coro: Coroutine[Int, ...], s: Slot, runs: Slot, name: StaticString, expect: Int, parks: Int):
    var result = -1
    runs[] = 0
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while result == -1 and s[] != 0 and resumes < 8:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    s[] = 0
    print(name, "result", result, "(expect", String(expect, "),"), "resumes", resumes, "(expect", String(parks, "),"), "began", runs[], "time(s)")
    if result == expect and resumes == parks and runs[] == 1:
        print(name, "-> OK")
    else:
        print(name, "-> BROKEN")


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    var count = 0
    var runs = Pointer(to=count).unsafe_origin_cast[MutUntrackedOrigin]()
    run(restart(s, runs), s, runs, "restart:", 111, 2)
    run(later(s, runs), s, runs, "later:", 154, 3)
    run(in_else(s, runs), s, runs, "in an else clause:", 79, 2)
