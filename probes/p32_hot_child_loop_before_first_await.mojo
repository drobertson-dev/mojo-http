# Probe 32: an awaited child's loop before its first await (this project's
# toolchain before its patch 0047; found 2026-11-29 with generated programs).
# STOCK: no build
# LEVELS: -O0 -O1 -O3
#
# A child that is awaited by name, is not inlined and always suspends before
# it returns starts in a "hot ramp": a copy of what it does before its first
# suspension. The copy took the frame slot of each loop variable from the
# original's table with a lookup that makes an entry where there is none, so
# every variable of a loop before the first await was given the frame's
# first slot, and the ramp stored each of them there on every pass, over
# whatever the frame keeps in that slot.
#
# Here the first slot is `x`, a local whose address is taken, so it lives
# in the frame from before the loop: after the await `x` was the loop's
# last sum. Built without a word at -O0, -O1 and -O3. Where the slot's type
# differs from the loop variables' the build is refused instead
# (crashers/c23). A second pinned local, `y`, in the next slot, was never
# touched.
#
# Modular's 1.2.0 does not build an awaited child of this kind at all
# (docs/ASYNC-ENVELOPE.md, rule 3).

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


def mix(a: Int, b: Int) -> Int:
    return (a * 31 + b) & 0xFFFFFF


@no_inline
def opq(x: Int) -> Int:
    return x + 1


@no_inline
def touch(p: Slot):
    p[] += 0


__async def child(s: Slot, out_x: Slot, out_y: Slot, n: Int) -> Int:
    var x = opq(n) + 1000
    var px = Pointer(to=x).unsafe_origin_cast[MutUntrackedOrigin]()
    touch(px)
    var y = opq(n) + 2000
    var py = Pointer(to=y).unsafe_origin_cast[MutUntrackedOrigin]()
    touch(py)
    var i = 0
    var t = 0
    while i < n:
        t = mix(t, opq(i))
        i += 1
    __await Park(s)
    touch(px)
    touch(py)
    out_x[] = x
    out_y[] = y
    return t


__async def root(s: Slot, out_x: Slot, out_y: Slot) -> Int:
    return __await child(s, out_x, out_y, 3)


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    var x = 0
    var y = 0
    var result = -1
    var coro = root(
        s,
        Pointer(to=x).unsafe_origin_cast[MutUntrackedOrigin](),
        Pointer(to=y).unsafe_origin_cast[MutUntrackedOrigin](),
    )
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while parked != 0 and resumes < 10:
        var h = parked
        parked = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    print("the loop's sum:", result, "(expect 1026)")
    print("x after the await:", x, "(expect 1004)")
    print("y after the await:", y, "(expect 2004)")
    if result == 1026 and x == 1004 and y == 2004 and resumes == 1:
        print("a local kept across the await, with a loop before it -> OK")
    else:
        print("a local kept across the await, with a loop before it -> BROKEN")
