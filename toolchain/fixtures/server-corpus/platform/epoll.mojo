"""Linux readiness with per-direction tickets and an eventfd wakeup.

One epoll registration covers both directions of a descriptor. Its never-reused
cookie identifies a registration version, and a worker-local table holds the two
opaque tickets. wait copies both tickets before any caller can change a wait.
No kernel cookie or event contains a task pointer. Default registrations are
level-triggered; persistent registrations use EPOLLET and require the caller to
retry I/O before every wait. EPOLLONESHOT would disable both directions and is
deliberately not used.

The owner calls forget immediately before closing a registered descriptor.
It removes the kernel registration even when another dup keeps the underlying
file alive, then retires its local bookkeeping.
All operations except wake_descriptor run on the owning worker. eventfd writers
borrow its descriptor only while the poller remains alive.
"""

from std.collections import Dict
from std.ffi import c_int, c_uint, external_call
from std.memory import Layout, ThinAllocation, alloc, dealloc
from std.os import abort
from std.sys import CompilationTarget, size_of
from platform.events import (
    EVFILT_READ,
    EVFILT_WRITE,
    EVFILT_USER,
    EV_DELETE,
    EV_RECEIPT,
    EV_EOF,
    KEvent,
    TimeSpec,
    PollerBackend,
)
from platform.socket import (
    EBADF,
    EINVAL,
    ENOENT,
    EAGAIN,
    EINTR,
    close,
    errno,
    valid_descriptor,
)

comptime EPOLLIN = UInt32(1)
comptime EPOLLOUT = UInt32(4)
comptime EPOLLERR = UInt32(8)
comptime EPOLLHUP = UInt32(16)
comptime EPOLLRDHUP = UInt32(8192)
comptime EPOLLET = UInt32(0x80000000)
comptime EPOLL_CLOEXEC = 0x80000
comptime EPOLL_CTL_ADD = 1
comptime EPOLL_CTL_DEL = 2
comptime EPOLL_CTL_MOD = 3


trait _KernelEvent(TrivialRegisterPassable):
    def __init__(out self, events: UInt32, padding: UInt32, data: UInt64):
        ...

    def mask(self) -> UInt32:
        ...

    def cookie(self) -> UInt64:
        ...


@fieldwise_init
struct _AlignedEvent(_KernelEvent):
    """Linux ARM64's naturally aligned event layout."""

    var events: UInt32
    var padding: UInt32
    var data: UInt64

    @always_inline
    def mask(self) -> UInt32:
        return self.events

    @always_inline
    def cookie(self) -> UInt64:
        return self.data


struct _PackedEvent(_KernelEvent):
    """Linux x86-64's 12-byte event, without an unaligned UInt64 access.

    The kernel accepts any byte alignment. A four-byte-aligned allocation
    preserves its packed stride and gives each word a naturally aligned load.
    """

    var events: UInt32
    var lower: UInt32
    var upper: UInt32

    def __init__(out self, events: UInt32, padding: UInt32, data: UInt64):
        self.events = events
        self.lower = UInt32(data)
        self.upper = UInt32(data >> 32)

    @always_inline
    def mask(self) -> UInt32:
        return self.events

    @always_inline
    def cookie(self) -> UInt64:
        return UInt64(self.lower) | (UInt64(self.upper) << 32)


comptime EPollEvent: _KernelEvent = _PackedEvent if CompilationTarget.is_x86() else _AlignedEvent


struct _Entry(TrivialRegisterPassable):
    var cookie: UInt64
    var mask: UInt32
    var reader: UInt64
    var writer: UInt64
    var clear: Bool

    def __init__(out self):
        self.cookie = 0
        self.mask = 0
        self.reader = 0
        self.writer = 0
        self.clear = False


