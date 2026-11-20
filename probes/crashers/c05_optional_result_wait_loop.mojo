# EXPECT: build failure "'pop.store' op failed to verify that pointer element type"
# FIXED: result 5 log 6 100 -2 (expect 5, 6, 100, -2)
# A channel-receive-shaped inline awaitable (a suspending wait loop with early
# returns, then an optional second suspension) whose result struct carries an
# Optional, awaited in a loop: Mojo 1.1.0 emits a frame store of an index
# value through a ui8 pointer. With an Int result it lowers and runs.
# (Originally reported against the runtime's first Channel.recv as a
# "does not dominate" error in List.append; this standalone reduction hits the
# frame-store failure first.) Correct on the compiler-lab M2 candidate.
from _common import Slot, _addr
from std.builtin._coroutine import AnyCoroutine, _suspend_async, _coro_resume_fn
from std.memory import alloc, dealloc, Layout


@always_inline
def _handle(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


@fieldwise_init
struct Got(Copyable, Movable):
    var code: Int
    var value: Optional[Int]

    def ok(self) -> Bool:
        return self.code == 0


struct Recv:
    var slot: Slot
    var value: Slot

    def __init__(out self, slot: Slot, value: Slot):
        self.slot = slot
        self.value = value

    @always_inline
    def __await__(self) -> Got:
        # Shaped like a channel receive: a wait loop with early returns, then
        # a conditional second suspension (a budget yield).
        var slot = self.slot
        var value = self.value

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            slot[] = _addr(hdl)

        while value[] == 0:
            if slot[] < 0:
                return Got(-3, None)
            _suspend_async(body)
        var x = value[]
        value[] = 0
        if x < 0:
            return Got(x, None)
        if x % 2 == 0:
            _suspend_async(body)
        return Got(0, Optional(x))


comptime ListPtr = Pointer[List[Int], MutUntrackedOrigin]


__async def consume_all(s: Slot, v: Slot, log: ListPtr) -> Int:
    var count = 0
    var done = False
    while not done:
        var r = __await Recv(s, v)
        if r.ok():
            log[].append(r.value.value())
            count += 1
        else:
            log[].append(r.code)
            done = True
    return count


def main():
    var cells = alloc(Layout[Int](count=2))
    var s = cells.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var v = Slot(unsafe_from_address=Int(s) + 8)
    s[] = 0
    v[] = 0
    var log = List[Int]()
    var coro = consume_all(s, v, Pointer(to=log).unsafe_origin_cast[MutUntrackedOrigin]())
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var feed = [100, 101, 102, 103, 104, -2]
    var i = 0
    var resumes = 0
    while s[] != 0 and resumes < 100:
        if v[] == 0 and i < len(feed):
            v[] = feed[i]
            i += 1
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    print("result", result, "log", len(log), log[0], log[len(log) - 1], "(expect 5, 6, 100, -2)")
    dealloc(cells^)
