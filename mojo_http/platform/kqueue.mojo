"""kqueue backend (macOS/BSD): `KqueuePoller` (see `poller.mojo`).

Registration is edge-triggered (`EV_CLEAR`): an event is reported once per
state change, so the owner tracks readiness and only waits after an operation
actually returned EAGAIN. Cross-thread wakeups use an `EVFILT_USER` event,
reported with token 0.

All calls go through `kevent64`: a kqueue used with `kevent64` rejects the
plain `kevent` interface, and only `kevent64` offers KEVENT_FLAG_IMMEDIATE
(see `KqueuePoller.wait`).
"""

from std.ffi import external_call, c_int

from .readiness import READABLE, WRITABLE, HANGUP, ERROR, PollerBackend, EventBuffer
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
comptime KEVENT_FLAG_IMMEDIATE = UInt32(0x001)

comptime WAKE_IDENT = UInt64(0x6D6F6A6F)  # EVFILT_USER ident for wakeups

comptime KQ_EVENT_BYTES = 48
"""Size of one `struct kevent64_s` slot in the event buffer."""


struct KEvent(TrivialRegisterPassable):
    """`struct kevent64_s` (48 bytes)."""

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


def _apply(kq: c_int, ev: KEvent) -> Int:
    var change = ev
    var rc = _kevent(kq, Int(Pointer(to=change)), 1, 0, 0, 0)
    _ = change  # keep alive: the Int address does not extend its lifetime
    return rc


struct KqueuePoller(PollerBackend):
    """`PollerBackend` over kqueue (macOS/BSD)."""

    var fd: c_int
    var _events: EventBuffer
    var _cap: Int
    var _last_error: Int

    def __init__(out self, capacity: Int) raises:
        var kq = external_call["kqueue", c_int]()
        if kq < 0:
            raise Error(String("kqueue: errno ", errno()))
        _ = _apply(kq, KEvent(WAKE_IDENT, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, 0))
        self.fd = kq
        self._events = EventBuffer(capacity * KQ_EVENT_BYTES)
        self._cap = capacity
        self._last_error = 0

    def __deinit__(deinit self):
        if self.fd >= 0:
            _ = external_call["close", c_int](self.fd)

    def register(self, fd: Int, token: Int, want_write: Bool) -> Bool:
        """macOS rejects EVFILT_WRITE (EINVAL) on a socket that is neither
        connected nor connecting, e.g. a listening socket, so listeners
        register read interest only and `connect` registers after connect()
        has started."""
        var changes = Array[KEvent, 2](
            fill=KEvent(UInt64(fd), EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, UInt64(token))
        )
        changes[1] = KEvent(UInt64(fd), EVFILT_WRITE, EV_ADD | EV_CLEAR, 0, 0, UInt64(token))
        var n = 2 if want_write else 1
        var rc = _kevent(self.fd, Int(changes.unsafe_ptr()), n, 0, 0, 0)
        _ = changes^  # keep alive past the call (see _apply)
        return rc == 0

    def deregister(self, fd: Int, had_write: Bool):
        var changes = Array[KEvent, 2](fill=KEvent(UInt64(fd), EVFILT_READ, EV_DELETE, 0, 0, 0))
        changes[1] = KEvent(UInt64(fd), EVFILT_WRITE, EV_DELETE, 0, 0, 0)
        var n = 2 if had_write else 1
        _ = _kevent(self.fd, Int(changes.unsafe_ptr()), n, 0, 0, 0)
        _ = changes^  # keep alive past the call (see _apply)

    def capacity(self) -> Int:
        """The most events one `wait` returns."""
        return self._cap

    def native_fd(self) -> Int:
        return Int(self.fd)

    def wake(self):
        _ = _apply(self.fd, KEvent(WAKE_IDENT, EVFILT_USER, 0, NOTE_TRIGGER, 0, 0))

    def wait(mut self, timeout_ns: Int) -> Int:
        var ts = TimeSpec(Int64(timeout_ns // 1_000_000_000), Int64(timeout_ns % 1_000_000_000))
        var ts_addr = 0 if timeout_ns <= 0 else Int(Pointer(to=ts))
        # A zero timespec is not a cheap poll: on macOS 27 an empty queue
        # still sleeps ~11 us (wall; ~0.8 us CPU). KEVENT_FLAG_IMMEDIATE
        # returns at once (~0.1 us) and still reports pending events.
        var flags = KEVENT_FLAG_IMMEDIATE if timeout_ns == 0 else UInt32(0)
        var n = _kevent(self.fd, 0, 0, self._events.addr(), self._cap, ts_addr, flags)
        _ = ts  # keep the timespec alive across the call
        if n < 0:
            var e = errno()
            if e == EINTR:
                return 0
            self._last_error = e
            return -1
        return n

    def last_error(self) -> Int:
        return self._last_error

    @always_inline
    def token(self, i: Int) -> Int:
        var ev = _event(self._events.addr(), i)
        if ev.filter == EVFILT_USER:
            return 0
        return Int(ev.udata)

    @always_inline
    def readiness(self, i: Int) -> Int:
        var ev = _event(self._events.addr(), i)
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

    def descriptor(self) -> Int:
        return Int(self.fd)

    def release_descriptor(mut self) -> Int:
        var fd = Int(self.fd)
        self.fd = -1
        return fd


@always_inline
def _event(events: Int, i: Int) -> KEvent:
    return Pointer[KEvent, ImmUntrackedOrigin](
        unsafe_from_address=events + i * KQ_EVENT_BYTES
    )[]
