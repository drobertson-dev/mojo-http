"""epoll backend (Linux): `EpollPoller` (see `poller.mojo`).

Each socket is registered once, edge-triggered (`EPOLLET`) for input, peer
half-close (`EPOLLRDHUP`) and, when asked, output, matching the kqueue
backend's semantics. Cross-thread wakeups use an eventfd
registered with token 0; `EpollPoller.wait` drains it.

`struct epoll_event` is `{u32 events; u64 data}`: packed (12 bytes) on x86-64
and naturally aligned (16 bytes, data at offset 8) elsewhere, so fields are
copied with `memcpy` at architecture-specific offsets.
"""

from std.ffi import external_call, c_int, c_uint
from std.memory import unsafe_memcpy
from std.sys.info import CompilationTarget

from .readiness import READABLE, WRITABLE, HANGUP, ERROR, PollerBackend, EventBuffer
from .socket import EINTR, errno

comptime EPOLL_CTL_ADD = c_int(1)
comptime EPOLL_CTL_DEL = c_int(2)
comptime EPOLLIN = UInt32(0x001)
comptime EPOLLOUT = UInt32(0x004)
comptime EPOLLERR = UInt32(0x008)
comptime EPOLLHUP = UInt32(0x010)
comptime EPOLLRDHUP = UInt32(0x2000)
comptime EPOLLET = UInt32(0x80000000)
comptime EPOLL_CLOEXEC = c_int(0x80000)
comptime EFD_CLOEXEC = c_int(0x80000)
comptime EFD_NONBLOCK = c_int(0x800)
comptime ENOSYS = 38

comptime _SYS_EPOLL_PWAIT2 = 441
"""epoll_pwait2's system call number, the same on x86-64 and ARM64."""
comptime EP_EVENT_BYTES = 12 if CompilationTarget.is_x86() else 16
"""Size of one `struct epoll_event` slot in the event buffer."""
comptime _DATA_OFFSET = 4 if CompilationTarget.is_x86() else 8


@always_inline
def _load_u32(addr: Int) -> UInt32:
    var v = UInt32(0)
    unsafe_memcpy(
        dest=Pointer(to=v).unsafe_origin_cast[MutUntrackedOrigin]().unsafe_bitcast[UInt8](),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        count=4,
    )
    return v


@always_inline
def _load_u64(addr: Int) -> UInt64:
    var v = UInt64(0)
    unsafe_memcpy(
        dest=Pointer(to=v).unsafe_origin_cast[MutUntrackedOrigin]().unsafe_bitcast[UInt8](),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        count=8,
    )
    return v


@always_inline
def _store_event(slot: Int, events: UInt32, data: UInt64):
    var e = events
    var d = data
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=slot),
        src=Pointer(to=e).unsafe_bitcast[UInt8](),
        count=4,
    )
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=slot + _DATA_OFFSET),
        src=Pointer(to=d).unsafe_bitcast[UInt8](),
        count=8,
    )


@always_inline
def _ctl(ep: c_int, op: c_int, fd: Int, events: UInt32, data: UInt64) -> c_int:
    var ev = Array[UInt64, 2](fill=0)  # holds one epoll_event in either layout
    var slot = Int(ev.unsafe_ptr())
    _store_event(slot, events, data)
    var rc = external_call["epoll_ctl", c_int](ep, op, c_int(fd), slot)
    _ = ev^  # keep alive: the Int address does not extend its lifetime
    return rc


@fieldwise_init
struct _TimeSpec(TrivialRegisterPassable):
    var sec: Int64
    var nsec: Int64


