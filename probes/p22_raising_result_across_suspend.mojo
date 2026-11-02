# Probe 22: values from raising calls kept across a suspension (Mojo 1.2.0,
# found 2026-11-01 writing the API layer's AsyncDependency tests).
#
# A raising call has two results, its error flag and its value. The
# release's async lowering spills only an operation's first result into a
# frame slot: an `Int` from a raising call, live after a later suspension,
# doesn't build (crashers/c11). The shapes here build, and each is a
# correctness check:
#   A: a struct (an Int and a Bool) bound in a `try` that re-raises, with
#      another Int live: the Bool comes back False. BROKEN, silently.
#   B: the same struct straight from the raising call: right on 1.2.0.
#   C: from a non-raising helper (the error turned into a value): right.
#   D: the raising calls after the suspension: right.
#   E: a String from a raising call: right (memory, not a register value).
# mojo-native-http's patch 0005 (store-all-spilled-results) is the fix.
# The rule: in a raising coroutine, no register value from a raising call
# stays live across a suspension (docs/ASYNC-ENVELOPE.md rule 12).

from std.builtin._coroutine import AnyCoroutine, Coroutine, RaisingCoroutine, _suspend_async, _coro_resume_fn
from std.memory.alloc import alloc, dealloc, Layout


@always_inline
def _addr(h: AnyCoroutine) -> Int:
    var cell = h
    return Pointer(to=cell).unsafe_bitcast[Int]()[]


@always_inline
def _handle(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


struct Cell(TrivialRegisterPassable):
    var parked: Int
    var value: Int  # value delivered by the "reactor" on wake

    def __init__(out self):
        self.parked = 0
        self.value = 0


comptime CellPtr = Pointer[Cell, MutUntrackedOrigin]


struct Park:
    var c: CellPtr

    def __init__(out self, c: CellPtr):
        self.c = c

    @always_inline
    def __await__(self):
        var c = self.c

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            c[].parked = _addr(hdl)

        _suspend_async(body)


@fieldwise_init
struct Pair(Copyable, Movable):
    var a: Int
    var b: Bool


@no_inline
def pair(n: Int) raises -> Pair:
    if n < 0:
        raise Error("negative")
    return Pair(n, True)


@no_inline
def pair_or_zero(n: Int) -> Pair:
    try:
        return pair(n)
    except:
        return Pair(0, False)


@no_inline
def text(n: Int) raises -> String:
    if n < 0:
        raise Error("negative")
    return String("t", n)


__async def a_try_bound(c: CellPtr, n: Int) raises -> Int:
    var at = n * 2
    var p: Pair
    try:
        p = pair(n)
    except e:
        raise e^
    __await Park(c)
    return at * 100 + p.a * 10 + Int(p.b)


__async def b_direct(c: CellPtr, n: Int) raises -> Int:
    var at = n * 2
    var p = pair(n)
    __await Park(c)
    return at * 100 + p.a * 10 + Int(p.b)


__async def c_non_raising(c: CellPtr, n: Int) raises -> Int:
    var at = n * 2
    var p = pair_or_zero(n)
    __await Park(c)
    return at * 100 + p.a * 10 + Int(p.b)


__async def d_after(c: CellPtr, n: Int) raises -> Int:
    var at = n * 2
    __await Park(c)
    var p = pair(n)
    return at * 100 + p.a * 10 + Int(p.b)


__async def e_string(c: CellPtr, n: Int) raises -> Int:
    var s = text(n)
    var p = pair_or_zero(n)
    __await Park(c)
    return s.byte_length() * 100 + p.a * 10 + Int(p.b)


def run_raising[T: Movable & Deinitable](var coro: RaisingCoroutine[T, ...], c: CellPtr, name: StaticString, expect: Int):
    var result = alloc(Layout[T].single())
    var err = alloc(Layout[Error].single())
    coro._set_result_slot(result.unsafe_ptr(), err.unsafe_ptr())
    var ctx = coro._get_ctx[_ChildCtxShim]()
    ctx[].cb = _noop
    var h = coro^._take_handle()
    _coro_resume_fn(h)
    while c[].parked != 0:
        var p = c[].parked
        c[].parked = 0
        _coro_resume_fn(_handle(p))
    var failed = __mlir_op.`co.get_results`[_type=__mlir_type.i1](h)
    __mlir_op.`co.destroy`(h)
    if Bool(failed):
        var e = err.unsafe_ptr().unsafe_take_pointee()
        print(name, "raised:", e, "-> BROKEN")
    else:
        var v = result.unsafe_ptr().unsafe_take_pointee()
        comptime if conforms_to(T, Intable):
            print(name, Int(v), "expect", expect, "->", "OK" if Int(v) == expect else "BROKEN")
        _ = v^
    dealloc(result^)
    dealloc(err^)


def _noop(x: Int):
    pass


struct _ChildCtxShim(TrivialRegisterPassable):
    var cb: def(Int) thin -> None
    var payload: Int


def main():
    var cell = alloc(Layout[Cell].single())
    var c = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    c[] = Cell()
    run_raising(a_try_bound(c, 5), c, "A try-bound struct, another live:", 1051)
    run_raising(b_direct(c, 5), c, "B struct straight from the call  :", 1051)
    run_raising(c_non_raising(c, 5), c, "C from a non-raising helper     :", 1051)
    run_raising(d_after(c, 5), c, "D raising calls after the wait  :", 1051)
    run_raising(e_string(c, 5), c, "E a String from a raising call  :", 251)
    dealloc(cell^)
