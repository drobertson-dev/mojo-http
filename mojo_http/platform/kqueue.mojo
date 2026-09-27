"""kqueue event notification (macOS/BSD).

The poller hands out raw readiness: for each event, the registered token
(an opaque address chosen by the caller) plus readable/writable/hangup/error
bits. Registration is edge-triggered (`EV_CLEAR`): an event is reported once
per state change, so the owner must track readiness and only wait after an
operation actually returned EAGAIN.
"""

from std.ffi import external_call, c_int
from std.memory import alloc, dealloc, Layout, ThinAllocation

from .socket import EINTR, errno

comptime EVFILT_READ = Int16(-1)
comptime EVFILT_WRITE = Int16(-2)
comptime EVFILT_USER = Int16(-10)
comptime EV_ADD = UInt16(0x0001)
comptime EV_DELETE = UInt16(0x0002)
comptime EV_ENABLE = UInt16(0x0004)
comptime EV_CLEAR = UInt16(0x0020)
comptime EV_ERROR = UInt16(0x4000)
comptime EV_EOF = UInt16(0x8000)
comptime NOTE_TRIGGER = UInt32(0x01000000)

comptime WAKE_IDENT = UInt64(0x6D6F6A6F)  # EVFILT_USER ident for wakeups


struct KEvent(TrivialRegisterPassable):
    """`struct kevent64_s` (48 bytes). All calls go through `kevent64`: a
    kqueue used with `kevent64` rejects the plain `kevent` interface, and only
    `kevent64` offers KEVENT_FLAG_IMMEDIATE (see `Poller.wait`)."""

    var ident: UInt64
    var filter: Int16
    var flags: UInt16
    var fflags: UInt32
    var data: Int64
    var udata: UInt64
    var ext0: UInt64
    var ext1: UInt64

    def __init__(
        out self,
        ident: UInt64,
        filter: Int16,
        flags: UInt16,
        fflags: UInt32,
        data: Int64,
        udata: UInt64,
    ):
        self.ident = ident
        self.filter = filter
        self.flags = flags
        self.fflags = fflags
        self.data = data
        self.udata = udata
        self.ext0 = 0
        self.ext1 = 0


@fieldwise_init
struct TimeSpec(TrivialRegisterPassable):
    var sec: Int64
    var nsec: Int64


comptime KEVENT_FLAG_IMMEDIATE = UInt32(0x001)


@always_inline
def _kevent(
    kq: c_int,
    changes: Int,
    nchanges: Int,
    events: Int,
    nevents: Int,
    timeout: Int,
    flags: UInt32 = 0,
) -> Int:
    """The one `kevent64` declaration: every call site must use the same C
    signature (external_call declares a module-wide symbol), so all pointers
    are passed as addresses (0 = NULL).

    Callers passing the address of a local must keep that local alive until
    after the call (`_ = local^`): converting a pointer to `Int` does not
    extend the pointee's lifetime, and Mojo ends it at its last use."""
    return Int(
        external_call["kevent64", c_int](
            kq, changes, c_int(nchanges), events, c_int(nevents), flags, timeout
        )
    )


comptime READABLE = 1
comptime WRITABLE = 2
comptime HANGUP = 4
comptime ERROR = 8


