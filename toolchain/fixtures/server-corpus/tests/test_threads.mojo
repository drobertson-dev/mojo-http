"""Native start/join, scoped capture lifetime and mutex exclusion."""

from std.memory import OwnedPointer
from std.os import abort
from std.sys import CompilationTarget, align_of, size_of
from std.testing import assert_equal, assert_true
from platform.socket import EBUSY, EINVAL
from platform.threads import (
    NativeThread,
    Mutex,
    MutexHandle,
    VoidPtr,
    current_thread,
    thread_cpu_time_ns,
    _MutexStorage,
)


struct Observed:
    var thread: UInt
    var value: UInt64
    var cpu: Int

    def __init__(out self):
        self.thread = 0
        self.value = 0
        self.cpu = 0


def calculate(argument: VoidPtr) abi("C") -> VoidPtr:
    var observed = argument.value().unsafe_bitcast[Observed]()
    var before = thread_cpu_time_ns()
    var value = UInt64(current_thread())
    for _ in range(100_000):
        value = value * UInt64(6364136223846793005) + UInt64(1)
    observed[].value = value
    observed[].thread = current_thread()
    observed[].cpu = thread_cpu_time_ns() - before
    return VoidPtr()


def check_join(mut thread: NativeThread):
    if thread.join() != 0:
        abort("join failed while shared test capture remains in use")


def test_start_join_reuse() raises:
    var owner = OwnedPointer(Observed())
    var observed = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var argument = VoidPtr(observed.unsafe_bitcast[NoneType]())
    var thread = NativeThread()
    assert_true(not thread.is_joinable())
    assert_equal(thread.join(), EINVAL)
    assert_equal(thread.start(calculate, argument), 0)
    # A finished-but-unjoined native thread still owns its join resource.
    var duplicate = thread.start(calculate, argument)
    check_join(thread)
    assert_equal(duplicate, EBUSY)
    assert_true(not thread.is_joinable())
    assert_true(observed[].thread != current_thread())
    assert_true(observed[].cpu > 0)
    assert_true(observed[].value != 0)
    assert_equal(thread.join(), EINVAL)
    assert_equal(thread.start(calculate, argument), 0)
    check_join(thread)
    assert_true(observed[].cpu > 0)
    _ = owner^


def join_on_drop(argument: VoidPtr) raises:
    var thread = NativeThread()
    assert_equal(thread.start(calculate, argument), 0)
    # Explicit consumption runs fallback join before the caller checks state.
    _ = thread^


def test_destructor_join() raises:
    var owner = OwnedPointer(Observed())
    var observed = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    join_on_drop(VoidPtr(observed.unsafe_bitcast[NoneType]()))
    assert_true(observed[].thread != 0)
    assert_true(observed[].cpu > 0)
    _ = owner^


struct Counter:
    var mutex: MutexHandle
    var count: Int
    var inside: Int
    var violations: Int

    def __init__(out self, mutex: MutexHandle):
        self.mutex = mutex
        self.count = 0
        self.inside = 0
        self.violations = 0


def increment(argument: VoidPtr) abi("C") -> VoidPtr:
    var state = argument.value().unsafe_bitcast[Counter]()
    for _ in range(10_000):
        if state[].mutex.lock() != 0:
            abort("test lock failed")
        state[].inside += 1
        if state[].inside != 1:
            state[].violations += 1
        state[].count += 1
        state[].inside -= 1
        if state[].mutex.unlock() != 0:
            abort("test unlock failed")
    return VoidPtr()


def test_mutex_exclusion() raises:
    var mutex = Mutex()
    var owner = OwnedPointer(Counter(mutex.handle()))
    var state = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var argument = VoidPtr(state.unsafe_bitcast[NoneType]())
    var first = NativeThread()
    var second = NativeThread()
    var first_error = first.start(increment, argument)
    var second_error = second.start(increment, argument)
    if first.is_joinable():
        check_join(first)
    if second.is_joinable():
        check_join(second)
    assert_equal(first_error, 0)
    assert_equal(second_error, 0)
    assert_equal(state[].count, 20_000)
    assert_equal(state[].inside, 0)
    assert_equal(state[].violations, 0)
    _ = owner^
    _ = mutex^


def main() raises:
    assert_equal(
        size_of[_MutexStorage](), 48 if CompilationTarget.is_linux() else 64
    )
    assert_equal(align_of[_MutexStorage](), 8)
    assert_equal(size_of[UInt](), 8)
    test_start_join_reuse()
    test_destructor_join()
    test_mutex_exclusion()
    print(
        "PASS 3 pthread groups; start/join reuse, capture cleanup, mutex"
        " exclusion"
    )