def wake_descriptor(descriptor: Int) -> Int:
    """Coalesce a wake; its owner keeps this eventfd open through the write."""
    if not valid_descriptor(descriptor):
        return EBADF
    var value = UInt64(1)
    var rc = external_call["write", Int](
        c_int(descriptor), Pointer(to=value), Int(8)
    )
    var error = errno() if rc < 0 else 0
    _ = value
    # A saturated eventfd is already readable, so a wake remains pending.
    if error == EAGAIN:
        return 0
    return error if error != 0 else (0 if rc == 8 else 5)


struct Poller(PollerBackend):
    var descriptor: Int
    var _wake: Int
    var _raw: ThinAllocation[EPollEvent]
    var _events: ThinAllocation[KEvent]
    var _capacity: Int
    var _count: Int
    var _entries: Dict[Int, _Entry]
    var _cookies: Dict[UInt64, Int]
    var _next_cookie: UInt64

    def __init__(out self, capacity: Int = 256) raises:
        comptime assert (
            CompilationTarget.is_linux()
            and (CompilationTarget.is_arm() or CompilationTarget.is_x86())
            and size_of[Int]() == 8
        ), "epoll requires the Linux ARM64 or x86-64 ABI"
        if capacity < 1 or capacity > 0x7FFFFFFF:
            raise Error("epoll capacity must be in 1...Int32.MAX")
        var descriptor = Int(
            external_call["epoll_create1", c_int](c_int(EPOLL_CLOEXEC))
        )
        if descriptor < 0:
            raise Error(String("epoll_create1: errno ", errno()))
        var wake = Int(
            external_call["eventfd", c_int](
                c_uint(0), c_int(0x800 | EPOLL_CLOEXEC)
            )
        )
        if wake < 0:
            var error = errno()
            _ = close(descriptor)
            raise Error(String("eventfd: errno ", error))
        var event = EPollEvent(EPOLLIN, 0, 0)
        var rc = external_call["epoll_ctl", c_int](
            c_int(descriptor),
            c_int(EPOLL_CTL_ADD),
            c_int(wake),
            Int(Pointer(to=event)),
        )
        var error = errno() if rc < 0 else 0
        _ = event
        if error != 0:
            _ = close(wake)
            _ = close(descriptor)
            raise Error(String("epoll eventfd registration: errno ", error))
        self.descriptor = descriptor
        self._wake = wake
        self._raw = alloc(Layout[EPollEvent](length=capacity)).into_thin()
        # A kernel event can report both directions. Never truncate the second
        # direction, especially with edge-triggered persistent registrations.
        self._events = alloc(Layout[KEvent](length=2 * capacity)).into_thin()
        self._capacity = capacity
        self._count = 0
        self._entries = Dict[Int, _Entry]()
        self._cookies = Dict[UInt64, Int]()
        self._next_cookie = 1

    def __deinit__(deinit self):
        _ = close(self.descriptor)
        _ = close(self._wake)
        dealloc(
            self._raw
            ^.unsafe_with_layout(Layout[EPollEvent](length=self._capacity))
        )
        dealloc(
            self._events
            ^.unsafe_with_layout(Layout[KEvent](length=2 * self._capacity))
        )

    def _cookie(mut self) -> UInt64:
        if self._next_cookie == ~UInt64(0):
            abort("epoll registration identity exhausted")
        var cookie = self._next_cookie
        self._next_cookie += 1
        return cookie

    def _apply(self, fd: Int, operation: Int, entry: _Entry) -> Int:
        var mask = entry.mask
        if (mask & EPOLLIN) != 0:
            mask |= EPOLLRDHUP
        if entry.clear:
            mask |= EPOLLET
        var event = EPollEvent(mask, 0, entry.cookie)
        var rc = external_call["epoll_ctl", c_int](
            c_int(self.descriptor),
            c_int(operation),
            c_int(fd),
            Int(Pointer(to=event)),
        )
        var error = errno() if rc < 0 else 0
        _ = event
        return error

    def _retire(mut self, fd: Int):
        var old = self._entries.pop(fd, _Entry())
        if old.cookie != 0:
            _ = self._cookies.pop(old.cookie, -1)

    def forget(mut self, fd: Int) -> Int:
        """Remove all interest before close, including duplicated listeners."""
        var entry = self._entries.get(fd, _Entry())
        var error = 0
        if entry.cookie != 0:
            error = self._apply(fd, EPOLL_CTL_DEL, entry)
        self._retire(fd)
        return error

    def _store(mut self, fd: Int, entry: _Entry):
        self._retire(fd)
        self._entries[fd] = entry
        self._cookies[entry.cookie] = fd

    def add(
        mut self,
        fd: Int,
        token: UInt64,
        write: Bool = False,
        clear: Bool = False,
    ) -> Int:
        if not valid_descriptor(fd) or not valid_descriptor(self.descriptor):
            return EBADF
        var entry = self._entries.get(fd, _Entry())
        var existing = entry.cookie != 0
        if existing and entry.clear != clear:
            return EINVAL  # epoll's edge/level mode applies to the whole fd.
        entry.cookie = self._cookie()
        entry.clear = clear
        if write:
            entry.mask |= EPOLLOUT
            entry.writer = token
        else:
            entry.mask |= EPOLLIN
            entry.reader = token
        var error = self._apply(
            fd, EPOLL_CTL_MOD if existing else EPOLL_CTL_ADD, entry
        )
        if existing and error == ENOENT:
            # An external close followed by descriptor reuse removed the old
            # kernel entry. Never transfer its other direction to this socket.
            self._retire(fd)
            entry.mask = EPOLLOUT if write else EPOLLIN
            entry.reader = 0 if write else token
            entry.writer = token if write else 0
            error = self._apply(fd, EPOLL_CTL_ADD, entry)
        if error == 0:
            self._store(fd, entry)
        return error

    def remove(mut self, fd: Int, write: Bool = False) -> Int:
        if not valid_descriptor(fd) or not valid_descriptor(self.descriptor):
            return EBADF
        var entry = self._entries.get(fd, _Entry())
        var bit = EPOLLOUT if write else EPOLLIN
        if (entry.mask & bit) == 0:
            return ENOENT
        entry.mask &= ~bit
        if write:
            entry.writer = 0
        else:
            entry.reader = 0
        entry.cookie = self._cookie()
        var error = self._apply(
            fd, EPOLL_CTL_DEL if entry.mask == 0 else EPOLL_CTL_MOD, entry
        )
        if (
            error == ENOENT
            or error == EBADF
            or (error == 0 and entry.mask == 0)
        ):
            self._retire(fd)
        elif error == 0:
            self._store(fd, entry)
        return error

    def remove_batch(mut self, changes: Int, count: Int) -> Int:
        """Apply all removals without altering the copied readiness batch.

        Linux has no kevent change-list syscall, so this is a bounded series of
        epoll_ctl calls. Caller retains the change array through this call.
        """
        if count < 1 or count > 64:
            return EINVAL
        if not valid_descriptor(self.descriptor):
            return EBADF
        var records = Pointer[KEvent, ImmUntrackedOrigin](
            unsafe_from_address=changes
        )
        var error = 0
        for i in range(count):
            var change = records[unsafe_offset=i]
            if (
                change.filter != EVFILT_READ and change.filter != EVFILT_WRITE
            ) or change.flags != (EV_DELETE | EV_RECEIPT):
                error = EINVAL
                continue
            var result = self.remove(
                Int(change.ident), change.filter == EVFILT_WRITE
            )
            if result != 0 and result != ENOENT and result != EBADF:
                error = result
        return error

    def wake_fd(self) -> Int:
        return self._wake

    def removal_call_count(self, count: Int) -> Int:
        return count

    def forget_call_count(self, fd: Int) -> Int:
        return Int(self._entries.get(fd, _Entry()).cookie != 0)

    def get_descriptor(self) -> Int:
        return self.descriptor

    def release_descriptor(mut self) -> Int:
        var descriptor = self.descriptor
        self.descriptor = -1
        return descriptor

    def wake(self) -> Int:
        return wake_descriptor(self._wake)

    def _drain_wake(self) -> Int:
        var value = UInt64(0)
        var rc = external_call["read", Int](
            c_int(self._wake), Pointer(to=value), Int(8)
        )
        var error = errno() if rc < 0 else 0
        while error == EINTR:
            rc = external_call["read", Int](
                c_int(self._wake), Pointer(to=value), Int(8)
            )
            error = errno() if rc < 0 else 0
        _ = value
        if error == EAGAIN:
            return 0
        return error if error != 0 else (0 if rc == 8 else 5)

    def _append(mut self, event: KEvent):
        self._events.unsafe_ptr()[unsafe_offset=self._count] = event
        self._count += 1

    def wait(mut self, timeout_ns: Int) -> Int:
        """Return up to 2*capacity copied direction events, or -errno.

        -1 waits indefinitely; 0 polls. epoll_pwait2 preserves nanosecond
        deadlines (Linux >= 5.11). EINTR remains visible. Call the native
        syscall directly; the glibc epoll_pwait2 wrapper needs glibc 2.35.
        """
        self._count = 0
        if timeout_ns < -1:
            return -EINVAL
        var timeout = TimeSpec(
            Int64(max(timeout_ns, 0) // 1_000_000_000),
            Int64(max(timeout_ns, 0) % 1_000_000_000),
        )
        var address = 0 if timeout_ns == -1 else Int(Pointer(to=timeout))
        var count = Int(
            external_call["syscall", Int](
                Int(441),  # __NR_epoll_pwait2 on ARM64 and x86-64
                Int(self.descriptor),
                Int(self._raw.unsafe_ptr()),
                Int(self._capacity),
                address,
                Int(0),
                Int(8),  # Kernel sigset_t size; sigmask is null.
            )
        )
        var error = errno() if count < 0 else 0
        _ = timeout
        if error != 0:
            return -error
        for i in range(count):
            var raw = self._raw.unsafe_ptr()[unsafe_offset=i]
            var cookie = raw.cookie()
            if cookie == 0:
                error = self._drain_wake()
                if error != 0:
                    self._count = 0
                    return -error
                self._append(
                    KEvent(UInt64(self._wake), EVFILT_USER, 0, 0, 0, 0)
                )
                continue
            var fd = self._cookies.get(cookie, -1)
            var entry = self._entries.get(fd, _Entry())
            if fd < 0 or entry.cookie != cookie:
                continue
            var flags = EV_EOF if (
                raw.mask() & (EPOLLHUP | EPOLLRDHUP)
            ) != 0 else UInt16(0)
            # EPOLLERR means retry the socket operation, not an errno payload.
            # Do not consume SO_ERROR here: connect must observe it itself.
            var terminal = (raw.mask() & (EPOLLERR | EPOLLHUP)) != 0
            if (entry.mask & EPOLLIN) != 0 and (
                terminal or (raw.mask() & (EPOLLIN | EPOLLRDHUP)) != 0
            ):
                self._append(
                    KEvent(UInt64(fd), EVFILT_READ, flags, 0, 0, entry.reader)
                )
            if (entry.mask & EPOLLOUT) != 0 and (
                terminal or (raw.mask() & EPOLLOUT) != 0
            ):
                self._append(
                    KEvent(UInt64(fd), EVFILT_WRITE, flags, 0, 0, entry.writer)
                )
        return self._count

    def event(self, i: Int) -> KEvent:
        if i < 0 or i >= self._count:
            abort("epoll event index outside current batch")
        return self._events.unsafe_ptr()[unsafe_offset=i]

    def _set_ticket(mut self, i: Int, ticket: UInt64):
        if i < 0 or i >= self._count:
            abort("epoll event index outside current batch")
        self._events.unsafe_ptr()[unsafe_offset=i].udata = ticket
