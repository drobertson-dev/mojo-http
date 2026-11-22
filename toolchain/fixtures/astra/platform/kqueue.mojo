"""Darwin readiness with opaque 64-bit registration identities.

The FFI layout and user-event mechanism draw on the user's parallel experiment,
mojo-http/mojo_http/platform/kqueue.mojo (inspected 26 September 2026). Unlike
that version, errors are never silently converted to an empty poll. FD filters
default to level triggering; the reactor may explicitly retain EV_CLEAR filters.

The runtime assigns unique/generational tickets and validates them after poll;
this layer never dereferences udata. A removed registration can still appear in
an already-returned batch. Adding the same fd/filter updates its ticket. The
owner removes level-triggered write interest when its outstanding wait ends.
Persistent EV_CLEAR filters instead remain until close; the reactor must not
reinterpret their source identities as per-wait tickets without a snapshot.
"""

from std.ffi import c_int, external_call
from std.memory import Layout, ThinAllocation, alloc, dealloc
from std.os import abort
from std.sys import CompilationTarget
from platform.events import (
    EVFILT_READ,
    EVFILT_WRITE,
    EVFILT_USER,
    EV_DELETE,
    EV_RECEIPT,
    EV_ERROR,
    EV_EOF,
    KEvent,
    TimeSpec,
    PollerBackend,
)
from platform.socket import (
    EBADF,
    ENOENT,
    EINVAL,
    close,
    errno,
    set_cloexec,
    valid_descriptor,
)

comptime EV_ADD = UInt16(0x0001)
comptime EV_ENABLE = UInt16(0x0004)
comptime EV_CLEAR = UInt16(0x0020)
comptime NOTE_TRIGGER = UInt32(0x01000000)
comptime WAKE_IDENT = UInt64(0x687474706D6F6A6F)


@always_inline
def _kevent(
    kq: Int, changes: Int, count: Int, events: Int, capacity: Int, timeout: Int
) -> Int:
    # One declaration per C symbol. Pointer words are integers consistently;
    # every caller retains its pointees beyond this synchronous external call.
    return Int(
        external_call["kevent", c_int](
            c_int(kq), changes, c_int(count), events, c_int(capacity), timeout
        )
    )


def wake_descriptor(descriptor: Int) -> Int:
    """Wake through a copied fd; its owner must keep it open through this call.
    """
    if not valid_descriptor(descriptor):
        return EBADF
    var change = KEvent(WAKE_IDENT, EVFILT_USER, 0, NOTE_TRIGGER, 0, 0)
    var rc = _kevent(descriptor, Int(Pointer(to=change)), 1, 0, 0, 0)
    var error = errno() if rc < 0 else 0
    _ = change
    return error


