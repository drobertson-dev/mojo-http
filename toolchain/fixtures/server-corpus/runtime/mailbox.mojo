"""Bounded cross-thread POD FIFO, with a scoped owner and native mutex.

Only Message's four integers cross the thread boundary. The queue never owns a
Mojo reference-counted value and performs no per-message allocation. If a message
transfers a descriptor, its protocol must define ownership: rejected sends leave
it with the sender; accepted queued descriptors must be received or explicitly
drained/closed by that protocol, including shutdown.

Handles are borrowed capabilities. Keep the Mailbox owner alive explicitly until
all sending/receiving threads have joined. Close stops admission and permits the
queue to drain; it does not establish that all users have stopped accessing it.
"""

from std.memory import Layout, OwnedPointer, ThinAllocation, alloc, dealloc
from std.os import abort
from platform.threads import Mutex, MutexHandle
from platform.poller import wake_descriptor
from platform.socket import EBUSY, EBADF, valid_descriptor

comptime OK = 0
comptime FULL = 1
comptime EMPTY = 2
comptime CLOSED = 3


@fieldwise_init
struct WorkerControl(TrivialRegisterPassable):
    var stopping: Bool
    var drain_deadline: Int
    var admission_closed: Bool


struct Message(TrivialRegisterPassable):
    var kind: Int
    var a: Int
    var b: Int
    var c: Int

    def __init__(out self, kind: Int = 0, a: Int = 0, b: Int = 0, c: Int = 0):
        self.kind = kind
        self.a = a
        self.b = b
        self.c = c


struct _MailboxState:
    var mutex: Mutex
    var messages: ThinAllocation[Message]
    var capacity: Int
    var head: Int
    var count: Int
    var closed: Bool
    var stopping: Bool
    var drain_deadline: Int
    var admission_closed: Bool
    var wake_fd: Int
    var wake_error: Int

    def __init__(out self, capacity: Int) raises:
        if capacity < 1 or capacity > ((1 << 63) - 1) // 32:
            raise Error("mailbox capacity is outside allocation bounds")
        self.mutex = Mutex()
        self.messages = alloc(Layout[Message](length=capacity)).into_thin()
        self.capacity = capacity
        self.head = 0
        self.count = 0
        self.closed = False
        self.stopping = False
        self.drain_deadline = 0
        self.admission_closed = False
        self.wake_fd = -1
        self.wake_error = 0

    def __deinit__(deinit self):
        # POD values need no destruction. This is not permission to discard
        # resources represented by integers: their message protocol owns that.
        dealloc(
            self.messages
            ^.unsafe_with_layout(Layout[Message](length=self.capacity))
        )


def _checked_lock(mutex: MutexHandle):
    var error = mutex.lock()
    if error != 0:
        abort(String("mailbox mutex lock: ", error))


def _checked_unlock(mutex: MutexHandle):
    var error = mutex.unlock()
    if error != 0:
        abort(String("mailbox mutex unlock: ", error))


@no_inline
def _wake_locked(state: Pointer[_MailboxState, MutUntrackedOrigin]) -> Int:
    var error = 0
    if state[].wake_fd >= 0:
        error = wake_descriptor(state[].wake_fd)
        if error != 0:
            state[].wake_error = error
    return error


