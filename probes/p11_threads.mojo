# Probe 11: can native pthreads (created via FFI) run coroutines?
# Each thread runs its own tiny run-to-completion loop over root coroutines
# that suspend several times. Frames are allocated/freed on that thread
# (exercising the bundled allocator's per-thread caches), plus one
# cross-thread case: a coroutine created on the main thread, resumed on a worker.

from std.builtin._coroutine import AnyCoroutine, Coroutine, _suspend_async, _coro_resume_fn
from std.ffi import external_call, c_int
from std.memory.alloc import alloc, dealloc, Layout
from std.os import abort


@always_inline
def _addr(h: AnyCoroutine) -> Int:
    var cell = h
    return Pointer(to=cell).unsafe_bitcast[Int]()[]


@always_inline
def _handle(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


struct Slot(TrivialRegisterPassable):
    var parked: Int

    def __init__(out self):
        self.parked = 0


comptime SlotPtr = Pointer[Slot, MutUntrackedOrigin]


struct Park:
    var s: SlotPtr

    def __init__(out self, s: SlotPtr):
        self.s = s

    @always_inline
    def __await__(self):
        var s = self.s

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            s[].parked = _addr(hdl)

        _suspend_async(body)


__async def job(x: Int, s: SlotPtr) -> Int:
    var text = String("job-") + String(x)
    var i = 0
    var acc = 0
    while i < 5:
        __await Park(s)
        acc += x
        i += 1
    return acc + text.byte_length() - text.byte_length()


struct WorkerArgs(Movable):
    var id: Int
    var n_jobs: Int
    var result: Int
    var cross_frame: Int  # a coroutine created on main to resume here (0 = none)
    var cross_slot: Int

    def __init__(out self, id: Int, n_jobs: Int):
        self.id = id
        self.n_jobs = n_jobs
        self.result = 0
        self.cross_frame = 0
        self.cross_slot = 0


def run_one(x: Int, s: SlotPtr) -> Int:
    var result = 0
    var coro = job(x, s)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    while s[].parked != 0:
        var p = s[].parked
        s[].parked = 0
        _coro_resume_fn(_handle(p))
    coro^._unsafe_force_deinit()
    return result


def worker(arg: MutOpaquePointer[MutUntrackedOrigin]) abi("C") -> MutOpaquePointer[MutUntrackedOrigin]:
    var a = arg.unsafe_bitcast[WorkerArgs]()
    var sa = alloc(Layout[Slot].single())
    var s = sa.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s.unsafe_write(Slot())
    var total = 0
    var k = 0
    while k < a[].n_jobs:
        total += run_one(k, s)
        k += 1
    # Cross-thread resume: drive a coroutine created on the main thread.
    if a[].cross_frame != 0:
        var cs = SlotPtr(unsafe_from_address=a[].cross_slot)
        _coro_resume_fn(_handle(a[].cross_frame))
        while cs[].parked != 0:
            var p = cs[].parked
            cs[].parked = 0
            _coro_resume_fn(_handle(p))
    a[].result = total
    dealloc(sa^)
    return arg


comptime pthread_t = UInt64


def main():
    comptime T = 4
    comptime JOBS = 20_000
    var args = alloc(Layout[WorkerArgs](count=T))
    var ap = args.unsafe_ptr()
    var i = 0
    while i < T:
        ap.unsafe_offset(i).unsafe_write(WorkerArgs(i, JOBS))
        i += 1

    # Cross-thread case: create on main, resume on worker 0.
    var cslot = alloc(Layout[Slot].single())
    var cs = cslot.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    cs.unsafe_write(Slot())
    var cross_result = 0
    var cross = job(7, cs)
    cross._set_result_slot(Pointer(to=cross_result))
    cross._set_noop_callback()
    ap[].cross_frame = _addr(cross._handle)
    ap[].cross_slot = Int(cs)

    var tids = alloc(Layout[pthread_t](count=T))
    i = 0
    while i < T:
        var rc = external_call["pthread_create", c_int](
            tids.unsafe_ptr().unsafe_offset(i),
            Optional[MutOpaquePointer[MutUntrackedOrigin]](None),
            worker,
            ap.unsafe_offset(i).unsafe_bitcast[NoneType](),
        )
        if rc != 0:
            abort(String("pthread_create failed: ", rc))
        i += 1
    i = 0
    while i < T:
        _ = external_call["pthread_join", c_int](
            tids.unsafe_ptr()[unsafe_offset=i],
            Optional[Pointer[MutOpaquePointer[MutUntrackedOrigin], MutUntrackedOrigin]](None),
        )
        i += 1
    cross^._unsafe_force_deinit()

    var expect = 5 * (JOBS * (JOBS - 1) // 2)
    var ok = True
    i = 0
    while i < T:
        var r = ap[unsafe_offset=i].result
        if r != expect:
            ok = False
        print("thread", i, "result", r, "expect", expect)
        i += 1
    print("cross-thread coroutine result", cross_result, "(expect 35)")
    print("ALL OK" if ok and cross_result == 35 else "MISMATCH")
    i = 0
    while i < T:
        ap.unsafe_offset(i).unsafe_deinit_pointee()
        i += 1
    dealloc(args^)
    dealloc(tids^)
    dealloc(cslot^)