struct Poller(PollerBackend):
    var descriptor: Int
    var _events: ThinAllocation[KEvent]
    var _receipts: ThinAllocation[KEvent]
    var _capacity: Int
    var _count: Int

    def __init__(out self, capacity: Int = 256) raises:
        comptime assert CompilationTarget.is_macos(), "Darwin kqueue ABI only"
        if capacity < 1 or capacity > 0x7FFFFFFF:
            raise Error("kqueue event capacity must be in 1...Int32.MAX")
        var descriptor = Int(external_call["kqueue", c_int]())
        if descriptor < 0:
            raise Error(String("kqueue: errno ", errno()))
        var error = set_cloexec(descriptor)
        if error != 0:
            _ = close(descriptor)
            raise Error(String("kqueue CLOEXEC: errno ", error))
        var wake = KEvent(WAKE_IDENT, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, 0)
        var rc = _kevent(descriptor, Int(Pointer(to=wake)), 1, 0, 0, 0)
        error = errno() if rc < 0 else 0
        _ = wake
        if error != 0:
            _ = close(descriptor)
            raise Error(String("kqueue user-event registration: errno ", error))
        self.descriptor = descriptor
        self._events = alloc(Layout[KEvent](count=capacity)).into_thin()
        self._receipts = alloc(Layout[KEvent](count=64)).into_thin()
        self._capacity = capacity
        self._count = 0

    def __deinit__(deinit self):
        _ = close(self.descriptor)
        dealloc(self._receipts^.unsafe_with_layout(Layout[KEvent](count=64)))
        dealloc(
            self._events
            ^.unsafe_with_layout(Layout[KEvent](count=self._capacity))
        )

    def _apply(self, var change: KEvent) -> Int:
        var rc = _kevent(self.descriptor, Int(Pointer(to=change)), 1, 0, 0, 0)
        var error = errno() if rc < 0 else 0
        _ = change
        return error

    def add(
        mut self,
        fd: Int,
        token: UInt64,
        write: Bool = False,
        clear: Bool = False,
    ) -> Int:
        if not valid_descriptor(fd):
            return EBADF
        var filter = EVFILT_WRITE if write else EVFILT_READ
        return self._apply(
            KEvent(
                UInt64(fd),
                filter,
                EV_ADD | EV_ENABLE | (EV_CLEAR if clear else UInt16(0)),
                0,
                0,
                token,
            )
        )

    def remove(mut self, fd: Int, write: Bool = False) -> Int:
        if not valid_descriptor(fd):
            return EBADF
        var filter = EVFILT_WRITE if write else EVFILT_READ
        return self._apply(KEvent(UInt64(fd), filter, EV_DELETE, 0, 0, 0))

    def remove_batch(mut self, changes: Int, count: Int) -> Int:
        """Apply 1..64 EV_DELETE|EV_RECEIPT changes without consuming readiness.

        Caller owns the change array through this synchronous call. Receipts
        use separate storage, so an executor's copied event batch stays intact.
        As with individual removals, absent/closed filters are already removed.
        """
        if count < 1 or count > 64:
            return EINVAL
        # Kernel initializes exactly rc receipts; only read after rc == count.
        var rc = _kevent(
            self.descriptor,
            changes,
            count,
            Int(self._receipts.unsafe_ptr()),
            count,
            0,
        )
        var error = errno() if rc < 0 else 0
        if rc >= 0:
            if rc != count:
                error = 5  # Darwin EIO: never silently lose a receipt.
            else:
                for i in range(count):
                    var result = self._receipts.unsafe_ptr()[unsafe_offset=i]
                    if (result.flags & EV_ERROR) == 0:
                        error = 5
                    elif (
                        result.data != 0
                        and result.data != ENOENT
                        and result.data != EBADF
                    ):
                        error = Int(result.data)
        return error

    def wake(self) -> Int:
        """Trigger a coalescing wake. Descriptor must remain open through call.
        """
        return wake_descriptor(self.descriptor)

    def removal_call_count(self, count: Int) -> Int:
        return 1

    def forget_call_count(self, fd: Int) -> Int:
        return 0

    def wake_fd(self) -> Int:
        return self.descriptor

    def get_descriptor(self) -> Int:
        return self.descriptor

    def release_descriptor(mut self) -> Int:
        var descriptor = self.descriptor
        self.descriptor = -1
        return descriptor

    def forget(mut self, fd: Int) -> Int:
        # Caller is closing the descriptor, which removes its kernel filters.
        # This backend has no descriptor bookkeeping to release.
        return 0

    def wait(mut self, timeout_ns: Int) -> Int:
        """Return count or -errno. -1 blocks indefinitely; 0 polls immediately.

        EINTR remains visible; callers choose whether to retry using a fresh
        deadline. A failed wait invalidates the prior event batch.
        """
        self._count = 0
        if timeout_ns < -1:
            return -EINVAL
        # Darwin rejects very distant relative deadlines (EINVAL), including
        # Int.MAX used by an indefinitely serving application. A bounded OS
        # wait does not change the executor's absolute timer: it rechecks that
        # timer after waking. Preserve -1 as the genuinely infinite wait.
        var bounded = min(max(timeout_ns, 0), 86_400_000_000_000)
        var timeout = TimeSpec(
            Int64(bounded // 1_000_000_000),
            Int64(bounded % 1_000_000_000),
        )
        var address = 0 if timeout_ns == -1 else Int(Pointer(to=timeout))
        var count = _kevent(
            self.descriptor,
            0,
            0,
            Int(self._events.unsafe_ptr()),
            self._capacity,
            address,
        )
        var error = errno() if count < 0 else 0
        _ = timeout
        if error != 0:
            return -error
        self._count = count
        return count

    def event(self, i: Int) -> KEvent:
        if i < 0 or i >= self._count:
            abort("kqueue event index outside current batch")
        return self._events.unsafe_ptr()[unsafe_offset=i]

    def _set_ticket(mut self, i: Int, ticket: UInt64):
        # Reactor snapshots the wait identity immediately after poll, before
        # timers or tasks can replace it. Never touches kernel registrations.
        if i < 0 or i >= self._count:
            abort("kqueue event index outside current batch")
        self._events.unsafe_ptr()[unsafe_offset=i].udata = ticket
