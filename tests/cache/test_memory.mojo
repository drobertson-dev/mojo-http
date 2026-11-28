# The process-wide cache (mojo_http/cache/memory.mojo): set, get, a time to
# live that passes, remove, copies that share it, a full shard making
# room, and four threads at once on the same keys.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.cache import MemoryCache
from mojo_http.platform.thread import spawn_thread


def _text(b: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(b))


def test_basics() raises:
    var cache = MemoryCache(1000)
    var out = List[UInt8]()
    assert_false(cache.get("a", out))
    cache.set("a", "one".as_bytes(), 60000)
    assert_true(cache.get("a", out))
    assert_equal(_text(out), "one")
    cache.set("a", "two".as_bytes(), 60000)
    assert_true(cache.get("a", out))
    assert_equal(_text(out), "two")
    var copy = cache
    copy.remove("a")
    assert_false(cache.get("a", out))
    cache.set("gone", "x".as_bytes(), 0)
    assert_false(cache.get("gone", out))  # its time is already up


def test_room() raises:
    var cache = MemoryCache(64)  # one entry a shard
    for i in range(500):
        cache.set(String("k", i), String(i).as_bytes(), 60000)
    assert_true(cache.count() <= 64)
    var out = List[UInt8]()
    assert_true(cache.get("k499", out))
    assert_equal(_text(out), "499")


def _hammer(addr: Int):
    var cache = Pointer[MemoryCache, MutUntrackedOrigin](unsafe_from_address=addr)[]
    var out = List[UInt8]()
    for i in range(20000):
        var key = String("key", i % 97)
        if i % 3 == 0:
            cache.set(key, String("value-", i).as_bytes(), 60000)
        elif i % 7 == 0:
            cache.remove(key)
        elif cache.get(key, out):
            if not _text(out).startswith("value-"):
                print("torn value:", _text(out))


def test_threads() raises:
    var cache = MemoryCache(10000)
    var addr = Int(Pointer(to=cache))
    var threads = List[Int]()
    var t0 = spawn_thread(_hammer, addr)
    var t1 = spawn_thread(_hammer, addr)
    var t2 = spawn_thread(_hammer, addr)
    var t3 = spawn_thread(_hammer, addr)
    t0.join()
    t1.join()
    t2.join()
    t3.join()
    _ = threads^
    assert_true(cache.count() <= 97)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
