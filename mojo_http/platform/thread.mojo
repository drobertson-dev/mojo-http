"""Native threads via pthreads.

A thread runs a thin Mojo function `entry(arg)` through a C-ABI trampoline.
Probe p11 verified that coroutines created and resumed on such threads work,
including frames allocated on one thread and resumed on another.
"""

from std.bit import pop_count
from std.ffi import external_call, c_int
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import abort
from std.sys import num_logical_cores
from std.sys.info import CompilationTarget

from .signal import block_stop_signals

comptime ThreadEntry = def(Int) thin -> None
"""Body of a thread: receives the `arg` given to `spawn_thread`."""


struct _ThreadStart(Movable):
    var entry: ThreadEntry
    var arg: Int

    def __init__(out self, entry: ThreadEntry, arg: Int):
        self.entry = entry
        self.arg = arg


def _trampoline(start: Int) abi("C") -> Int:
    """`void *(*)(void *)` entry point: unpack, free the start record, run.
    The thread blocks the stop signals, which the main thread handles
    (`signal.mojo`)."""
    block_stop_signals()
    var p = Pointer[_ThreadStart, MutUntrackedOrigin](unsafe_from_address=start)
    var entry = p[].entry
    var arg = p[].arg
    p.unsafe_deinit_pointee()
    dealloc(
        ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(
            Layout[_ThreadStart].single()
        )
    )
    entry(arg)
    return 0


struct Thread(TrivialRegisterPassable):
    """A joinable native thread (`pthread_t`)."""

    var handle: UInt64

    def __init__(out self, handle: UInt64):
        self.handle = handle

    def join(self):
        _ = external_call["pthread_join", c_int](self.handle, Int(0))

    def detach(self):
        """Let the thread end on its own, its resources freed then: for work
        whose result its waiter may stop waiting for (a DNS lookup past its
        deadline)."""
        _ = external_call["pthread_detach", c_int](self.handle)


def spawn_thread(entry: ThreadEntry, arg: Int) -> Thread:
    """Start a native thread running `entry(arg)`. Aborts on failure."""
    var a = alloc(Layout[_ThreadStart].single())
    a.unsafe_ptr().unsafe_write(_ThreadStart(entry, arg))
    var start = Int(a^.unsafe_leak())
    var tid: UInt64 = 0
    var rc = external_call["pthread_create", c_int](
        Pointer(to=tid), Int(0), _trampoline, start
    )
    if rc != 0:
        abort(String("mojo_http: pthread_create failed: ", rc))
    var t = Thread(tid)
    _ = tid  # keep the out-parameter's storage alive past the call
    return t


def cpu_count() -> Int:
    """Logical CPUs available to the process."""
    return num_logical_cores()


comptime _CPU_WORDS = 16
"""The affinity mask's 64-bit words: room for 1,024 CPUs."""


def allowed_cpus() -> Int:
    """How many CPUs this thread may run on; 0 where that can't be told (off Linux)."""
    comptime if CompilationTarget.is_linux():
        var mask = List[UInt64](length=_CPU_WORDS, fill=0)
        if external_call["sched_getaffinity", c_int](0, _CPU_WORDS * 8, mask.unsafe_ptr()) != 0:
            return 0
        var allowed = 0
        for w in mask:
            allowed += Int(pop_count(w))
        return allowed
    else:
        return 0


def pin_thread(index: Int):
    """Keep this thread on the `index`th of the CPUs it may run on (wrapping
    round): a worker per CPU then stays on its own, with what it had in cache.
    Linux only; elsewhere, and if the kernel refuses, it stays free to move."""
    comptime if CompilationTarget.is_linux():
        var mask = List[UInt64](length=_CPU_WORDS, fill=0)
        var bytes = _CPU_WORDS * 8
        if external_call["sched_getaffinity", c_int](0, bytes, mask.unsafe_ptr()) != 0:
            return
        var allowed = 0
        for w in mask:
            allowed += Int(pop_count(w))
        if allowed == 0:
            return
        var left = index % allowed
        for i in range(_CPU_WORDS):
            var w = mask[i]
            mask[i] = 0
            for bit in range(64):
                if (w >> UInt64(bit)) & 1 == 0:
                    continue
                if left == 0:
                    mask[i] = UInt64(1) << UInt64(bit)
                left -= 1
        _ = external_call["sched_setaffinity", c_int](0, bytes, mask.unsafe_ptr())
        _ = mask^  # alive through the calls (rule 8)
