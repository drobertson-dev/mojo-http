"""epoll backend (Linux) for `Poller` (see `poller.mojo`).

Plain functions over an epoll descriptor and a caller-owned event buffer of
`EP_EVENT_BYTES`-byte slots. Each socket is registered once, edge-triggered
(`EPOLLET`) for input, peer half-close (`EPOLLRDHUP`) and, when asked, output,
matching the kqueue backend's semantics. Cross-thread wakeups use an eventfd
registered with token 0; `ep_wait` drains it.

`struct epoll_event` is `{u32 events; u64 data}`: packed (12 bytes) on x86-64
and naturally aligned (16 bytes, data at offset 8) elsewhere, so fields are
copied with `memcpy` at architecture-specific offsets.
"""

from std.ffi import external_call, c_int, c_uint
from std.memory import unsafe_memcpy
from std.sys.info import CompilationTarget

from .readiness import READABLE, WRITABLE, HANGUP, ERROR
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


def ep_open(mut wake_fd: c_int) -> c_int:
    """A new epoll instance with its wakeup eventfd registered (token 0), or
    -1. The eventfd is returned through `wake_fd`."""
    var ep = external_call["epoll_create1", c_int](EPOLL_CLOEXEC)
    if ep < 0:
        return ep
    wake_fd = external_call["eventfd", c_int](c_uint(0), EFD_CLOEXEC | EFD_NONBLOCK)
    if wake_fd < 0 or _ctl(ep, EPOLL_CTL_ADD, Int(wake_fd), EPOLLIN, 0) != 0:
        _ = external_call["close", c_int](ep)
        return -1
    return ep


def ep_register(ep: c_int, fd: Int, token: Int, want_write: Bool) -> Bool:
    var events = EPOLLIN | EPOLLRDHUP | EPOLLET
    if want_write:
        events |= EPOLLOUT
    return _ctl(ep, EPOLL_CTL_ADD, fd, events, UInt64(token)) == 0


def ep_deregister(ep: c_int, fd: Int):
    _ = _ctl(ep, EPOLL_CTL_DEL, fd, 0, 0)


def ep_wake(wake_fd: c_int):
    _ = external_call["eventfd_write", c_int](wake_fd, UInt64(1))


@fieldwise_init
struct _TimeSpec(TrivialRegisterPassable):
    var sec: Int64
    var nsec: Int64


def ep_wait(ep: c_int, wake_fd: c_int, events: Int, cap: Int, timeout_ns: Int) -> Int:
    """Wait up to `timeout_ns` (-1 forever, 0 poll). Returns the number of
    events, 0 on EINTR, or -errno. Wakeup events (token 0) are drained here
    and still counted; callers skip token 0."""
    var ts = _TimeSpec(Int64(timeout_ns // 1_000_000_000), Int64(timeout_ns % 1_000_000_000))
    var ts_addr = 0 if timeout_ns < 0 else Int(Pointer(to=ts))
    # epoll_pwait2 (Linux 5.11+) takes a timespec; fall back to epoll_wait's
    # milliseconds, rounded up so short timers don't spin.
    var n = Int(external_call["epoll_pwait2", c_int](ep, events, c_int(cap), ts_addr, 0))
    _ = ts  # keep the timespec alive across the call
    if n < 0 and errno() == ENOSYS:
        var ms = -1 if timeout_ns < 0 else (timeout_ns + 999_999) // 1_000_000
        n = Int(external_call["epoll_wait", c_int](ep, events, c_int(cap), c_int(ms)))
    if n < 0:
        var e = errno()
        return 0 if e == EINTR else -e
    var i = 0
    while i < n:
        if ep_token(events, i) == 0:
            var counter = UInt64(0)
            _ = external_call["eventfd_read", c_int](wake_fd, Int(Pointer(to=counter)))
            _ = counter
        i += 1
    return n


@always_inline
def ep_token(events: Int, i: Int) -> Int:
    """Token of event `i`, or 0 for the internal wakeup event."""
    return Int(_load_u64(events + i * EP_EVENT_BYTES + _DATA_OFFSET))


@always_inline
def ep_readiness(events: Int, i: Int) -> Int:
    var ev = _load_u32(events + i * EP_EVENT_BYTES)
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
