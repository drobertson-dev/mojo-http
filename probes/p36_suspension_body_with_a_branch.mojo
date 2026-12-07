# Probe 36: an awaitable whose suspension branches, in a coroutine that is
# awaited and also called (this project's toolchain before its patch 0062;
# found 2026-11-30 in a review of patches 0060 and 0061).
# STOCK: no build
# LEVELS: -O0 -O1 -O3
#
# A coroutine that is awaited by name in one place and called in another
# gets the copy of its first state by slicing: the slice walks the paths up
# to each first suspension and keeps what they reach. It did not go into a
# suspension's body, and marked only the operations directly in it, so what
# an `if` there held was dropped, and each arm ended in a trap: the first
# await that took the copy stopped the program with an illegal instruction.
#
# The awaitable here parks its handle under an `if` (one that resumes at
# once when the result is ready would look the same). A coroutine that is
# only awaited, or one whose awaitable has a straight-line body, was right.
# Until patch 0050 this did not build.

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


def run(var coro: Coroutine[Int, ...], s: Slot) -> Int:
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
    return result


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    var count = 0
    var seen = Pointer(to=count).unsafe_origin_cast[MutUntrackedOrigin]()
    var called = run(leaf(s, seen, 5), s)
    print("called:", called, "(expect 16)")
    var awaited = run(root(s, seen), s)
    print("awaited twice:", awaited, "(expect 12011)")
    print("ways taken:", count, "(expect 102)")
    if called == 16 and awaited == 12011 and count == 102:
        print("a suspension that branches, awaited and called -> OK")
    else:
        print("a suspension that branches, awaited and called -> BROKEN")
