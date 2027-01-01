# Tests for mojo_http.platform.thread: spin_lock/spin_unlock mutual exclusion
# under contention across native threads.

from std.atomic import Atomic
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.testing import assert_equal, TestSuite
from std.time import sleep

from mojo_http.platform.thread import Thread, spawn_thread, spin_lock, spin_unlock

comptime _THREADS = 4
comptime _ROUNDS = 50_000


struct _Shared(Movable):
    var lock: Atomic[Int]
    var a: Int
    var b: Int
    var mismatch: Int

    def __init__(out self):
        self.lock = Atomic[Int](0)
        self.a = 0
        self.b = 0
        self.mismatch = 0


def _worker(addr: Int):
    var s = Pointer[_Shared, MutUntrackedOrigin](unsafe_from_address=addr)
    for _ in range(_ROUNDS):
        spin_lock(s[].lock)
        if s[].a != s[].b:
            s[].mismatch += 1
        s[].a += 1
        s[].b += 1
        spin_unlock(s[].lock)


def _holder(addr: Int):
    var s = Pointer[_Shared, MutUntrackedOrigin](unsafe_from_address=addr)
    spin_lock(s[].lock)
    s[].a = 1
    # Hold long enough that the waiter enters the slow path and yields.
    sleep(0.005)
    s[].b = 1
    spin_unlock(s[].lock)


def test_spin_lock_mutual_exclusion() raises:
    var mem = alloc(Layout[_Shared].single())
    mem.unsafe_ptr().unsafe_write(_Shared())
    var addr = Int(mem^.unsafe_leak())
    var threads = List[Thread]()
    for _ in range(_THREADS):
        threads.append(spawn_thread(_worker, addr))
    for i in range(_THREADS):
        threads[i].join()
    var s = Pointer[_Shared, MutUntrackedOrigin](unsafe_from_address=addr)
    var a = s[].a
    var b = s[].b
    var mismatch = s[].mismatch
    s.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[_Shared].single()))
    assert_equal(mismatch, 0)
    assert_equal(a, _THREADS * _ROUNDS)
    assert_equal(b, _THREADS * _ROUNDS)


def test_spin_lock_slow_path_yields() raises:
    var mem = alloc(Layout[_Shared].single())
    mem.unsafe_ptr().unsafe_write(_Shared())
    var addr = Int(mem^.unsafe_leak())
    var t = spawn_thread(_holder, addr)
    var s = Pointer[_Shared, MutUntrackedOrigin](unsafe_from_address=addr)
    while True:
        spin_lock(s[].lock)
        var done = s[].a == 1
        var saw_b = s[].b
        spin_unlock(s[].lock)
        if done:
            assert_equal(saw_b, 1)
            break
    t.join()
    s.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[_Shared].single()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
