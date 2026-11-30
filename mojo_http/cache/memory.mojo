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
into the cache. Because it is one cache for the process, a `remove` is
seen by every worker's next `get`: what a cache in front of a database
needs when writes come in on one worker and reads on another.

`max_entries` bounds the entries, a 64th of it to a shard, and not their
bytes: a key or a value of any size is taken. A new key in a full shard
takes the place of one of eight entries looked at there, chosen as Redis
chooses: one whose time is up, or else the one set longest ago. So a set
costs the same however large the cache is, and what goes is among the
oldest, not always the very oldest. Which shard a key falls in depends on
a number drawn when the cache is made, so keys can't be picked from
outside to fill one shard.
"""

from std.atomic import Atomic, Ordering
from std.collections import Dict
from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation, unsafe_memcpy
from std.memory.alloc import unsafe_alloc

from mojo_http.platform.clock import deadline_after, monotonic_ns, ms_to_ns

comptime _SHARDS = 64
comptime _LOOKS = 8
"""Entries a full shard looks at to find the one a new key replaces."""


@fieldwise_init
struct _Entry(Copyable, Movable):
    var key: String
    var value: List[UInt8]
    var expires: Int
    var born: Int
    """The shard's count of sets when this one was set: the lower, the
    older."""


struct _Shard(Movable):
    var lock: Atomic[Int]
    var map: Dict[String, Int]
    """Where each key's entry is in `entries`."""
    var entries: List[_Entry]
    """The entries, with no gaps (a removal moves the last one into the
    gap), so that any of them can be looked at without a walk."""
    var sets: Int
    var random: UInt64
    """Where a full shard looks next (xorshift64; never 0)."""
    var looked: Int
    """Entries looked at to make room, in all (for the tests)."""

    def __init__(out self, random: UInt64):
        self.lock = Atomic[Int](0)
        self.map = Dict[String, Int]()
        self.entries = List[_Entry]()
        self.sets = 0
        self.random = random | 1
        self.looked = 0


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


def _mix(x: UInt64) -> UInt64:
    """splitmix64's finalizer."""
    var z = x + 0x9E3779B97F4A7C15
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) * 0x94D049BB133111EB
    return z ^ (z >> 31)


def _hash(s: StringSpan, seed: UInt64) -> UInt64:
    """FNV-1a from a start that depends on `seed`, then mixed with it."""
    var h = UInt64(14695981039346656037) ^ seed
    for b in s.as_bytes():
        h ^= UInt64(b)
        h *= UInt64(1099511628211)
    return _mix(h ^ seed)


struct _Store(Movable):
    var refs: Atomic[Int]
    var shards: List[Int]
    var per_shard: Int
    var seed: UInt64
    """Mixed into every key's hash: eight bytes of the system's entropy,
    drawn when the cache is made. Which shard a key falls in can't then be
    worked out from outside."""

    def __init__(out self, per_shard: Int):
        self.refs = Atomic[Int](1)
        self.shards = List[Int]()
        self.per_shard = per_shard
        var seed = List[UInt64](length=1, fill=0)
        if Int(external_call["getentropy", c_int](seed.unsafe_ptr(), 8)) != 0:
            # No entropy to be had: the clock, which is at least not a constant.
            seed[0] = _mix(UInt64(monotonic_ns()))
        self.seed = seed[0]
        _ = seed^
        for i in range(_SHARDS):
            var p = unsafe_alloc[_Shard](1)
            p.unsafe_write(_Shard(_mix(self.seed + UInt64(i))))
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
        return _ShardPtr(unsafe_from_address=st.shards[Int(_hash(key, st.seed) % UInt64(_SHARDS))])

    def get(self, key: StringSpan, mut value: List[UInt8]) -> Bool:
        """Whether `key` holds a fresh value: then a copy of it replaces
        `value`'s contents."""
        var s = self._shard(key)
        var k = String(key)
        var now = monotonic_ns()
        var found = False
        _lock(s)
        var at = s[].map.get(k)
        if at:
            ref entry = s[].entries[at.value()]
            if entry.expires > now:
                value.clear()
                value.extend(Span(entry.value))
                found = True
        _unlock(s)
        return found

    def set(self, key: StringSpan, value: Span[UInt8, _], ttl_ms: Int):
        """Hold a copy of `value` under `key` for `ttl_ms`."""
        var s = self._shard(key)
        var now = monotonic_ns()
        var entry = _Entry(String(key), List[UInt8](value), deadline_after(now, ms_to_ns(ttl_ms)), 0)
        var k = String(key)
        var cap = _StorePtr(unsafe_from_address=self._store)[].per_shard
        _lock(s)
        s[].sets += 1
        entry.born = s[].sets
        var at = s[].map.get(k)
        if at:
            s[].entries[at.value()] = entry^
        elif len(s[].entries) >= cap:
            var i = _oldest(s, now)
            var old = s[].entries[i].key.copy()
            _ = s[].map.pop(old, -1)
            s[].entries[i] = entry^
            s[].map[k^] = i
        else:
            s[].entries.append(entry^)
            s[].map[k^] = len(s[].entries) - 1
        _unlock(s)

    def remove(self, key: StringSpan):
        var s = self._shard(key)
        var k = String(key)
        _lock(s)
        var i = s[].map.pop(k, -1)
        if i >= 0:
            # The last entry fills the gap.
            var last = s[].entries.pop()
            if i < len(s[].entries):
                s[].map[last.key.copy()] = i
                s[].entries[i] = last^
        _unlock(s)

    def count(self) -> Int:
        """Entries held, expired ones included until they're dropped."""
        ref st = _StorePtr(unsafe_from_address=self._store)[]
        var n = 0
        for i in range(len(st.shards)):
            var s = _ShardPtr(unsafe_from_address=st.shards[i])
            _lock(s)
            n += len(s[].entries)
            _unlock(s)
        return n

    def _looked(self) -> Int:
        """Entries looked at to make room for new keys, in all (for the
        tests: what a set into a full shard costs)."""
        ref st = _StorePtr(unsafe_from_address=self._store)[]
        var n = 0
        for i in range(len(st.shards)):
            var s = _ShardPtr(unsafe_from_address=st.shards[i])
            _lock(s)
            n += s[].looked
            _unlock(s)
        return n


def _oldest(s: _ShardPtr, now: Int) -> Int:
    """With the shard locked and holding something: the entry a new key
    replaces. Of `_LOOKS` entries from a place drawn at random (all of
    them in a shard no larger), the first whose time is up, or else the
    one set longest ago."""
    var x = s[].random
    x ^= x << 13
    x ^= x >> 7
    x ^= x << 17
    s[].random = x
    var n = len(s[].entries)
    var first = Int(x % UInt64(n))
    var best = first
    for j in range(min(n, _LOOKS)):
        var i = first + j
        if i >= n:
            i -= n
        s[].looked += 1
        if s[].entries[i].expires <= now:
            return i
        if s[].entries[i].born < s[].entries[best].born:
            best = i
    return best
