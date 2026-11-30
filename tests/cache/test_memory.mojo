# The process-wide cache (mojo_http/cache/memory.mojo): set, get, a time to
# live that passes, remove, copies that share it, a full shard making
# room (what it looks at to do so, and what goes), keys chosen for one
# shard of an unkeyed hash, and four threads at once on the same keys.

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


def test_room_costs_the_same_in_a_large_cache() raises:
    """A new key in a full shard of 500 entries: eight of them are looked
    at, not the shard."""
    var cache = MemoryCache(64 * 500)
    for i in range(64000):
        cache.set(String("fill:", i), "v".as_bytes(), 600000)
    assert_equal(cache.count(), 64 * 500)
    var before = cache._looked()
    for i in range(5000):
        cache.set(String("new:", i), "v".as_bytes(), 600000)
    var looked = cache._looked() - before
    assert_true(looked > 0)
    assert_true(looked <= 8 * 5000, String("entries looked at for 5000 new keys: ", looked))
    assert_equal(cache.count(), 64 * 500)
    # What went was old: the last keys set are all there.
    var out = List[UInt8]()
    for i in range(4980, 5000):
        assert_true(cache.get(String("new:", i), out))
    # A removal leaves no gap: the shard takes a new key without looking.
    before = cache._looked()
    for i in range(4980, 5000):
        cache.remove(String("new:", i))
    assert_equal(cache.count(), 64 * 500 - 20)
    for i in range(4980, 5000):
        assert_false(cache.get(String("new:", i), out))
        cache.set(String("new:", i), "w".as_bytes(), 600000)
    assert_equal(cache._looked(), before)
    for i in range(4980, 5000):
        assert_true(cache.get(String("new:", i), out))
        assert_equal(_text(out), "w")


def test_room_takes_the_expired_then_the_oldest() raises:
    var cache = MemoryCache(64 * 8)  # eight a shard: all of them are looked at
    var out = List[UInt8]()
    # Entries whose time is up go before older ones that are fresh.
    for i in range(16):
        cache.set(String("fresh", i), "f".as_bytes(), 600000)
    for i in range(4000):
        cache.set(String("stale", i), "s".as_bytes(), 0)
    assert_equal(cache.count(), 64 * 8)
    for i in range(16):
        assert_true(cache.get(String("fresh", i), out))
    # Then the one set longest ago: a key set again every fourth set is
    # never that among eight.
    for i in range(4000):
        if i % 4 == 0:
            cache.set("hot", String(i).as_bytes(), 600000)
        cache.set(String("k", i), "v".as_bytes(), 600000)
    assert_true(cache.get("hot", out))
    assert_equal(_text(out), "3996")
    for i in range(3992, 4000):
        assert_true(cache.get(String("k", i), out))
    assert_false(cache.get("fresh0", out))
    assert_equal(cache.count(), 64 * 8)


def _fnv(s: StringSpan) -> UInt64:
    var h = UInt64(14695981039346656037)
    for b in s.as_bytes():
        h ^= UInt64(b)
        h *= UInt64(1099511628211)
    return h


def test_keys_cannot_be_chosen_for_one_shard() raises:
    """200 keys that FNV-1a alone puts in one shard of 64: with the cache's
    own number mixed in they fall all over it, and stay."""
    var cache = MemoryCache(64 * 4)
    var chosen = 0
    var i = 0
    while chosen < 200:
        var key = String("item:", i)
        i += 1
        if _fnv(key) % 64 == 0:
            cache.set(key, "v".as_bytes(), 600000)
            chosen += 1
    assert_true(cache.count() > 100, String("of 200 keys chosen for one shard of four entries, held: ", cache.count()))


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


def test_a_time_to_live_too_long_for_the_clock_is_kept() raises:
    # Written very large to mean "keep it": kept. (Each of these, in nanoseconds,
    # used to come round to no time at all or less, and the entry was gone at once.)
    var cache = MemoryCache(1000)
    var out = List[UInt8]()
    for ttl in [Int.MAX, 1 << 58, Int.MAX - 1]:
        cache.set("kept", "x".as_bytes(), ttl)
        assert_true(cache.get("kept", out), String(ttl))
        cache.remove("kept")
    cache.set("gone", "x".as_bytes(), -1)
    assert_false(cache.get("gone", out))  # less than no time is still none


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
