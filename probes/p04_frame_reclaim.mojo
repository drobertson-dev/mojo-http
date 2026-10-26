# Probe 04: when are non-inlined child coroutine frames reclaimed?
# Reports approximate bytes of RSS growth per await of a suspending
# non-inlined child. Nobody frees the child frame after it completes.

from std.builtin._coroutine import AnyCoroutine, Coroutine, _suspend_async, _coro_resume_fn
from std.ffi import external_call
from std.sys.info import CompilationTarget


def max_rss() -> Int:
    """Peak RSS in bytes (ru_maxrss is bytes on macOS, kilobytes on Linux)."""
    var ru = Array[Int64, 18](fill=0)
    _ = external_call["getrusage", Int32](Int32(0), ru.unsafe_ptr())
    comptime if CompilationTarget.is_linux():
        return Int(ru[4]) * 1024
    return Int(ru[4])


struct Handle(TrivialRegisterPassable):
    var raw: AnyCoroutine

    def __init__(out self, raw: AnyCoroutine):
        self.raw = raw

    def to_int(self) -> Int:
        var cell = self
        return Pointer(to=cell).unsafe_bitcast[Int]()[]

    @staticmethod
    def from_int(addr: Int) -> Handle:
        var cell = addr
        return Pointer(to=cell).unsafe_bitcast[Handle]()[]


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
            slot[] = Handle(hdl).to_int()

        _suspend_async(body)


# A non-inlined child that completes without suspending does not build at all
# (crashers/c02), so only the suspending case is measured here.
@no_inline
__async def child_susp(x: Int, s: Slot) -> Int:
    __await Park(s)
    return x + 1


__async def parent_while(n: Int, suspend: Bool, s: Slot) -> Int:
    var acc = 0
    var i = 0
    while i < n:
        acc += __await child_susp(i, s)
        i += 1
    return acc


def run(n: Int, suspend: Bool, s: Slot) -> Int:
    var result = 0
    var coro = parent_while(n, suspend, s)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    while s[] != 0:
        var h = s[]
        s[] = 0
        _coro_resume_fn(Handle.from_int(h).raw)
    coro^._unsafe_force_deinit()
    return result


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    comptime N = 2_000_000
    _ = run(1000, True, s)

    var r0 = max_rss()
    var r = run(N, True, s)
    var r1 = max_rss()
    print("noinline child, suspends       : bytes/__await ~", (r1 - r0) // N, " r", r)
