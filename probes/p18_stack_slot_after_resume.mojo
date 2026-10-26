# Probe 18: a coroutine keeps the address of a dead stack slot.
#
# List indexing through a struct pointer before a suspending loop and again
# inside it: the first state's code stores the address of a stack temporary
# (the bounds check's `Optional[SourceLocation]` location argument, None)
# into the coroutine frame, and a later resume's bounds check reads through
# it, i.e. into the stack of a resume call that has already returned.
# Usually the stale bytes are still intact, so the result is right and
# nothing fails; AddressSanitizer reports stack-use-after-return (checked by
# default on Linux; on macOS set ASAN_OPTIONS=detect_stack_use_after_return=1).
#
# Found 2026-10-25 by the Linux ASAN lane in tests/net/test_workers.mojo.
# Present on Mojo 1.2.0 and on all of the http-mojo lab's 1.2 builds.
# Clean with -D ASSERT=none. Workaround: do such List accesses in a
# @no_inline synchronous helper. Stdlib-only version:
# docs/upstream-reports/repros/list_index_stale_stack.mojo.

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


struct Shared(Movable):
    var before: List[Int]
    var after: List[Int]

    def __init__(out self, n: Int):
        self.before = List[Int](length=n, fill=-1)
        self.after = List[Int](length=n, fill=-1)


comptime SharedPtr = Pointer[Shared, MutUntrackedOrigin]


__async def body(s: Slot, slot_index: Int, arg: Int) -> Int:
    var sh = SharedPtr(unsafe_from_address=arg)
    sh[].before[slot_index] = 7
    var ticks = 0
    while True:
        __await Park(s)
        ticks += 1
        if ticks == 3:
            sh[].after[slot_index] = ticks
            return 0


def drive(var coro: Coroutine[Int, ...], s: Slot) -> Int:
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var guard = 0
    while s[] != 0 and guard < 100:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        guard += 1
    coro^._unsafe_force_deinit()
    return result


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    var sh = alloc(Layout[Shared].single())
    sh.unsafe_ptr().unsafe_write(Shared(4))
    var addr = Int(sh^.unsafe_leak())
    var r = drive(body(s, 1, addr), s)
    var p = SharedPtr(unsafe_from_address=addr)
    var ok = r == 0 and p[].before[1] == 7 and p[].after[1] == 3
    print("result", r, "before", p[].before[1], "after", p[].after[1], "(expect 0, 7, 3) ->",
          "OK (run under ASAN to see the stale read)" if ok else "BROKEN")
    dealloc(cell^)
