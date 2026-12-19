# Probe 07: what do the coroutine primitives cost?
#   (a) baseline non-inlined call
#   (b) root coroutine lifecycle: create, resume to completion, destroy
#   (c) park/wake round trip (includes park-frame alloc + free)
#   (d) raw 64-byte alloc/free through Mojo's allocator (for scale)

from std.builtin._coroutine import AnyCoroutine, Coroutine, _suspend_async, _coro_resume_fn
from std.memory.alloc import alloc, dealloc, Layout, ThinAllocation
from std.time import perf_counter_ns


struct _ChildCtx(TrivialRegisterPassable):
    var resume_fn: def(AnyCoroutine) thin -> None
    var parent: AnyCoroutine


struct Waiter(TrivialRegisterPassable):
    var park: Int
    var parent: Int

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
            kgen_pointer=__mlir_op.`co.get_callback_ptr`[
                _type=__mlir_type[`!kgen.pointer<`, _ChildCtx, `>`]
            ](hdl)
        )
        w[].park = _addr(hdl)
        w[].parent = _addr(ctx[].parent)

    _suspend_async(body)


@always_inline
def wake(w: WaiterPtr):
    var park = w[].park
    var parent = w[].parent
    w[].park = 0
    __mlir_op.`co.destroy`(_handle(park))
    _coro_resume_fn(_handle(parent))


@no_inline
def plain(x: Int) -> Int:
    return x + 1


__async def tiny(x: Int) -> Int:
    return x + 1


struct InlinePark:
    """Suspend the *current* coroutine inline (no child frame)."""

    var w: WaiterPtr

    def __init__(out self, w: WaiterPtr):
        self.w = w

    @always_inline
    def __await__(self):
        var w = self.w

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            w[].parent = _addr(hdl)

        _suspend_async(body)


__async def inline_parker(n: Int, w: WaiterPtr) -> Int:
    var i = 0
    while i < n:
        __await InlinePark(w)
        i += 1
    return i


@no_inline
def make_tiny(x: Int) -> Coroutine[Int, origin_of()._mlir_origin]:
    return tiny(x)


@no_inline
def opaque_resume(h: AnyCoroutine):
    _coro_resume_fn(h)


@no_inline
def opaque_alloc() -> Int:
    var a = alloc(Layout[UInt8](length=64))
    return Int(a^.unsafe_leak())


@no_inline
def opaque_free(p: Int):
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
    dealloc(ThinAllocation(unsafe_owned_ptr=ptr).unsafe_with_layout(Layout[UInt8](length=64)))


__async def parker(n: Int, w: WaiterPtr) -> Int:
    var i = 0
    while i < n:
        __await _park(w)
        i += 1
    return i


def main():
    comptime N = 10_000_000

    # (a)
    var t0 = perf_counter_ns()
    var s = 0
    for i in range(N):
        s += plain(i)
    var t1 = perf_counter_ns()
    print("(a) non-inlined call         :", Float64(t1 - t0) / N, "ns   (", s, ")")

    # (b)
    t0 = perf_counter_ns()
    s = 0
    for i in range(N):
        var result = 0
        var coro = make_tiny(i)
        coro._set_result_slot(Pointer(to=result))
        coro._set_noop_callback()
        opaque_resume(coro._handle)
        coro^._unsafe_force_deinit()
        s += result
    t1 = perf_counter_ns()
    print("(b) root create/run/destroy  :", Float64(t1 - t0) / N, "ns   (", s, ")")

    # (c)
    var wa = alloc(Layout[Waiter].single())
    var w = wa.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    w.unsafe_write(Waiter())
    var result = 0
    var coro = parker(N, w)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    t0 = perf_counter_ns()
    _coro_resume_fn(coro._handle)
    while w[].park != 0:
        wake(w)
    t1 = perf_counter_ns()
    coro^._unsafe_force_deinit()
    print("(c) park + wake round trip   :", Float64(t1 - t0) / N, "ns   (", result, ")")

    # (e)
    w[].parent = 0
    coro = inline_parker(N, w)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    t0 = perf_counter_ns()
    _coro_resume_fn(coro._handle)
    while w[].parent != 0:
        var h = w[].parent
        w[].parent = 0
        _coro_resume_fn(_handle(h))
    t1 = perf_counter_ns()
    coro^._unsafe_force_deinit()
    print("(e) inline suspend + resume  :", Float64(t1 - t0) / N, "ns   (", result, ")")

    # (d)
    t0 = perf_counter_ns()
    for _ in range(N):
        opaque_free(opaque_alloc())
    t1 = perf_counter_ns()
    print("(d) 64B alloc + free         :", Float64(t1 - t0) / N, "ns")
    dealloc(wa^)
