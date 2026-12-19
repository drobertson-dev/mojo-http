"""Scoped macOS/Linux pthreads and address-stable native mutexes.

Thread arguments are borrowed raw pointers. Their owners must remain alive until
join succeeds, including on startup/shutdown failures. No thread is detached.
Mutex handles are scoped pointers, not independently owning references: join all
users before destroying their owner. Pthread calls return their error directly;
errno is not consulted.
"""

from std.ffi import c_int, external_call
from std.memory import OwnedPointer
from std.os import abort
from std.sys import CompilationTarget
from platform.socket import EBUSY, EINVAL
from platform.events import TimeSpec

comptime VoidPtr = Optional[Pointer[NoneType, MutUntrackedOrigin]]
comptime ThreadEntry = def(VoidPtr) thin abi("C") -> VoidPtr


def current_thread() -> UInt:
    comptime assert (
        CompilationTarget.is_macos() or CompilationTarget.is_linux()
    ), "macOS/Linux pthread ABI only"
    return external_call["pthread_self", UInt]()


def thread_cpu_time_ns() -> Int:
    """CPU nanoseconds for the calling thread, excluding time spent asleep."""
    comptime if CompilationTarget.is_linux():
        var time = TimeSpec(0, 0)
        var error = external_call["clock_gettime", Int32](
            Int32(3), Pointer(to=time)
        )
        if error != 0:
            abort("clock_gettime for thread CPU time failed")
        return Int(time.sec) * 1_000_000_000 + Int(time.nsec)
    else:
        # SDK CLOCK_THREAD_CPUTIME_ID = 16. Match std.time's C declaration.
        return Int(external_call["clock_gettime_nsec_np", Int64](Int32(16)))


def process_cpu_time_ns() -> Int:
    """CPU nanoseconds summed across this process's native threads."""
    comptime if CompilationTarget.is_linux():
        var time = TimeSpec(0, 0)
        var error = external_call["clock_gettime", Int32](
            Int32(2), Pointer(to=time)
        )
        if error != 0:
            abort("clock_gettime for process CPU time failed")
        return Int(time.sec) * 1_000_000_000 + Int(time.nsec)
    else:
        return Int(external_call["clock_gettime_nsec_np", Int64](Int32(12)))


struct NativeThread(Movable):
    """One joinable thread, controlled only by its owning thread.

    Explicit join must precede release of borrowed captures. The destructor is
    a fallback join, not a mechanism for stopping an uncooperative thread.
    """

    var handle: UInt
    var _joinable: Bool

    def __init__(out self):
        self.handle = 0
        self._joinable = False

    def __deinit__(deinit self):
        if self._joinable:
            var error = external_call["pthread_join", c_int](
                self.handle, VoidPtr()
            )
            if error != 0:
                abort(String("pthread_join during destruction: ", error))

    def is_joinable(self) -> Bool:
        return self._joinable

    def start(mut self, entry: ThreadEntry, argument: VoidPtr) -> Int:
        comptime assert (
            CompilationTarget.is_macos() or CompilationTarget.is_linux()
        ), "macOS/Linux pthread ABI only"
        if self._joinable:
            return EBUSY
        var native = UInt(0)
        var error = external_call["pthread_create", c_int](
            Pointer(to=native), VoidPtr(), entry, argument
        )
        if error == 0:
            self.handle = native
            self._joinable = True
        _ = native
        return Int(error)

    def join(mut self) -> Int:
        if not self._joinable:
            return EINVAL
        var error = external_call["pthread_join", c_int](self.handle, VoidPtr())
        if error == 0:
            self._joinable = False
            self.handle = 0
        return Int(error)


struct _MutexStorage:
    # Native C probes verify 64 bytes on macOS and 48 on Linux ARM64, align 8.
    # Never copy a live mutex: its original allocation survives until destroy.
    comptime WORDS = 6 if CompilationTarget.is_linux() else 8
    var words: Array[UInt64, Self.WORDS]

    def __init__(out self):
        self.words = Array[UInt64, Self.WORDS](fill=0)


@fieldwise_init
struct MutexHandle(TrivialRegisterPassable):
    var _storage: Pointer[_MutexStorage, MutUntrackedOrigin]

    @no_inline
    def lock(self) -> Int:
        return Int(
            external_call["pthread_mutex_lock", c_int](Int(self._storage))
        )

    @no_inline
    def unlock(self) -> Int:
        return Int(
            external_call["pthread_mutex_unlock", c_int](Int(self._storage))
        )


struct Mutex(Movable):
    var _owner: OwnedPointer[_MutexStorage]

    def __init__(out self) raises:
        comptime assert (
            CompilationTarget.is_macos() or CompilationTarget.is_linux()
        ), "macOS/Linux mutex ABI only"
        var owner = OwnedPointer(_MutexStorage())
        var error = external_call["pthread_mutex_init", c_int](
            Int(owner.ptr()), Int(0)
        )
        if error != 0:
            raise Error(String("pthread_mutex_init: ", error))
        self._owner = owner^

    def __deinit__(deinit self):
        var error = external_call["pthread_mutex_destroy", c_int](
            Int(self._owner.ptr())
        )
        # The integer FFI argument carries no origin. Keep allocation alive
        # until native destruction returns, then release the original owner.
        _ = self._owner^
        if error != 0:
            abort(String("pthread_mutex_destroy: ", error))

    def handle(self) -> MutexHandle:
        # Shared handles mutate only through pthread synchronization. Casting
        # the allocation address does not borrow the owner mutably across users.
        return MutexHandle(
            Pointer[_MutexStorage, MutUntrackedOrigin](
                unsafe_from_address=Int(self._owner.ptr())
            )
        )


struct _ConditionStorage:
    # C ABI probes: 48 bytes, alignment 8 on macOS and Linux ARM64.
    var words: Array[UInt64, 6]

    def __init__(out self):
        self.words = Array[UInt64, 6](fill=0)


struct Condition(Movable):
    """Address-stable pthread condition; destroy only after all users join."""

    var _owner: OwnedPointer[_ConditionStorage]

    def __init__(out self) raises:
        var owner = OwnedPointer(_ConditionStorage())
        if external_call["pthread_cond_init", c_int](Int(owner.ptr()), Int(0)):
            raise Error("pthread_cond_init failed")
        self._owner = owner^

    def __deinit__(deinit self):
        var error = external_call["pthread_cond_destroy", c_int](
            Int(self._owner.ptr())
        )
        _ = self._owner^
        if error:
            abort("pthread_cond_destroy failed")

    def wait(self, mutex: MutexHandle):
        if external_call["pthread_cond_wait", c_int](
            Int(self._owner.ptr()), Int(mutex._storage)
        ):
            abort("pthread_cond_wait failed")

    def broadcast(self):
        if external_call["pthread_cond_broadcast", c_int](
            Int(self._owner.ptr())
        ):
            abort("pthread_cond_broadcast failed")
