# Probe 09: composition with `@always_inline async def` helpers.
# Helpers with destructible locals before their first suspension, conditional
# suspension, and nested awaits all inline into the root frame and work.
# (The non-inlined equivalent crashes the compiler: crashers/c04.)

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


@always_inline
__async def ai_leaf(x: Int, s: Slot) -> Int:
    var tag = String("leaf-") + String(x)  # destructible value before suspension
    __await Park(s)
    return x + tag.byte_length() - tag.byte_length() + 1


@always_inline
__async def ai_middle(x: Int, flag: Bool, s: Slot) -> Int:
    var names: List[String] = ["a", "b"]  # List before first suspension
    if flag:  # conditional suspension
        __await Park(s)
    var a = __await ai_leaf(x, s)
    var b = __await ai_leaf(a, s)
    return b + len(names) - 2


__async def root_always_inline(s: Slot) -> Int:
    var acc = 0
    var i = 0
    while i < 4:
        acc += __await ai_middle(i, i % 2 == 0, s)
        i += 1
    return acc  # sum(i+2) for i<4 = 14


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
    drive(root_always_inline(s), s, "while + @always_inline async helpers (expect 14, 10):")
    dealloc(cell^)
