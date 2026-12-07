# Probe 39: an awaitable whose suspension ends in a branch, or is empty,
# awaited where two paths meet that have suspended a different number of
# times (this project's toolchain before its patch 0066: the compiler
# crashes; found 2026-11-30 in a review of patches 0060 and 0061).
# STOCK: no build
# LEVELS: -O0 -O1 -O3
#
# The pass that numbers a coroutine's states drops a path that reaches a
# block in no later a state than one already walked from there. The state
# kept for a block is that of its first operation, and the operation that
# ends a suspension is in the state AFTER it. Where that operation begins a
# block (the closure given to `_suspend_async` ends in an `if`, a loop or a
# `match`, or is empty) a path that had passed one suspension more was
# dropped as nothing new: the code after the await kept the earlier state,
# and used what was computed before the await without reading it back.
#
# `f` awaits under an `if` first, so its second await is reached after one
# suspension or after none. A statement after the branch in the closure
# (`ParkPlain`) always built: its answers are the control.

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


@no_inline
def mix(a: Int, b: Int) -> Int:
    return (a * 31 + b) & 0xFFFFFF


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


struct ParkEndingInIf:
    """Parks the handle; the closure's last statement is an `if`/`else`."""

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
            slot[] = _addr(hdl)
            if mode > 0:
                seen[] += 1
            else:
                seen[] += 100

        _suspend_async(body)


struct ParkEndingInLoop:
    """Parks the handle; the closure's last statement is a loop."""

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
            slot[] = _addr(hdl)
            var i = 0
            while i <= mode:
                seen[] += 10
                i += 1

        _suspend_async(body)


struct ParkPlain:
    """The control: the same as ParkEndingInIf with a statement after it."""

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
            else:
                seen[] += 100
            slot[] = _addr(hdl)

        _suspend_async(body)


struct Stay:
    """Suspends and keeps no handle: the closure is empty."""

    def __init__(out self):
        pass

    @always_inline
    def __await__(self):
        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            pass

        _suspend_async(body)


@no_inline
__async def ends_in_if(s: Slot, seen: Slot, k: Int) -> Int:
    var x = mix(k, 3)
    if k == 1:
        __await Park(s)
    var y = mix(x, 1)
    __await ParkEndingInIf(s, seen, k)
    return mix(x, y)


@no_inline
__async def ends_in_loop(s: Slot, seen: Slot, k: Int) -> Int:
    var x = mix(k, 3)
    if k == 1:
        __await Park(s)
    var y = mix(x, 1)
    __await ParkEndingInLoop(s, seen, k)
    return mix(x, y)


@no_inline
__async def plain(s: Slot, seen: Slot, k: Int) -> Int:
    var x = mix(k, 3)
    if k == 1:
        __await Park(s)
    var y = mix(x, 1)
    __await ParkPlain(s, seen, k)
    return mix(x, y)


@no_inline
__async def stays(s: Slot, mark: Slot, k: Int) -> Int:
    var x = mix(k, 3)
    if k == 1:
        __await Park(s)
    var y = mix(x, 1)
    mark[] = mix(x, y)
    __await Stay()
    return mix(x, y)


__async def both_if(s: Slot, seen: Slot) -> Int:
    var a = __await ends_in_if(s, seen, 0)
    var b = __await ends_in_if(s, seen, 1)
    return mix(a, b)


__async def both_loop(s: Slot, seen: Slot) -> Int:
    var a = __await ends_in_loop(s, seen, 0)
    var b = __await ends_in_loop(s, seen, 1)
    return mix(a, b)


__async def both_plain(s: Slot, seen: Slot) -> Int:
    var a = __await plain(s, seen, 0)
    var b = __await plain(s, seen, 1)
    return mix(a, b)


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

    var control = run(both_plain(s, seen), s)
    var control_seen = count
    count = 0
    var with_if = run(both_if(s, seen), s)
    var if_seen = count
    count = 0
    var with_loop = run(both_loop(s, seen), s)
    var loop_seen = count

    # What `f(k)` returns, worked out here: mix(x, mix(x, 1)), x = mix(k, 3).
    var x0 = mix(0, 3)
    var x1 = mix(1, 3)
    var want = mix(mix(x0, mix(x0, 1)), mix(x1, mix(x1, 1)))
    print("a statement after the branch:", control, "seen", control_seen, "(expect", want, "101)")
    print("the closure ends in an if:   ", with_if, "seen", if_seen, "(expect", want, "101)")
    print("the closure ends in a loop:  ", with_loop, "seen", loop_seen, "(expect", want, "30)")

    # The empty closure keeps no handle, so the coroutine stays where it is:
    # what it worked out before that await shows it came the long way.
    var marked = 0
    var mark = Pointer(to=marked).unsafe_origin_cast[MutUntrackedOrigin]()
    var stayed = run(stays(s, mark, 1), s)
    print("an empty closure: result", stayed, "mark", marked, "(expect -1", mix(x1, mix(x1, 1)), ")")

    if (
        control == want
        and with_if == want
        and with_loop == want
        and control_seen == 101
        and if_seen == 101
        and loop_seen == 30
        and stayed == -1
        and marked == mix(x1, mix(x1, 1))
    ):
        print("a suspension that ends in a branch, on two paths -> OK")
    else:
        print("a suspension that ends in a branch, on two paths -> BROKEN")
