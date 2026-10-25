# Probe 10: error propagation and value-returning awaitables.
#   A: root `async def ... raises` driven by us (RaisingCoroutine), no raise
#   B: same, raising after a suspension -> error delivered to our slot
#   C: @always_inline raising helper awaited from a raising root  [DOES NOT COMPILE]
#   D: inline awaitable whose __await__ returns a value read after resume
#   E: inline awaitable whose __await__ raises (post-resume), caught in coroutine
#   F: coroutine taking `mut` struct param, mutating it across suspensions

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


struct Recv:
    """D: returns the value the waker stored."""

    var c: CellPtr

    def __init__(out self, c: CellPtr):
        self.c = c

    @always_inline
    def __await__(self) -> Int:
        var c = self.c

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            c[].parked = _addr(hdl)

        _suspend_async(body)
        return c[].value


struct RecvOrRaise:
    """E: raises if the waker delivered a negative value."""

    var c: CellPtr

    def __init__(out self, c: CellPtr):
        self.c = c

    @always_inline
    def __await__(self) raises -> Int:
        var c = self.c

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            c[].parked = _addr(hdl)

        _suspend_async(body)
        var v = c[].value
        if v < 0:
            raise Error("recv failed: ", v)
        return v


__async def a_ok(c: CellPtr) raises -> Int:
    __await Park(c)
    return 42


__async def b_raises(c: CellPtr) raises -> Int:
    __await Park(c)
    raise Error("boom after suspend")


# C (removed from the build): awaiting an `async def ... raises` helper, even
# @always_inline, fails to lower in 1.1.0:
#   'pop.cast_from_builtin' op cannot convert to scalar dtype bool


__async def d_values(c: CellPtr) -> Int:
    var a = __await Recv(c)
    var b = __await Recv(c)
    return a * 10 + b


__async def e_catch(c: CellPtr) -> Int:
    var total = 0
    var i = 0
    while i < 3:
        try:
            total += __await RecvOrRaise(c)
        except e:
            total += 1000
        i += 1
    return total


@fieldwise_init
struct Conn(Movable):
    var reads: Int
    var name: String


__async def f_mut(mut conn: Conn, c: CellPtr) -> Int:
    var i = 0
    while i < 3:
        __await Park(c)
        conn.reads += 1
        conn.name += "!"
        i += 1
    return conn.reads


def run_raising[T: Movable & Deinitable](var coro: RaisingCoroutine[T, ...], c: CellPtr, name: StaticString, values: List[Int]):
    var result = alloc(Layout[T].single())
    var err = alloc(Layout[Error].single())
    coro._set_result_slot(result.unsafe_ptr(), err.unsafe_ptr())
    var ctx = coro._get_ctx[_ChildCtxShim]()
    ctx[].cb = _noop
    var h = coro^._take_handle()
    _coro_resume_fn(h)
    var k = 0
    while c[].parked != 0:
        var p = c[].parked
        c[].parked = 0
        c[].value = values[k] if k < len(values) else 0
        k += 1
        _coro_resume_fn(_handle(p))
    var failed = __mlir_op.`co.get_results`[_type=__mlir_type.i1](h)
    __mlir_op.`co.destroy`(h)
    if Bool(failed):
        var e = err.unsafe_ptr().unsafe_take_pointee()
        print(name, "-> raised:", e)
    else:
        var v = result.unsafe_ptr().unsafe_take_pointee()
        comptime if conforms_to(T, Writable):
            print(name, "-> ok:", trait_downcast_writable(v))
        _ = v^
    dealloc(result^)
    dealloc(err^)


def _noop(x: Int):
    pass


struct _ChildCtxShim(TrivialRegisterPassable):
    var cb: def(Int) thin -> None
    var payload: Int


def trait_downcast_writable[T: Movable & Deinitable](v: T) -> String:
    return "<value>"


def run_plain(var coro: Coroutine[Int, ...], c: CellPtr, name: StaticString, values: List[Int]):
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var k = 0
    while c[].parked != 0:
        var p = c[].parked
        c[].parked = 0
        c[].value = values[k] if k < len(values) else 0
        k += 1
        _coro_resume_fn(_handle(p))
    coro^._unsafe_force_deinit()
    print(name, "-> ok:", result)


def main():
    var cell = alloc(Layout[Cell].single())
    var c = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    c.unsafe_write(Cell())
    run_raising(a_ok(c), c, "A raising root, no raise (expect ok)", [])
    run_raising(b_raises(c), c, "B raising root, raise after suspend (expect raised)", [])
    run_plain(d_values(c), c, "D value awaitable (expect 34)", [3, 4])
    run_plain(e_catch(c), c, "E raising awaitable caught (expect 1000+5+7=1012)", [5, -1, 7])
    var conn = Conn(0, String("c"))
    run_plain(f_mut(conn, c), c, "F mut param across suspends (expect 3)", [])
    print("   conn after:", conn.reads, conn.name, "(expect 3 c!!!)")
    dealloc(cell^)
