# Probe 02: loop-carried values across suspension points.
# Found while writing p01: `for i in range(n)` + `await` of a suspending child
# appears to lose the induction variable. Isolate which shapes are affected.

from std.builtin._coroutine import AnyCoroutine, _suspend_async, _coro_resume_fn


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


__async def child(x: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    __await Park(slot)
    return x * 10


@no_inline
__async def child_noinline(x: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    __await Park(slot)
    return x * 10


# A: for-range, await suspending child
__async def a_for_range(n: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    var acc = 0
    for i in range(n):
        acc += __await child(i, slot)
    return acc


# B: while loop, await suspending child
__async def b_while(n: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    var acc = 0
    var i = 0
    while i < n:
        acc += __await child(i, slot)
        i += 1
    return acc


# C: for-range, park directly (no child coroutine)
__async def c_for_direct(n: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    var acc = 0
    for i in range(n):
        __await Park(slot)
        acc += i * 10
    return acc


# D: for-range, await @no_inline child
__async def d_for_noinline(n: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    var acc = 0
    for i in range(n):
        acc += __await child_noinline(i, slot)
    return acc


# E: while loop, park directly
__async def e_while_direct(n: Int, slot: Pointer[Int, MutUntrackedOrigin]) -> Int:
    var acc = 0
    var i = 0
    while i < n:
        __await Park(slot)
        acc += i * 10
        i += 1
    return acc


def main():
    comptime N = 5
    comptime EXPECT = 10 * (N * (N - 1) // 2)
    var names: List[String] = ["A for+child", "B while+child", "C for+direct", "D for+noinline child", "E while+direct"]
    for which in range(5):
        var parked = 0
        var slot = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
        var result = -1
        var resumes = 0

        if which == 0:
            var coro = a_for_range(N, slot)
            coro._set_result_slot(Pointer(to=result))
            coro._set_noop_callback()
            _coro_resume_fn(coro._handle)
            while parked != 0 and resumes < 100:
                var h = parked
                parked = 0
                _coro_resume_fn(Handle.from_int(h).raw)
                resumes += 1
            coro^._unsafe_force_deinit()
        elif which == 1:
            var coro = b_while(N, slot)
            coro._set_result_slot(Pointer(to=result))
            coro._set_noop_callback()
            _coro_resume_fn(coro._handle)
            while parked != 0 and resumes < 100:
                var h = parked
                parked = 0
                _coro_resume_fn(Handle.from_int(h).raw)
                resumes += 1
            coro^._unsafe_force_deinit()
        elif which == 2:
            var coro = c_for_direct(N, slot)
            coro._set_result_slot(Pointer(to=result))
            coro._set_noop_callback()
            _coro_resume_fn(coro._handle)
            while parked != 0 and resumes < 100:
                var h = parked
                parked = 0
                _coro_resume_fn(Handle.from_int(h).raw)
                resumes += 1
            coro^._unsafe_force_deinit()
        elif which == 3:
            var coro = d_for_noinline(N, slot)
            coro._set_result_slot(Pointer(to=result))
            coro._set_noop_callback()
            _coro_resume_fn(coro._handle)
            while parked != 0 and resumes < 100:
                var h = parked
                parked = 0
                _coro_resume_fn(Handle.from_int(h).raw)
                resumes += 1
            coro^._unsafe_force_deinit()
        else:
            var coro = e_while_direct(N, slot)
            coro._set_result_slot(Pointer(to=result))
            coro._set_noop_callback()
            _coro_resume_fn(coro._handle)
            while parked != 0 and resumes < 100:
                var h = parked
                parked = 0
                _coro_resume_fn(Handle.from_int(h).raw)
                resumes += 1
            coro^._unsafe_force_deinit()
        var ok = result == EXPECT and resumes == N
        print(names[which], ": result =", result, "resumes =", resumes, "expect", EXPECT, "->", "OK" if ok else "BROKEN")
