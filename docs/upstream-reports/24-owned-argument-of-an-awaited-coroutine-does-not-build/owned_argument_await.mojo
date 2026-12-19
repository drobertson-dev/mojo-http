# Report 24: an owned `String` or `List` argument of an awaited coroutine.
# The coroutines are driven by hand, with nothing but the standard library's
# coroutine primitives.
# Expected: 17 133.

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
    """An awaitable that leaves the suspended coroutine's handle in a slot."""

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


def run(var coro: Coroutine[Int, ...], s: Slot) -> Int:
    """Start `coro` and resume whatever parks in `s` until nothing does."""
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while result == -1 and s[] != 0 and resumes < 1000:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    s[] = 0
    return result


@no_inline
__async def text_length(var text: String, s: Slot) -> Int:
    __await Park(s)
    return text.byte_length()


@no_inline
__async def total(var xs: List[Int], s: Slot) -> Int:
    __await Park(s)
    var sum = 0
    for x in xs:
        sum += x
    return sum


__async def with_a_string(s: Slot) -> Int:
    return __await text_length(String("an owned argument"), s)


__async def with_a_list(s: Slot) -> Int:
    return __await total([3, 30, 100], s)


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    print(run(with_a_string(s), s), run(with_a_list(s), s))
