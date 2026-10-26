"""Readiness polling, one interface over the platform's backend.

`Poller` is what the runtime's I/O driver uses: register a descriptor once
(edge-triggered) with an opaque token, wait for events, then read each event's
token and `readiness` bits (`readiness.mojo`). Token 0 is reserved for the
internal wakeup that `wake()` sends from any thread.

The backend is chosen at compile time: kqueue on macOS (`kqueue.mojo`), epoll
on Linux (`epoll.mojo`). Each is a set of plain functions over a descriptor
and an event buffer this struct owns, so a further backend (io_uring, a
portable `poll` fallback) means another module and one more branch per
method. See docs/MODULARITY.md.
"""

from std.ffi import external_call, c_int
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.sys.info import CompilationTarget

from .readiness import READABLE, WRITABLE, HANGUP, ERROR
from .kqueue import (
    KQ_EVENT_BYTES,
    kq_open,
    kq_register,
    kq_deregister,
    kq_wake,
    kq_wait,
    kq_token,
    kq_readiness,
)
from .epoll import (
    EP_EVENT_BYTES,
    ep_open,
    ep_register,
    ep_deregister,
    ep_wake,
    ep_wait,
    ep_token,
    ep_readiness,
)

comptime EVENT_BYTES = KQ_EVENT_BYTES if CompilationTarget.is_macos() else EP_EVENT_BYTES
comptime BACKEND = "kqueue" if CompilationTarget.is_macos() else "epoll"


struct Poller(Movable):
    var fd: c_int
    """The kqueue or epoll descriptor."""
    var wake_fd: c_int
    """The wakeup eventfd (epoll), or -1 (kqueue uses a user event)."""
    var _events: ThinAllocation[UInt64]
    var _words: Int
    var _cap: Int
    var _n: Int
    var last_error: Int
    """errno of the last failed `wait` (0 if none)."""

    def __init__(out self, capacity: Int = 1024) raises:
        self._cap = capacity
        self._words = (capacity * EVENT_BYTES + 7) // 8
        self._events = alloc(Layout[UInt64](count=self._words)).into_thin()
        self._n = 0
        self.last_error = 0
        self.wake_fd = -1
        comptime if CompilationTarget.is_macos():
            self.fd = kq_open()
        else:
            var wake = c_int(-1)
            self.fd = ep_open(wake)
            self.wake_fd = wake
        if self.fd < 0:
            dealloc(self._events^.unsafe_with_layout(Layout[UInt64](count=self._words)))
            raise Error(String(BACKEND, " poller creation failed"))

    def __deinit__(deinit self):
        _ = external_call["close", c_int](self.fd)
        if self.wake_fd >= 0:
            _ = external_call["close", c_int](self.wake_fd)
        dealloc(self._events^.unsafe_with_layout(Layout[UInt64](count=self._words)))

    @always_inline
    def _buf(self) -> Int:
        return Int(self._events.unsafe_ptr())

    def register(self, fd: Int, token: Int, want_write: Bool = True) -> Bool:
        """Watch `fd` for readability (and writability), edge-triggered,
        reporting `token` (nonzero) with its events."""
        comptime if CompilationTarget.is_macos():
            return kq_register(self.fd, fd, token, want_write)
        else:
            return ep_register(self.fd, fd, token, want_write)

    def deregister(self, fd: Int, had_write: Bool):
        """Stop watching `fd` without closing it (for descriptors shared
        between pollers, e.g. one listening socket accepted from by every
        worker)."""
        comptime if CompilationTarget.is_macos():
            kq_deregister(self.fd, fd, had_write)
        else:
            ep_deregister(self.fd, fd)

    def wake(self):
        """Interrupt a concurrent or upcoming `wait` (safe from any thread)."""
        comptime if CompilationTarget.is_macos():
            kq_wake(self.fd)
        else:
            ep_wake(self.wake_fd)

    def wait(mut self, timeout_ns: Int) -> Int:
        """Block up to `timeout_ns` (-1 = forever, 0 = poll). Returns the
        number of events available via `token`/`readiness`, or -1 when the
        poll itself failed (errno in `last_error`). EINTR counts as 0 events."""
        var n: Int
        comptime if CompilationTarget.is_macos():
            n = kq_wait(self.fd, self._buf(), self._cap, timeout_ns)
        else:
            n = ep_wait(self.fd, self.wake_fd, self._buf(), self._cap, timeout_ns)
        if n < 0:
            self._n = 0
            self.last_error = -n
            return -1
        self._n = n
        return n

    @always_inline
    def token(self, i: Int) -> Int:
        """Token of event `i`, or 0 for the internal wakeup event."""
        comptime if CompilationTarget.is_macos():
            return kq_token(self._buf(), i)
        else:
            return ep_token(self._buf(), i)

    @always_inline
    def readiness(self, i: Int) -> Int:
        comptime if CompilationTarget.is_macos():
            return kq_readiness(self._buf(), i)
        else:
            return ep_readiness(self._buf(), i)
