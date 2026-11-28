"""A process-wide cache of byte values with a time to live, shared by
every worker.

    var cache = MemoryCache(max_entries=100_000)     # once, e.g. in a _Global
    var value = List[UInt8]()
    if cache.get("item:7", value): ...                # a copy, if fresh
    cache.set("item:7", json.as_bytes(), ttl_ms=1000)
    cache.remove("item:7")                            # every worker sees it

The keys hash to one of 64 shards, each a dictionary behind a spin lock
held only to look up, copy or replace an entry, so workers rarely wait on
each other. `get` copies the value out; nothing a caller holds points
into the cache. A full shard first drops its expired entries, then its
oldest. Because it is one cache for the process, a `remove` is seen by
every worker's next `get`: what a cache in front of a database needs when
writes come in on one worker and reads on another.
"""

from std.atomic import Atomic, Ordering
from std.collections import Dict
from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation, unsafe_memcpy
from std.memory.alloc import unsafe_alloc

from mojo_http.platform.clock import monotonic_ns

comptime _SHARDS = 64


@fieldwise_init
struct _Entry(Copyable, Movable):
    var value: List[UInt8]
    var expires: Int


struct _Shard(Movable):
    var lock: Atomic[Int]
    var map: Dict[String, _Entry]

    def __init__(out self):
        self.lock = Atomic[Int](0)
        self.map = Dict[String, _Entry]()


comptime _ShardPtr = Pointer[_Shard, MutUntrackedOrigin]


def _lock(s: _ShardPtr):
    var spins = 0
    while True:
        var expected = 0
        if s[].lock.compare_exchange[success_ordering=Ordering.ACQUIRE, failure_ordering=Ordering.RELAXED](expected, 1):
            return
        spins += 1
        if spins > 64:
            _ = external_call["sched_yield", c_int]()


def _unlock(s: _ShardPtr):
    s[].lock.store[ordering=Ordering.RELEASE](0)


def _hash(s: StringSpan) -> UInt64:
    """FNV-1a."""
    var h = UInt64(14695981039346656037)
    for b in s.as_bytes():
        h ^= UInt64(b)
        h *= UInt64(1099511628211)
    return h


struct _Store(Movable):
    var refs: Atomic[Int]
    var shards: List[Int]
    var per_shard: Int

    def __init__(out self, per_shard: Int):
        self.refs = Atomic[Int](1)
        self.shards = List[Int]()
        self.per_shard = per_shard
        for _ in range(_SHARDS):
            var p = unsafe_alloc[_Shard](1)
            p.unsafe_write(_Shard())
            self.shards.append(Int(p))

    def __deinit__(deinit self):
        for i in range(len(self.shards)):
            var p = _ShardPtr(unsafe_from_address=self.shards[i])
            p.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Shard].single()))


comptime _StorePtr = Pointer[_Store, MutUntrackedOrigin]


struct MemoryCache(ImplicitlyCopyable):
    """The handle: copies share the one cache, from any thread."""

    var _store: Int

    def __init__(out self, max_entries: Int = 100_000):
        var p = unsafe_alloc[_Store](1)
        p.unsafe_write(_Store(max(max_entries // _SHARDS, 1)))
        self._store = Int(p)

    def __init__(out self, *, copy: Self):
        self._store = copy._store
        _ = _StorePtr(unsafe_from_address=self._store)[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)

    def __deinit__(deinit self):
        var p = _StorePtr(unsafe_from_address=self._store)
        if p[].refs.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
            p.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Store].single()))

    def _shard(self, key: StringSpan) -> _ShardPtr:
        ref st = _StorePtr(unsafe_from_address=self._store)[]
        return _ShardPtr(unsafe_from_address=st.shards[Int(_hash(key) % UInt64(_SHARDS))])

    def get(self, key: StringSpan, mut value: List[UInt8]) -> Bool:
        """Whether `key` holds a fresh value: then a copy of it replaces
        `value`'s contents."""
        var s = self._shard(key)
        var k = String(key)
        var now = monotonic_ns()
        var found = False
        _lock(s)
        var e = s[].map.get(k)
        if e:
            ref entry = e.value()
            if entry.expires > now:
                value.clear()
                value.extend(Span(entry.value))
                found = True
        _unlock(s)
        return found

    def set(self, key: StringSpan, value: Span[UInt8, _], ttl_ms: Int):
        """Hold a copy of `value` under `key` for `ttl_ms`."""
        var s = self._shard(key)
        var entry = _Entry(List[UInt8](value), monotonic_ns() + ttl_ms * 1_000_000)
        var k = String(key)
        var cap = _StorePtr(unsafe_from_address=self._store)[].per_shard
        _lock(s)
        if len(s[].map) >= cap and k not in s[].map:
            _make_room(s, cap)
        s[].map[k^] = entry^
        _unlock(s)

    def remove(self, key: StringSpan):
        var s = self._shard(key)
        var k = String(key)
        _lock(s)
        _ = s[].map.pop(k, _Entry(List[UInt8](), 0))
        _unlock(s)

    def count(self) -> Int:
        """Entries held, expired ones included until they're dropped."""
        ref st = _StorePtr(unsafe_from_address=self._store)[]
        var n = 0
        for i in range(len(st.shards)):
            var s = _ShardPtr(unsafe_from_address=st.shards[i])
            _lock(s)
            n += len(s[].map)
            _unlock(s)
        return n


def _make_room(s: _ShardPtr, cap: Int):
    """With the shard locked: drop its expired entries, then, if it's
    still full, its oldest."""
    var now = monotonic_ns()
    var gone = List[String]()
    for item in s[].map.items():
        if item.value.expires <= now:
            gone.append(item.key.copy())
    for i in range(len(gone)):
        _ = s[].map.pop(gone[i], _Entry(List[UInt8](), 0))
    if len(s[].map) < cap:
        return
    var oldest = String()
    for key in s[].map.keys():
        oldest = key.copy()
        break
    _ = s[].map.pop(oldest, _Entry(List[UInt8](), 0))