struct Poller(Movable):
    var kq: c_int
    var _events: ThinAllocation[KEvent]
    var _cap: Int
    var _n: Int
    var last_error: Int
    """errno of the last failed `wait` (0 if none)."""

    def __init__(out self, capacity: Int = 1024) raises:
        self.kq = external_call["kqueue", c_int]()
        if self.kq < 0:
            raise Error("kqueue() failed")
        self._cap = capacity
        self._events = alloc(Layout[KEvent](count=capacity)).into_thin()
        self._n = 0
        self.last_error = 0
        # User event used to interrupt a blocking wait (cross-thread wakeups).
        var ev = KEvent(WAKE_IDENT, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, 0)
        _ = self._apply(ev)

    def __deinit__(deinit self):
        _ = external_call["close", c_int](self.kq)
        dealloc(self._events^.unsafe_with_layout(Layout[KEvent](count=self._cap)))

    def _apply(self, ev: KEvent) -> Int:
        var change = ev
        var rc = _kevent(self.kq, Int(Pointer(to=change)), 1, 0, 0, 0)
        _ = change  # keep alive: the Int address does not extend its lifetime
        return rc

    def register(self, fd: Int, token: Int, want_write: Bool = True) -> Bool:
        """Watch `fd` for readability (and writability), edge-triggered.

        macOS rejects EVFILT_WRITE (EINVAL) on a socket that is neither
        connected nor connecting, e.g. a listening socket, so listeners
        register read interest only and `connect` registers after connect()
        has started."""
        var changes = Array[KEvent, 2](
            fill=KEvent(UInt64(fd), EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, UInt64(token))
        )
        changes[1] = KEvent(
            UInt64(fd), EVFILT_WRITE, EV_ADD | EV_CLEAR, 0, 0, UInt64(token)
        )
        var n = 2 if want_write else 1
        var rc = _kevent(self.kq, Int(changes.unsafe_ptr()), n, 0, 0, 0)
        _ = changes^  # keep alive past the call (see _apply)
        return rc == 0

    def deregister(self, fd: Int, had_write: Bool):
        """Stop watching `fd` without closing it (for fds shared between
        pollers, e.g. one listening socket accepted from by every worker)."""
        var changes = Array[KEvent, 2](
            fill=KEvent(UInt64(fd), EVFILT_READ, EV_DELETE, 0, 0, 0)
        )
        changes[1] = KEvent(UInt64(fd), EVFILT_WRITE, EV_DELETE, 0, 0, 0)
        var n = 2 if had_write else 1
        _ = _kevent(self.kq, Int(changes.unsafe_ptr()), n, 0, 0, 0)
        _ = changes^  # keep alive past the call (see _apply)

    def wake(self):
        """Interrupt a concurrent or upcoming `wait` (safe from any thread)."""
        var ev = KEvent(WAKE_IDENT, EVFILT_USER, 0, NOTE_TRIGGER, 0, 0)
        _ = self._apply(ev)

    def wait(mut self, timeout_ns: Int) -> Int:
        """Block up to `timeout_ns` (-1 = forever, 0 = poll). Returns the
        number of events available via `token`/`readiness`, or -1 when the
        poll itself failed (errno in `last_error`). EINTR counts as 0 events."""
        var ts = TimeSpec(
            Int64(timeout_ns // 1_000_000_000), Int64(timeout_ns % 1_000_000_000)
        )
        var ts_addr = 0 if timeout_ns <= 0 else Int(Pointer(to=ts))
        # A zero timespec is not a cheap poll: on macOS 27 an empty queue
        # still sleeps ~11 us (wall; ~0.8 us CPU). KEVENT_FLAG_IMMEDIATE
        # returns at once (~0.1 us) and still reports pending events.
        var flags = KEVENT_FLAG_IMMEDIATE if timeout_ns == 0 else UInt32(0)
        var n = _kevent(
            self.kq, 0, 0, Int(self._events.unsafe_ptr()), self._cap, ts_addr, flags
        )
        _ = ts  # keep the timespec alive across the call
        self._n = Int(n) if n > 0 else 0
        if n < 0:
            var e = errno()
            if e != EINTR:
                self.last_error = e
                return -1
        return self._n

    @always_inline
    def token(self, i: Int) -> Int:
        """Token of event `i`, or 0 for the internal wakeup event."""
        var ev = self._events.unsafe_ptr()[unsafe_offset=i]
        if ev.filter == EVFILT_USER:
            return 0
        return Int(ev.udata)

    @always_inline
    def readiness(self, i: Int) -> Int:
        var ev = self._events.unsafe_ptr()[unsafe_offset=i]
        var r = 0
        if ev.filter == EVFILT_READ:
            r |= READABLE
        elif ev.filter == EVFILT_WRITE:
            r |= WRITABLE
        if (ev.flags & EV_EOF) != 0:
            r |= HANGUP
        if (ev.flags & EV_ERROR) != 0:
            r |= ERROR
        return r
