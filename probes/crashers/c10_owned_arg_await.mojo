# EXPECT: build failure "use of uninitialized value"
# FIXED: non-inlined child, owned String and List (expect 129333, 3): result 129333 resumes 3
# Awaiting a coroutine that takes an owned, memory-only argument (`var String`,
# `var List`), inlined or not, with the argument a temporary, a local moved in
# with `^`, or a default: Mojo 1.2.0 rejects it. mojo-native-http's patches
# make owned `__async` arguments build; its patch 0025 (2026-11-01,
# capture-owned-inputs-before-await-fold) then fixes a lifetime bug that
# came with that: the await fold moved the callee's start, and so its reads
# of the argument, past the end of the caller's storage. If this starts
# building, check the values (expect 129333 twice) and run it under
# `--sanitize address` before widening the envelope. The same code with
# borrowed parameters builds and is correct on 1.2.0.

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
__async def ai_take(var text: String, var xs: List[Int], s: Slot) -> Int:
    __await Park(s)  # the caller's frame moves on before the arguments are read
    var sum = 0
    for i in range(len(xs)):
        sum += xs[i]
    return text.byte_length() * 1000 + sum


@no_inline
__async def ni_take(var text: String, var xs: List[Int], s: Slot) -> Int:
    __await Park(s)
    var sum = 0
    for i in range(len(xs)):
        sum += xs[i]
    return text.byte_length() * 1000 + sum


__async def root_inline(s: Slot) -> Int:
    var acc = 0
    var i = 0
    while i < 3:
        # Temporaries made in the await expression: their storage ends there.
        acc += __await ai_take(String("a string long enough to live on the heap, ") + String(i), [i, 10, 100], s)
        var noise = String("reuse ") * 8  # a later local that may take the dead slot
        acc += noise.byte_length() - noise.byte_length()
        i += 1
    return acc


__async def root_noinline(s: Slot) -> Int:
    var acc = 0
    var i = 0
    while i < 3:
        acc += __await ni_take(String("a string long enough to live on the heap, ") + String(i), [i, 10, 100], s)
        var noise = String("reuse ") * 8
        acc += noise.byte_length() - noise.byte_length()
        i += 1
    return acc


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
    # 43 bytes each time, and 110 + i: 3 * 43000 + 330 + 3 = 129333.
    drive(root_inline(s), s, "@always_inline helper, owned String and List (expect 129333, 3):")
    drive(root_noinline(s), s, "non-inlined child, owned String and List (expect 129333, 3):")
    dealloc(cell^)
