# EXPECT: compiler crash (Mojo 1.1.0 and 1.2.0)
# FIXED: root -> @no_inline middle -> @no_inline leaf (expect 3, 3): result 3 resumes 3
# Nested non-inlined awaits: root -> middle (@no_inline) -> leaf (@no_inline),
# where middle awaits leaf after its own first suspension. A variant that does
# build (probes/p08_nested_noinline_loop.mojo) loops forever instead: middle's
# resume path never advances its state index before re-awaiting leaf.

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
__async def leaf(x: Int, s: Slot) -> Int:
    __await Park(s)
    return x + 1


@no_inline
__async def middle(x: Int, s: Slot) -> Int:
    __await Park(s)
    var a = __await leaf(x, s)
    var b = __await leaf(a, s)
    return b


__async def root_noinline(s: Slot) -> Int:
    return __await middle(1, s)  # expect 3


def drive(var coro: Coroutine[Int, ...], s: Slot, name: StaticString):
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while s[] != 0 and resumes < 1000:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    print(name, "result", result, "resumes", resumes)


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    drive(root_noinline(s), s, "root -> @no_inline middle -> @no_inline leaf (expect 3, 3):")
    dealloc(cell^)
