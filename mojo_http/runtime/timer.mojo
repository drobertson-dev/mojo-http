"""Binary min-heap of timer entries ordered by (deadline, insertion sequence).

Entries are not removed when their wait ends early: a wake-up for a task that
has since moved on is recognised as stale by its wait token (see `WaitToken`)
and dropped when it reaches the top. Left alone, stale entries accumulate at
request rate x timeout (e.g. 220k req/s x 5 s), so the owner counts them and
calls `compact` once they dominate (see `Executor._fire_timers`).
"""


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
    var _next_seq: Int

    def __init__(out self):
        self._items = List[TimerEntry](capacity=64)
        self._next_seq = 0

    @always_inline
    def __len__(self) -> Int:
        return len(self._items)

    @always_inline
    def is_empty(self) -> Bool:
        return len(self._items) == 0

    @always_inline
    def next_deadline(self) -> Int:
        """Earliest deadline. Heap must be non-empty."""
        return self._items[0].deadline

    def push(mut self, deadline: Int, rec: Int, gen: Int, wseq: Int):
        var e = TimerEntry(deadline, self._next_seq, rec, gen, wseq)
        self._next_seq += 1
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
        """Remove and return the earliest entry. Heap must be non-empty."""
        var top = self._items[0]
        var last = self._items.pop()
        if len(self._items) > 0:
            self._items[0] = last
            self._sift_down(0)
        return top

    def compact[live: def(TimerEntry) thin -> Bool](mut self) -> Int:
        """Drop every entry for which `live` is false and rebuild the heap in
        O(n). Returns the number of entries kept. The list keeps its capacity,
        which stale entries come back to fill (a new one would grow again by
        doubling, each time), unless it is far more than they will need."""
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
        return len(self._items)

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
