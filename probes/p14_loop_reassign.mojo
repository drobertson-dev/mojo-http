# Probe 14: values modified in a loop that suspends, used after the loop.
#
# Found via TcpStream connect (a `gen` local came back 0) and TCP tests (a
# read counter came back 0). On Mojo 1.1.0, when a `while` loop contains a
# suspension point and TWO or more variables modified in the loop are used
# after it exits, one of them is read from a frame slot that was never
# written (0 or garbage). One live-out value is fine; exiting through a
# `return` inside the loop is fine. This is likely the same bug as the
# `for`-loop miscompile (probe p02), where iterator and loop variable are
# the two loop-carried values.
#
# Rule: in a loop that awaits, leave it with `return` from inside the loop
# (or write results to memory inside the loop) whenever more than one
# loop-modified value is needed afterwards.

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


@no_inline
def opaque(x: Int) -> Int:
    return x




@no_inline
def use(a: Int, b: Int):
    if a == -12345 and b == -12345:
        print("never")


__async def two_live_out(s: Slot) -> Int:
    # 1: two values modified in the loop, both used after it.
    var got = 0
    var reads = 0
    while reads < 5:
        __await Park(s)
        got += opaque(10)
        reads += 1
    return got * 100 + reads


__async def one_live_out(s: Slot) -> Int:
    # 2: same loop, only one value used after it.
    var got = 0
    var reads = 0
    while reads < 5:
        __await Park(s)
        got += opaque(10)
        reads += 1
    return got


__async def exit_inside(s: Slot) -> Int:
    # 3: the fix: leave the loop with a `return` from inside it.
    var got = 0
    var reads = 0
    while True:
        if reads >= 5:
            return got * 100 + reads
        __await Park(s)
        got += opaque(10)
        reads += 1


__async def await_after_loop(s: Slot) -> Int:
    # 4: another suspension after the loop does not help.
    var got = 0
    var reads = 0
    while reads < 5:
        __await Park(s)
        got += opaque(10)
        reads += 1
    __await Park(s)
    return got * 100 + reads


__async def dead_branch_use_reassign(s: Slot) -> Int:
    # 5: a branch that never runs passes both values to a call and then
    # reassigns both (TcpStream connect's shape).
    var src = opaque(1000)
    var gen = opaque(7)
    var pending = True
    var rounds = 0
    while True:
        if not pending:
            return src + gen
        if rounds >= 1:
            pending = False
        else:
            __await Park(s)
            rounds += 1
            var code = opaque(0)
            if code != 0:
                use(src, gen)
                src = 0
                gen = 0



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
    check("1 two values used after the loop  :", drive(two_live_out(s), s), 5005)
    check("2 one value used after the loop   :", drive(one_live_out(s), s), 50)
    check("3 return from inside the loop     :", drive(exit_inside(s), s), 5005)
    check("4 __await after the loop            :", drive(await_after_loop(s), s), 5005)
    check("5 dead branch uses+reassigns both :", drive(dead_branch_use_reassign(s), s), 1007)
    dealloc(cell^)