struct EpollPoller(PollerBackend):
    """`PollerBackend` over epoll (Linux)."""

    var fd: c_int
    var wake_fd: c_int
    """eventfd registered under token 0; `wait` drains it."""
    var _events: EventBuffer
    var _cap: Int
    var _last_error: Int

    def __init__(out self, capacity: Int) raises:
        var ep = external_call["epoll_create1", c_int](EPOLL_CLOEXEC)
        if ep < 0:
            raise Error(String("epoll_create1: errno ", errno()))
        var wake = external_call["eventfd", c_int](c_uint(0), EFD_CLOEXEC | EFD_NONBLOCK)
        if wake < 0 or _ctl(ep, EPOLL_CTL_ADD, Int(wake), EPOLLIN, 0) != 0:
            var e = errno()
            if wake >= 0:
                _ = external_call["close", c_int](wake)
            _ = external_call["close", c_int](ep)
            raise Error(String("epoll wakeup eventfd: errno ", e))
        self.fd = ep
        self.wake_fd = wake
        self._events = EventBuffer(capacity * EP_EVENT_BYTES)
        self._cap = capacity
        self._last_error = 0

    def __deinit__(deinit self):
        if self.fd >= 0:
            _ = external_call["close", c_int](self.fd)
        _ = external_call["close", c_int](self.wake_fd)

    def register(self, fd: Int, token: Int, want_write: Bool) -> Bool:
        var events = EPOLLIN | EPOLLRDHUP | EPOLLET
        if want_write:
            events |= EPOLLOUT
        return _ctl(self.fd, EPOLL_CTL_ADD, fd, events, UInt64(token)) == 0

    def deregister(self, fd: Int, had_write: Bool):
        _ = _ctl(self.fd, EPOLL_CTL_DEL, fd, 0, 0)

    def capacity(self) -> Int:
        """The most events one `wait` returns."""
        return self._cap

    def native_fd(self) -> Int:
        return Int(self.fd)

    def wake(self):
        _ = external_call["eventfd_write", c_int](self.wake_fd, UInt64(1))

    def wait(mut self, timeout_ns: Int) -> Int:
        """Wakeup events (token 0) are drained here and still counted;
        callers skip token 0."""
        var events = self._events.addr()
        var ts = _TimeSpec(Int64(timeout_ns // 1_000_000_000), Int64(timeout_ns % 1_000_000_000))
        var ts_addr = 0 if timeout_ns < 0 else Int(Pointer(to=ts))
        # epoll_pwait2 (Linux 5.11+) takes a timespec; fall back to
        # epoll_wait's milliseconds, rounded up so short timers don't spin.
        # It is called as a system call: glibc's wrapper exists only from
        # 2.35, which would make binaries refuse to start on older systems
        # (findings R11). No signal mask (NULL), so its size is unused.
        var n = Int(
            external_call["syscall", Int, num_fixed_args=1](
                _SYS_EPOLL_PWAIT2, Int(self.fd), events, Int(self._cap), ts_addr, Int(0), Int(0)
            )
        )
        _ = ts  # keep the timespec alive across the call
        if n < 0 and errno() == ENOSYS:
            var ms = -1 if timeout_ns < 0 else min((timeout_ns + 999_999) // 1_000_000, 2147483647)  # (a c_int: longer wakes early, to wait again)
            n = Int(external_call["epoll_wait", c_int](self.fd, events, c_int(self._cap), c_int(ms)))
        if n < 0:
            var e = errno()
            if e == EINTR:
                return 0
            self._last_error = e
            return -1
        var i = 0
        while i < n:
            if self.token(i) == 0:
                var counter = UInt64(0)
                _ = external_call["eventfd_read", c_int](self.wake_fd, Int(Pointer(to=counter)))
                _ = counter
            i += 1
        return n

    def last_error(self) -> Int:
        return self._last_error

    @always_inline
    def token(self, i: Int) -> Int:
        return Int(_load_u64(self._events.addr() + i * EP_EVENT_BYTES + _DATA_OFFSET))

    @always_inline
    def readiness(self, i: Int) -> Int:
        var ev = _load_u32(self._events.addr() + i * EP_EVENT_BYTES)
        var r = 0
        if (ev & EPOLLIN) != 0:
            r |= READABLE
        if (ev & EPOLLOUT) != 0:
            r |= WRITABLE
        if (ev & (EPOLLHUP | EPOLLRDHUP)) != 0:
            r |= HANGUP
        if (ev & EPOLLERR) != 0:
            r |= ERROR
        return r

    def descriptor(self) -> Int:
        return Int(self.fd)

    def release_descriptor(mut self) -> Int:
        var fd = Int(self.fd)
        self.fd = -1
        return fd
