"""Worker-local nonblocking byte transport callbacks and retained state.

A callback borrows its byte address only for the call. It must copy any bytes
needed on a later call into its own retained state. It never suspends, holds a
Worker borrow, or retains the descriptor as an identity. The caller validates
the generational socket before each call and owns readiness registration.

Custom drivers allow one logical operation at a time. This also covers a read
waiting for writability or a write waiting for readability. A failed operation
poisons the driver; the stream closes its socket before releasing the lease.
An explicitly interrupted read (including an opted-in deadline) instead retains
buffered driver state so the owner can send a protocol close.
Plain TCP has no extra allocation or transport lease.
"""

from std.collections import Optional
from std.memory import OwnedPointer
from std.os import abort
from runtime.storage import ErasedOwned, RawPtr
from platform.socket import recv, send, shutdown, peek, EAGAIN, EINTR

comptime WANT_NONE = 0
comptime WANT_READ = 1
comptime WANT_WRITE = 2
comptime WANT_AGAIN = 3
"""Buffered protocol progress remains; retry within the cooperative budget."""
comptime TRANSPORT_READ = 0
comptime TRANSPORT_WRITE = 1
comptime TRANSPORT_OPEN = 4
comptime TRANSPORT_SHUTDOWN = 5
comptime PUMP_READ = 6
comptime PUMP_WRITE = 7
comptime PUMP_FLUSH = 8
comptime PUMP_SHUTDOWN = 9
comptime TRANSPORT_PEEK = 10
"""Non-consuming input probe: 1 means bytes, 0 EOF, otherwise WANT_*.

Opt-in drivers retain partial input and control output in their own state.
The probe never retains a caller buffer and may release its lease after each
bounded poll, including WANT_*. Ordinary transfers resume the same state.
"""


struct TransportStep(ImplicitlyCopyable):
    """One result: byte count, positive error, or a WANT_* state.

    A read count of zero is EOF; a positive-length write returning zero fails.
    Pending results carry no byte count. Successful write counts commit bytes
    and may be short; callbacks must not replay them on the next call.
    """

    var n: Int
    var err: Int
    var want: Int

    def __init__(out self, n: Int, err: Int, want: Int = WANT_NONE):
        self.n = n
        self.err = err
        self.want = want


comptime TransportPoll = def(RawPtr, Int, Int, Int, Int) thin -> TransportStep


struct _Driver:
    var refs: Int
    var leased: Bool
    var failed: Bool
    var state: ErasedOwned
    var poll: TransportPoll
    var pump_capable: Bool
    var peek_capable: Bool

    def __init__[
        State: Movable & Deinitable
    ](out self, var state: State, poll: TransportPoll, pump_capable: Bool,
      peek_capable: Bool):
        self.refs = 1
        self.leased = False
        self.failed = False
        self.state = ErasedOwned(state^)
        self.poll = poll
        self.pump_capable = pump_capable
        self.peek_capable = peek_capable


struct ByteTransport(ImplicitlyCopyable):
    var _driver: Optional[Pointer[_Driver, MutUntrackedOrigin]]

    def __init__(out self):
        self._driver = None

    def __init__[
        State: Movable & Deinitable
    ](
        out self,
        var state: State,
        poll: TransportPoll,
        pump_capable: Bool = False,
        peek_capable: Bool = False,
    ):
        var owner = OwnedPointer(_Driver(state^, poll, pump_capable, peek_capable))
        self._driver = owner^.unsafe_take_allocation().unsafe_leak()

    def __init__(out self, *, copy: Self):
        self._driver = copy._driver
        if self._driver:
            if self._driver.value()[].refs >= (1 << 62):
                abort("transport reference count exhausted")
            self._driver.value()[].refs += 1

    def __deinit__(deinit self):
        if self._driver:
            self._driver.value()[].refs -= 1
            if self._driver.value()[].refs == 0:
                if self._driver.value()[].leased:
                    abort("destroying leased transport")
                _ = OwnedPointer[_Driver](
                    unsafe_from_raw_pointer=self._driver.value()
                )

    def custom(self) -> Bool:
        return Bool(self._driver)

    def pump_capable(self) -> Bool:
        return not self._driver or self._driver.value()[].pump_capable

    def peek_capable(self) -> Bool:
        return not self._driver or self._driver.value()[].peek_capable

    def _acquire(self) -> Int:
        if self._driver:
            if self._driver.value()[].failed:
                return -2  # ERR_CLOSED; do not expose partially failed state.
            if self._driver.value()[].leased:
                return -9  # ERR_TRANSPORT_BUSY
            self._driver.value()[].leased = True
        return 0

    def _release(self, failed: Bool):
        if self._driver:
            self._driver.value()[].failed = (
                self._driver.value()[].failed or failed
            )
            self._driver.value()[].leased = False

    @always_inline
    def poll(
        self, fd: Int, mode: Int, address: Int, count: Int
    ) -> TransportStep:
        if self._driver:
            # Both allocations are retained by this handle throughout the call.
            var poll = self._driver.value()[].poll
            return poll(
                self._driver.value()[].state.pointer,
                fd,
                mode,
                address,
                count,
            )
        if mode == PUMP_SHUTDOWN:
            return TransportStep(0, shutdown(fd))
        if mode == TRANSPORT_PEEK:
            var n = peek(fd)
            if n >= 0:
                return TransportStep(n, 0)
            if -n == EINTR:
                return TransportStep(0, 0, WANT_AGAIN)
            return TransportStep(0, 0, WANT_READ) if -n == EAGAIN else TransportStep(0, -n)
        if mode in (
            TRANSPORT_OPEN,
            TRANSPORT_SHUTDOWN,
            PUMP_FLUSH,
        ):
            return TransportStep(0, 0)
        var writing = mode == TRANSPORT_WRITE or mode == PUMP_WRITE
        var n = send(fd, address, count) if writing else recv(
            fd, address, count
        )
        if n >= 0:
            return TransportStep(n, 0)
        if -n == EAGAIN:
            return TransportStep(0, 0, WANT_WRITE if writing else WANT_READ)
        return TransportStep(0, -n)
