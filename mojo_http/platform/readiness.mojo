"""The contract every I/O backend implements, and the readiness bits it
reports (see `poller.mojo`)."""

from std.memory import alloc, dealloc, Layout, ThinAllocation

comptime READABLE = 1
comptime WRITABLE = 2
comptime HANGUP = 4
"""The peer closed its side (EOF) or the connection is gone."""
comptime ERROR = 8


trait PollerBackend(Movable, Deinitable):
    """A readiness poller owned by one executor.

    Register a descriptor once (edge-triggered) with an opaque nonzero token,
    wait for events, then read each event's token and `readiness` bits. Token
    0 is reserved for the internal wakeup that `wake()` sends from any thread.
    Everything except `wake` runs on the owning executor's thread.
    """

    def __init__(out self, capacity: Int) raises:
        """A poller reporting up to `capacity` events per `wait`."""
        ...

    def register(self, fd: Int, token: Int, want_write: Bool) -> Bool:
        """Watch `fd` for readability (and writability), edge-triggered,
        reporting `token` with its events."""
        ...

    def deregister(self, fd: Int, had_write: Bool):
        """Stop watching `fd` without closing it (for descriptors shared
        between pollers, e.g. one listening socket accepted from by every
        worker)."""
        ...

    def capacity(self) -> Int:
        """The most events one `wait` returns."""
        ...

    def native_fd(self) -> Int:
        """The epoll or kqueue descriptor: readable while events are
        pending, so another event loop can watch it (a driven executor)."""
        ...

    def wake(self):
        """Interrupt a concurrent or upcoming `wait` (safe from any thread)."""
        ...

    def wait(mut self, timeout_ns: Int) -> Int:
        """Block up to `timeout_ns` (-1 = forever, 0 = poll). Returns the
        number of events available via `token`/`readiness`, or -1 when the
        poll itself failed (errno in `last_error`). EINTR counts as 0 events.
        """
        ...

    def last_error(self) -> Int:
        """errno of the last failed `wait` (0 if none)."""
        ...

    def token(self, i: Int) -> Int:
        """Token of event `i`, or 0 for the internal wakeup event."""
        ...

    def readiness(self, i: Int) -> Int:
        """Readiness bits of event `i`."""
        ...

    def descriptor(self) -> Int:
        """The kernel poller descriptor (-1 once released)."""
        ...

    def release_descriptor(mut self) -> Int:
        """Give up ownership of the poller descriptor: it is no longer closed
        on destruction. For tests that close it themselves."""
        ...


struct EventBuffer(Movable):
    """Word-aligned storage for one `wait`'s native event records."""

    var _words: ThinAllocation[UInt64]
    var _count: Int

    def __init__(out self, bytes: Int):
        self._count = (bytes + 7) // 8
        self._words = alloc(Layout[UInt64](length=self._count)).into_thin()

    def __deinit__(deinit self):
        dealloc(self._words^.unsafe_with_layout(Layout[UInt64](length=self._count)))

    @always_inline
    def addr(self) -> Int:
        return Int(self._words.unsafe_ptr())
