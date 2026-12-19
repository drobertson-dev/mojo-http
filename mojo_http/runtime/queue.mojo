"""Growable FIFO ring buffer of `Int` values (task record addresses, tokens)."""

from std.memory import alloc, dealloc, Layout, ThinAllocation


struct IntRing(Movable, Sized):
    """FIFO queue of `Int`. Capacity is a power of two and only grows."""

    var _buf: ThinAllocation[Int]
    var _cap: Int
    var _head: Int
    var _len: Int

    def __init__(out self, capacity: Int = 64):
        var cap = 8
        while cap < capacity:
            cap *= 2
        self._buf = alloc(Layout[Int](length=cap)).into_thin()
        self._cap = cap
        self._head = 0
        self._len = 0

    def __deinit__(deinit self):
        dealloc(self._buf^.unsafe_with_layout(Layout[Int](length=self._cap)))

    @always_inline
    def __len__(self) -> Int:
        return self._len

    @always_inline
    def is_empty(self) -> Bool:
        return self._len == 0

    @always_inline
    def push(mut self, v: Int):
        if self._len == self._cap:
            self._grow()
        var idx = (self._head + self._len) & (self._cap - 1)
        self._buf.unsafe_ptr()[unsafe_offset=idx] = v
        self._len += 1

    @always_inline
    def push_front(mut self, v: Int):
        """Add `v` ahead of everything queued: the next `pop` returns it."""
        if self._len == self._cap:
            self._grow()
        self._head = (self._head - 1) & (self._cap - 1)
        self._buf.unsafe_ptr()[unsafe_offset=self._head] = v
        self._len += 1

    @always_inline
    def pop(mut self) -> Int:
        """Remove and return the oldest element. Queue must be non-empty."""
        var v = self._buf.unsafe_ptr()[unsafe_offset=self._head]
        self._head = (self._head + 1) & (self._cap - 1)
        self._len -= 1
        return v

    @always_inline
    def peek(self) -> Int:
        return self._buf.unsafe_ptr()[unsafe_offset=self._head]

    @always_inline
    def peek_at(self, k: Int) -> Int:
        """The element `k` places behind the oldest, or 0 if there are no more than `k`."""
        if k >= self._len:
            return 0
        return self._buf.unsafe_ptr()[unsafe_offset=(self._head + k) & (self._cap - 1)]

    def clear(mut self):
        self._head = 0
        self._len = 0

    def _grow(mut self):
        var new_cap = self._cap * 2
        var nb = alloc(Layout[Int](length=new_cap)).into_thin()
        var src = self._buf.unsafe_ptr()
        var dst = nb.unsafe_ptr()
        var i = 0
        while i < self._len:
            dst[unsafe_offset=i] = src[unsafe_offset=(self._head + i) & (self._cap - 1)]
            i += 1
        var old = self._buf^
        dealloc(old^.unsafe_with_layout(Layout[Int](length=self._cap)))
        self._buf = nb^
        self._cap = new_cap
        self._head = 0
