# Probe 01: are coroutine frames reclaimed?
# Uses macOS malloc_zone_statistics to count live heap blocks.

from std.builtin._coroutine import (
    AnyCoroutine,
    Coroutine,
    _suspend_async,
    _coro_resume_fn,
)
from std.ffi import external_call
from std.sys.info import CompilationTarget
from std.memory.alloc import alloc, dealloc, Layout


def max_rss_kb() -> Int:
    # struct rusage: two timevals (32 bytes), then ru_maxrss (bytes on macOS,
    # kilobytes on Linux).
    var ru = Array[Int64, 18](fill=0)
    _ = external_call["getrusage", Int32](Int32(0), ru.unsafe_ptr())
    comptime if CompilationTarget.is_linux():
        return Int(ru[4])
    return Int(ru[4]) // 1024


def live_blocks() -> Int:
    return max_rss_kb()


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


struct Park:
    var slot: Pointer[Int, MutUntrackedOrigin]

    def __init__(out self, slot: Pointer[Int, MutUntrackedOrigin]):
        self.slot = slot

    @always_inline
    def __await__(self):
        var slot = self.slot

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            slot[] = Handle(hdl).to_int()

        _suspend_async(body)


__async def leaf_sync(x: Int) -> Int:
    return x + 1


__async def leaf_park(x: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    __await Park(slot)
    return x + 1


__async def outer_many(n: Int) -> Int:
    var acc = 0
    for i in range(n):
        acc += __await leaf_sync(i)
    return acc


__async def outer_many_park(n: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    # NOTE: `while`, not `for` -- see p02/p03 (for-loop state lost across suspend).
    var acc = 0
    var i = 0
    while i < n:
        acc += __await leaf_park(i, slot)
        i += 1
    return acc


@no_inline
__async def leaf_park_noinline(x: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    __await Park(slot)
    return x + 1


__async def outer_many_park_noinline(n: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    var acc = 0
    for i in range(n):
        acc += __await leaf_park_noinline(i, slot)
    return acc


def run_root(n: Int) -> Int:
    var result = 0
    var coro = outer_many(n)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    coro^._unsafe_force_deinit()
    return result


def run_root_park(n: Int, noinline: Bool) -> Int:
    var parked = 0
    var slot = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = 0
    if noinline:
        var coro = outer_many_park_noinline(n, slot)
        coro._set_result_slot(Pointer(to=result))
        coro._set_noop_callback()
        _coro_resume_fn(coro._handle)
        while slot[] != 0:
            var h = slot[]
            slot[] = 0
            _coro_resume_fn(Handle.from_int(h).raw)
        coro^._unsafe_force_deinit()
        return result
    var coro = outer_many_park(n, slot)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while slot[] != 0:
        var h = slot[]
        slot[] = 0
        _coro_resume_fn(Handle.from_int(h).raw)
        resumes += 1
    coro^._unsafe_force_deinit()
    print("   (resumed", resumes, "times)")
    return result


def root_only(x: Int) -> Int:
    var result = 0
    var coro = leaf_sync(x)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    coro^._unsafe_force_deinit()
    return result


def main():
    # Positive control: leak 1000 allocations on purpose.
    var keep = List[Int](capacity=2_000_000)
    var b0 = live_blocks()
    for _ in range(2_000_000):
        var a = alloc(Layout[Int].single())
        keep.append(Int(a^.unsafe_leak()))
    var b1 = live_blocks()
    print("control: 2M live 8-byte allocs -> maxrss delta KB =", b1 - b0)

    _ = run_root(10)  # warm up
    b0 = live_blocks()
    var s = 0
    for i in range(2_000_000):
        s += root_only(i)
    b1 = live_blocks()
    print("root create/resume/destroy x1000: maxrss delta KB =", b1 - b0, " (sum", s, ")")

    b0 = live_blocks()
    var r = run_root(2_000_000)
    b1 = live_blocks()
    print("1 root awaiting 1000 sync children: maxrss delta KB =", b1 - b0, " (r", r, ")")

    b0 = live_blocks()
    r = run_root_park(2_000_000, False)
    b1 = live_blocks()
    print("1 root awaiting 1000 SUSPENDING inlined children (while): maxrss delta KB =", b1 - b0, " (r", r, ")")

    b0 = live_blocks()
    r = run_root_park(2_000_000, True)
    b1 = live_blocks()
    print("1 root awaiting 1000 SUSPENDING @no_inline children (for): maxrss delta KB =", b1 - b0, " (r", r, ")")
    var total = 0
    for p in keep:
        total += p & 1
    print("(keep checksum", total, ")")
