"""Timer entries in order of (deadline, insertion sequence): FIFO lanes, and a binary
min-heap for what they don't take.

Most timers come in deadline order: a connection's read timeout is now plus the same
seconds every time, a handler's sleep the same milliseconds. Each lane takes timers no
earlier than its last, so those runs cost O(1) a push and a pop; the heap holds the rest,
and stays small instead of sifting a short sleep past thousands of read timeouts.

Entries are not removed when their wait ends early: a wake-up for a task that
has since moved on is recognised as stale by its wait token (see `WaitToken`)
and dropped when it reaches the front. Left alone, stale entries accumulate at
request rate x timeout (e.g. 220k req/s x 5 s), so the owner counts them and
calls `compact` once they dominate (see `Executor._fire_timers`).
"""


comptime _LANES = 2
"""FIFO lanes beside the heap: enough for the read timeouts and one sleep's length."""
comptime _LANE_SHIFT = 4096
"""Entries a lane lets accumulate at its front, taken, before moving the rest down."""
comptime _KEEP_CAPACITY = 4096
"""Entries' worth of capacity `compact` keeps whatever it drops: stale entries come back
at request rate, and room for them is cheaper kept than grown again."""


@fieldwise_init
struct TimerEntry(TrivialRegisterPassable):
    var deadline: Int
    var seq: Int
    var rec: Int
    var gen: Int
    var wseq: Int

    @always_inline
    def before(self, other: Self) -> Bool:
        if self.deadline != other.deadline:
            return self.deadline < other.deadline
        return self.seq < other.seq


struct TimerHeap(Movable, Sized):
    var _items: List[TimerEntry]
    """The heap: the timers no lane takes."""
    var _lanes: List[List[TimerEntry]]
    """Each lane's entries from `_heads[k]` on, in deadline order."""
    var _heads: List[Int]
    var _count: Int
    """Entries in the lanes and the heap together."""
    var _next_seq: Int

    def __init__(out self):
        self._items = List[TimerEntry](capacity=64)
        self._lanes = List[List[TimerEntry]](capacity=_LANES)
        self._heads = List[Int](length=_LANES, fill=0)
        for _ in range(_LANES):
            self._lanes.append(List[TimerEntry](capacity=64))
        self._count = 0
        self._next_seq = 0

    @always_inline
    def __len__(self) -> Int:
        return self._count

    @always_inline
    def is_empty(self) -> Bool:
        return self._count == 0

    @always_inline
    def _source(self) -> Int:
        """Where the earliest entry is: a lane's index, _LANES for the heap, -1 if none."""
        var best = _LANES if len(self._items) > 0 else -1
        for k in range(_LANES):
            if self._heads[k] < len(self._lanes[k]):
                if best < 0 or self._lanes[k][self._heads[k]].before(self._front(best)):
                    best = k
        return best

    @always_inline
    def _front(self, source: Int) -> TimerEntry:
        if source == _LANES:
            return self._items[0]
        return self._lanes[source][self._heads[source]]

    @always_inline
    def next_deadline(self) -> Int:
        """Earliest deadline. Must be non-empty."""
        return self._front(self._source()).deadline

    def push(mut self, deadline: Int, rec: Int, gen: Int, wseq: Int):
        var e = TimerEntry(deadline, self._next_seq, rec, gen, wseq)
        self._next_seq += 1
        self._count += 1
        for k in range(_LANES):
            var n = len(self._lanes[k])
            if self._heads[k] == n:
                self._lanes[k].shrink(0)
                self._heads[k] = 0
                self._lanes[k].append(e)
                return
            if self._lanes[k][n - 1].deadline <= deadline:
                self._lanes[k].append(e)
                return
        self._items.append(e)
        var i = len(self._items) - 1
        while i > 0:
            var parent = (i - 1) // 2
            if not self._items[i].before(self._items[parent]):
                break
            var tmp = self._items[i]
            self._items[i] = self._items[parent]
            self._items[parent] = tmp
            i = parent

    def pop(mut self) -> TimerEntry:
        """Remove and return the earliest entry. Must be non-empty."""
        self._count -= 1
        var source = self._source()
        if source < _LANES:
            var e = self._lanes[source][self._heads[source]]
            self._heads[source] += 1
            self._trim(source)
            return e
        var top = self._items[0]
        var last = self._items.pop()
        if len(self._items) > 0:
            self._items[0] = last
            self._sift_down(0)
        return top

    def _trim(mut self, k: Int):
        """Lane `k` after a pop: emptied, or its taken front let go of once it's large."""
        var h = self._heads[k]
        var n = len(self._lanes[k])
        if h == n:
            self._lanes[k].shrink(0)
            self._heads[k] = 0
        elif h >= _LANE_SHIFT and 2 * h >= n:
            for i in range(h, n):
                self._lanes[k][i - h] = self._lanes[k][i]
            self._lanes[k].shrink(n - h)
            self._heads[k] = 0

    def compact[live: def(TimerEntry) thin -> Bool](mut self) -> Int:
        """Drop every entry for which `live` is false: the lanes keep their order, the
        heap is rebuilt in O(n). Returns the number of entries kept. The lists keep
        their capacity, which stale entries come back to fill (a new one would grow
        again by doubling, each time), unless it is far more than they will need."""
        for k in range(_LANES):
            var kept = 0
            for i in range(self._heads[k], len(self._lanes[k])):
                if live(self._lanes[k][i]):
                    self._lanes[k][kept] = self._lanes[k][i]
                    kept += 1
            self._lanes[k].shrink(kept)
            self._heads[k] = 0
        var n = len(self._items)
        var keep = 0
        for i in range(n):
            if live(self._items[i]):
                self._items[keep] = self._items[i]
                keep += 1
        self._items.shrink(keep)
        if self._items.capacity() > 8 * max(keep, _KEEP_CAPACITY):
            var kept = List[TimerEntry](capacity=2 * max(keep, _KEEP_CAPACITY))
            for i in range(keep):
                kept.append(self._items[i])
            self._items = kept^
        var i = len(self._items) // 2 - 1
        while i >= 0:
            self._sift_down(i)
            i -= 1
        self._count = len(self._items)
        for k in range(_LANES):
            self._count += len(self._lanes[k])
        return self._count

    def _sift_down(mut self, start: Int):
        var n = len(self._items)
        var i = start
        while True:
            var l = 2 * i + 1
            if l >= n:
                break
            var smallest = l
            var r = l + 1
            if r < n and self._items[r].before(self._items[l]):
                smallest = r
            if not self._items[smallest].before(self._items[i]):
                break
            var tmp = self._items[i]
            self._items[i] = self._items[smallest]
            self._items[smallest] = tmp
            i = smallest
