# Probe 06: the "park coroutine" pattern.
#
# Every runtime suspension goes through `_park`, a tiny @no_inline coroutine
# that always suspends and has nothing but trivial state before that point.
# That keeps us inside the envelope that 1.1.0 compiles correctly (p02-p05):
#   * callers see `co.await` of a non-inlined child, which is correct in `for`
#     loops (a raw `co.suspend` in a `for` body is miscompiled);
#   * the child never completes synchronously (that path fails to verify);
#   * no destructible values in the child's hot ramp (that crashes the compiler).
# On wake we do NOT resume the park frame. We read the parent handle out of the
# completion context the compiler installed, free the park frame ourselves
# (fixing the frame leak from p04), and resume the parent directly.

from std.builtin._coroutine import AnyCoroutine, Coroutine, _suspend_async, _coro_resume_fn
from std.ffi import external_call
from std.sys.info import CompilationTarget
from std.memory.alloc import alloc, dealloc, Layout


def max_rss() -> Int:
    """Peak RSS in bytes (ru_maxrss is bytes on macOS, kilobytes on Linux)."""
    var ru = Array[Int64, 18](fill=0)
    _ = external_call["getrusage", Int32](Int32(0), ru.unsafe_ptr())
    comptime if CompilationTarget.is_linux():
        return Int(ru[4]) * 1024
    return Int(ru[4])


struct _ChildCtx(TrivialRegisterPassable):
    """Layout of the completion context co.await installs in a child frame."""

    var resume_fn: def(AnyCoroutine) thin -> None
    var parent: AnyCoroutine


struct Waiter(TrivialRegisterPassable):
    var park: Int  # park frame (to free)
    var parent: Int  # parent frame (to resume)

    def __init__(out self):
        self.park = 0
        self.parent = 0


comptime WaiterPtr = Pointer[Waiter, MutUntrackedOrigin]


@always_inline
def _addr(h: AnyCoroutine) -> Int:
    var cell = h
    return Pointer(to=cell).unsafe_bitcast[Int]()[]


@always_inline
def _handle(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


@no_inline
__async def _park(w: WaiterPtr):
    @always_inline
    def body(hdl: AnyCoroutine) {var}:
        var ctx = Pointer[_ChildCtx, MutUntrackedOrigin](
            _mlir_value=__mlir_op.`co.get_callback_ptr`[
                _type=__mlir_type[`!kgen.pointer<`, _ChildCtx, `>`]
            ](hdl)
        )
        w[].park = _addr(hdl)
        w[].parent = _addr(ctx[].parent)

    _suspend_async(body)


def wake(w: WaiterPtr):
    var park = w[].park
    var parent = w[].parent
    w[].park = 0
    w[].parent = 0
    __mlir_op.`co.destroy`(_handle(park))
    _coro_resume_fn(_handle(parent))


# ---------------------------------------------------------------- test bodies

__async def while_range(n: Int, w: WaiterPtr) -> Int:
    var acc = 0
    var i = 0
    while i < n:
        __await _park(w)
        acc += i
        i += 1
    return acc


__async def while_list(w: WaiterPtr) -> Int:
    var xs: List[Int] = [1, 2, 3]
    var acc = 0
    var i = 0
    while i < len(xs):
        __await _park(w)
        acc += xs[i]
        i += 1
    return acc


__async def helper_inlined(x: Int, w: WaiterPtr) -> Int:
    __await _park(w)
    return x * 2


__async def while_helper(n: Int, w: WaiterPtr) -> Int:
    var acc = 0
    var i = 0
    while i < n:
        acc += __await helper_inlined(i, w)
        i += 1
    return acc


__async def for_range_KNOWN_BROKEN(n: Int, w: WaiterPtr) -> Int:
    # Mojo 1.1.0 miscompiles this: loop state is lost across the suspension.
    var acc = 0
    for i in range(n):
        __await _park(w)
        acc += i
    return acc


__async def strings_across(w: WaiterPtr) -> Int:
    var s = String("hello")
    __await _park(w)
    s += " world"
    __await _park(w)
    return s.byte_length()


def drive(var coro: Coroutine[Int, ...], w: WaiterPtr) -> Tuple[Int, Int]:
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var wakes = 0
    while w[].park != 0 and wakes < 10_000_000:
        wake(w)
        wakes += 1
    coro^._unsafe_force_deinit()
    return (result, wakes)


def main():
    # Heap-allocate: a stack local reached only through an untracked pointer is
    # considered dead by ASAP destruction, and its slot gets reused.
    var waiter = alloc(Layout[Waiter].single())
    var w = waiter.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    w.unsafe_write(Waiter())
    var r = drive(while_range(5, w), w)
    print("while range       result", r[0], "wakes", r[1], "(expect 10, 5)")
    r = drive(while_list(w), w)
    print("while list        result", r[0], "wakes", r[1], "(expect 6, 3)")
    r = drive(while_helper(5, w), w)
    print("while + helper    result", r[0], "wakes", r[1], "(expect 20, 5)")
    r = drive(strings_across(w), w)
    print("strings across    result", r[0], "wakes", r[1], "(expect 11, 2)")

    # Known-broken shape, bounded so it cannot hang: wakes hits the cap.
    var bad = drive(for_range_KNOWN_BROKEN(5, w), w)
    print(
        "for range         result", bad[0], "wakes", bad[1], "(expect 10, 5) ->",
        "OK" if bad[0] == 10 and bad[1] == 5 else "BROKEN",
    )
    if w[].park != 0:
        __mlir_op.`co.destroy`(_handle(w[].park))
        w[].park = 0

    comptime N = 2_000_000
    var m0 = max_rss()
    r = drive(while_range(N, w), w)
    var m1 = max_rss()
    print("2M parks: RSS growth bytes/park ~", (m1 - m0) // N, " wakes", r[1])
    dealloc(waiter^)
