# Probe 16: field addresses (GEPs) used after a suspension inside a loop.
# STOCK: no build
#
# On Mojo 1.1.0 our HTTP test clients failed to build with "Instruction does
# not dominate all uses!" when a String local's fields (ptr/len, a
# `{ ptr, i64, i64 }` GEP) or a struct field were read after an `await` in a
# loop; the workaround is to capture addresses/lengths before the first
# await. The toolchain's patch 0006 (local rematerialization) targets this.
# Each shape is also a correctness check (a build failure means BROKEN).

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


comptime Events = Pointer[List[Int], MutUntrackedOrigin]


__async def string_fields_in_loop(s: Slot, x: Int) -> Int:
    var msg = String("hello ") + String(x)
    var total = 0
    var i = 0
    while i < 3:
        __await Park(s)
        total += msg.byte_length()  # String fields read after the suspension
        i += 1
    return total + Int(msg.unsafe_ptr()[unsafe_offset=0])  # and after the loop ('h' = 104)


struct Job:
    var events: Events

    def __init__(out self, events: Events):
        self.events = events

    @always_inline  # composition rule: awaited helpers are inlined
    __async def run(mut self, s: Slot) -> Int:
        var i = 0
        while i < 2:
            self.events[].append(i)  # struct field read in the loop...
            __await Park(s)
            i += 1
        self.events[].append(2)  # ...and after it
        return len(self.events[])


__async def job_root(s: Slot, events: Events) -> Int:
    var job = Job(events)
    var n = __await job.run(s)
    return n * 100 + events[][2]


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


def check(name: StaticString, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    check("String fields after __await in loop:", drive(string_fields_in_loop(s, 42), s), 3 * 8 + 104)
    var events = List[Int]()
    var ep = Pointer(to=events).unsafe_origin_cast[MutUntrackedOrigin]()
    check("struct field in and after loop   :", drive(job_root(s, ep), s), 302)
    _ = events^
    dealloc(cell^)