@fieldwise_init
struct MailboxHandle(TrivialRegisterPassable):
    var _state: Pointer[_MailboxState, MutUntrackedOrigin]

    @no_inline
    def try_send(self, message: Message) -> Int:
        """Admission status only; accepted data stays accepted on wake error.

        The mutex may briefly block on another operation, but queue capacity
        never waits. last_wake_error reports any failed notification separately.
        """
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        var status = OK
        if state[].closed:
            status = CLOSED
        elif state[].count == state[].capacity:
            status = FULL
        else:
            var index = (state[].head + state[].count) % state[].capacity
            state[].messages.unsafe_ptr()[unsafe_offset=index] = message
            state[].count += 1
            _ = _wake_locked(state)
        _checked_unlock(mutex)
        return status

    @no_inline
    def try_recv(self, mut message: Message) -> Int:
        """Leave output unchanged on EMPTY/CLOSED; drain before reporting CLOSED."""
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        var status = OK
        if state[].count == 0:
            status = CLOSED if state[].closed else EMPTY
        else:
            message = state[].messages.unsafe_ptr()[unsafe_offset=state[].head]
            state[].head = (state[].head + 1) % state[].capacity
            state[].count -= 1
        _checked_unlock(mutex)
        return status

    @no_inline
    def close(self) -> Int:
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        state[].closed = True
        var error = _wake_locked(state)
        _checked_unlock(mutex)
        return error

    @no_inline
    def request_stop(self) -> Int:
        """Out-of-band stop cannot be blocked by a full queue."""
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        state[].stopping = True
        state[].closed = True
        var error = _wake_locked(state)
        _checked_unlock(mutex)
        return error

    @no_inline
    def request_drain(self, deadline: Int) -> Int:
        """One absolute monotonic deadline; subsequent requests only shorten it.

        This sideband survives a full message queue. It does not cancel tasks or
        close the inbox; the owner decides when application admission has ended.
        """
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        var bounded = max(1, deadline)
        if state[].drain_deadline == 0 or bounded < state[].drain_deadline:
            state[].drain_deadline = bounded
        var error = _wake_locked(state)
        _checked_unlock(mutex)
        return error

    @no_inline
    def control(self) -> WorkerControl:
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        var result = WorkerControl(
            state[].stopping, state[].drain_deadline, state[].admission_closed
        )
        _checked_unlock(mutex)
        return result

    @no_inline
    def acknowledge_admission_closed(self):
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        state[].admission_closed = True
        _checked_unlock(mutex)

    @no_inline
    def publish_wake_fd(self, fd: Int) -> Int:
        """Owner keeps this wake descriptor open until unpublish returns.

        Publication and notification hold the same lock. Unpublish therefore
        waits for prior senders to finish notifying before the fd can close.
        """
        if not valid_descriptor(fd):
            return EBADF
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        var error = 0
        if state[].wake_fd >= 0:
            error = EBUSY
        else:
            state[].wake_fd = fd
            if state[].count != 0 or state[].closed or state[].drain_deadline:
                error = _wake_locked(state)
        _checked_unlock(mutex)
        return error

    @no_inline
    def unpublish_wake_fd(self):
        var state = self._state
        var mutex = state[].mutex.handle()
        _checked_lock(mutex)
        state[].wake_fd = -1
        _checked_unlock(mutex)

    @no_inline
    def count(self) -> Int:
        var mutex = self._state[].mutex.handle()
        _checked_lock(mutex)
        var result = self._state[].count
        _checked_unlock(mutex)
        return result

    @no_inline
    def capacity(self) -> Int:
        # Immutable after construction and before publishing any handle.
        return self._state[].capacity

    @no_inline
    def is_closed(self) -> Bool:
        var mutex = self._state[].mutex.handle()
        _checked_lock(mutex)
        var result = self._state[].closed
        _checked_unlock(mutex)
        return result

    @no_inline
    def stopping(self) -> Bool:
        var mutex = self._state[].mutex.handle()
        _checked_lock(mutex)
        var result = self._state[].stopping
        _checked_unlock(mutex)
        return result

    @no_inline
    def has_data_or_closed(self) -> Bool:
        var mutex = self._state[].mutex.handle()
        _checked_lock(mutex)
        var result = self._state[].count != 0 or self._state[].closed
        _checked_unlock(mutex)
        return result

    @no_inline
    def last_wake_error(self) -> Int:
        var mutex = self._state[].mutex.handle()
        _checked_lock(mutex)
        var result = self._state[].wake_error
        _checked_unlock(mutex)
        return result


struct Mailbox(Movable):
    var _owner: OwnedPointer[_MailboxState]

    def __init__(out self, capacity: Int) raises:
        self._owner = OwnedPointer(_MailboxState(capacity))

    def handle(self) -> MailboxHandle:
        # Pointee mutation is synchronized, while this owner remains unchanged.
        # The scoped lifetime obligation is independent of this raw capability.
        return MailboxHandle(
            Pointer[_MailboxState, MutUntrackedOrigin](
                unsafe_from_address=Int(self._owner.ptr())
            )
        )
