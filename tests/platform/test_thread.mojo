# Tests for mojo_http.platform.thread: spin_lock/spin_unlock mutual exclusion
# under contention across native threads.

from std.atomic import Atomic, Ordering
from std.memory import alloc, dealloc, Layout
from std.testing import assert_equal, assert_true, TestSuite
from std.time import sleep

from mojo_http.platform.thread import Thread, spawn_thread, spin_lock, spin_unlock

comptime _THREADS = 4
comptime _ROUNDS = 50_000


struct _Shared(Movable):
    var lock: Atomic[Int]
    var waiting: Atomic[Int]
    var a: Int
    var b: Int
    var mismatch: Int

    def __init__(out self):
        self.lock = Atomic[Int](0)
        self.waiting = Atomic[Int](0)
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


def _waiter(addr: Int):
    var s = Pointer[_Shared, MutUntrackedOrigin](unsafe_from_address=addr)
    s[].waiting.store[ordering=Ordering.release](1)
    spin_lock(s[].lock)
    s[].b = s[].a
    spin_unlock(s[].lock)


def test_spin_lock_mutual_exclusion() raises:
    var mem = alloc(Layout[_Shared].single())
    var s = mem.unsafe_ptr()
    s.unsafe_write(_Shared())
    var threads = List[Thread]()
    for _ in range(_THREADS):
        threads.append(spawn_thread(_worker, Int(s)))
    for i in range(_THREADS):
        threads[i].join()
    var a = s[].a
    var b = s[].b
    var mismatch = s[].mismatch
    s.unsafe_deinit_pointee()
    dealloc(mem^)
    assert_equal(mismatch, 0)
    assert_equal(a, _THREADS * _ROUNDS)
    assert_equal(b, _THREADS * _ROUNDS)


def test_spin_lock_contended_handoff() raises:
    var mem = alloc(Layout[_Shared].single())
    var s = mem.unsafe_ptr()
    s.unsafe_write(_Shared())
    # Take the lock first. Polling by reacquiring it can starve the other
    # thread when both run on one CPU.
    spin_lock(s[].lock)
    var t = spawn_thread(_waiter, Int(s))
    var waiting = False
    for _ in range(5000):
        waiting = s[].waiting.load[ordering=Ordering.acquire]() != 0
        if waiting:
            break
        sleep(0.001)
    sleep(0.005)  # Give the waiter time to spin before the handoff.
    s[].a = 1
    spin_unlock(s[].lock)
    t.join()
    var observed = s[].b
    s.unsafe_deinit_pointee()
    dealloc(mem^)
    assert_true(waiting, "waiter did not start")
    assert_equal(observed, 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
