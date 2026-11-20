"""Bounded multi-producer/multi-consumer channel for tasks on one executor.

`Channel[T]` is a trivially copyable handle (spawned tasks can take it by
value) to heap state owned by whoever calls `free()`. Lifetime is explicit:
close it when producers are done, free it when nobody uses it any more.

Both directions are "__await readiness, then transfer synchronously":

    if (__await ch.reserve()).ok():   # room for one value
        ch.push(v^)
    if (__await ch.ready()).ok():     # at least one value buffered
        var v = ch.pop()

With one executor per thread nothing can run between the __await returning and
the synchronous call, so the transfer cannot fail. This shape is forced by
Mojo 1.1.0 and 1.2.0: awaitables that carry a generic value across their suspension,
or return one wrapped in an `Optional`, do not lower (crashers c05, c06).

Receivers and senders park on waiter queues with their wait token; a woken
task re-checks the buffer, so a stale or lost race only costs a retry. A
receive can carry a deadline: the same token is registered with the timer
heap, and whichever source fires first wins (the other one is then stale).
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import abort

from ._coro import suspend_into
from .executor import ExecPtr, current_executor, exec_at, _cont_slot
from .queue import IntRing
from .task import (
    Status,
    WaitToken,
    rec_at,
    WAKE_CANCEL,
    WAKE_NOTIFY,
    WAKE_TIMER,
)


struct _ChanState[T: Movable & Deinitable](Movable):
    var buf: ThinAllocation[Self.T]
    var cap: Int
    var head: Int
    var len: Int
    var closed: Bool
    var recv_waiters: IntRing  # (rec, gen, seq) triples
    var send_waiters: IntRing
    var executor: Int
    var sent: Int
    var received: Int

    def __init__(out self, capacity: Int, executor: Int):
        self.buf = alloc(Layout[Self.T](count=capacity)).into_thin()
        self.cap = capacity
        self.head = 0
        self.len = 0
        self.closed = False
        self.recv_waiters = IntRing(16)
        self.send_waiters = IntRing(16)
        self.executor = executor
        self.sent = 0
        self.received = 0

    @always_inline
    def push(mut self, var v: Self.T):
        var idx = (self.head + self.len) % self.cap
        self.buf.unsafe_ptr().unsafe_offset(idx).unsafe_write(v^)
        self.len += 1
        self.sent += 1

    @always_inline
    def pop(mut self) -> Self.T:
        var v = self.buf.unsafe_ptr().unsafe_offset(self.head).unsafe_take_pointee()
        self.head = (self.head + 1) % self.cap
        self.len -= 1
        self.received += 1
        return v^

    def drop_buffered(mut self):
        while self.len > 0:
            _ = self.pop()

    def __deinit__(deinit self):
        var p = self.buf.unsafe_ptr()
        var i = 0
        while i < self.len:
            p.unsafe_offset((self.head + i) % self.cap).unsafe_deinit_pointee()
            i += 1
        dealloc(self.buf^.unsafe_with_layout(Layout[Self.T](count=self.cap)))


@always_inline
def _pop_token(mut q: IntRing) -> WaitToken:
    var rec = q.pop()
    var gen = q.pop()
    var seq = q.pop()
    return WaitToken(rec, gen, seq)


def _park_token(mut q: IntRing, tok: WaitToken):
    q.push(tok.rec)
    q.push(tok.gen)
    q.push(tok.seq)


@no_inline
def _drop_stale(mut q: IntRing):
    """Take out the entries of waits that are over: one that ended at its
    deadline or by cancellation was not taken out by a wake. The waiters
    still waiting keep their order."""
    var n = len(q) // 3
    for _ in range(n):
        var tok = _pop_token(q)
        if tok.is_current():
            _park_token(q, tok)


def _wake_one(mut q: IntRing, ex: ExecPtr) -> Bool:
    """Wake the first still-current waiter; drop stale ones on the way."""
    while len(q) >= 3:
        var tok = _pop_token(q)
        if ex[].wake(tok, WAKE_NOTIFY):
            return True
    return False


def _abort_if_waiting(mut q: IntRing):
    """Waiter entries may be stale; only a still-current one is an error."""
    while len(q) >= 3:
        var tok = _pop_token(q)
        if tok.is_current():
            abort("mojo_http: Channel.free() with a task still waiting on it")


def _wake_all(mut q: IntRing, ex: ExecPtr):
    while len(q) >= 3:
        var tok = _pop_token(q)
        _ = ex[].wake(tok, WAKE_NOTIFY)


struct Channel[T: Movable & Deinitable](TrivialRegisterPassable):
    """Handle to a bounded channel. Copy freely; `free()` exactly once."""

    var _state: Int

    def __init__(out self, *, _state: Int):
        self._state = _state

    @staticmethod
    def create(capacity: Int) -> Self:
        """Create a channel on the executor running on this thread."""
        return Self.create_on(current_executor(), capacity)

    @staticmethod
    def create_on(ex: ExecPtr, capacity: Int) -> Self:
        if capacity < 1:
            abort("mojo_http: channel capacity must be >= 1")
        var a = alloc(Layout[_ChanState[Self.T]].single())
        a.unsafe_ptr().unsafe_write(_ChanState[Self.T](capacity, Int(ex)))
        return Self(_state=Int(a^.unsafe_leak()))

    @always_inline
    def _st(self) -> Pointer[_ChanState[Self.T], MutUntrackedOrigin]:
        return Pointer[_ChanState[Self.T], MutUntrackedOrigin](
            unsafe_from_address=self._state
        )

    def free(self):
        """Destroy the channel and any buffered values. No task may be waiting
        on it or use the handle afterwards."""
        var st = self._st()
        _abort_if_waiting(st[].recv_waiters)
        _abort_if_waiting(st[].send_waiters)
        st.unsafe_deinit_pointee()
        st.unsafe_free()

    def close(self):
        """No more sends. Receivers drain what is buffered, then see CLOSED."""
        var st = self._st()
        if st[].closed:
            return
        st[].closed = True
        var ex = exec_at(st[].executor)
        _wake_all(st[].recv_waiters, ex)
        _wake_all(st[].send_waiters, ex)

    def is_closed(self) -> Bool:
        return self._st()[].closed

    def __len__(self) -> Int:
        return self._st()[].len

    def try_send(self, var v: Self.T) -> Bool:
        var st = self._st()
        if st[].closed or st[].len == st[].cap:
            return False
        st[].push(v^)
        _ = _wake_one(st[].recv_waiters, exec_at(st[].executor))
        return True

    def pop(self) -> Self.T:
        """Take the oldest value after a successful `ready`. Aborts if empty.
        """
        var st = self._st()
        if st[].len == 0:
            abort("mojo_http: Channel.pop on an empty channel")
        var v = st[].pop()
        _ = _wake_one(st[].send_waiters, exec_at(st[].executor))
        return v^

    def reserve(self) -> Reserve[Self.T]:
        """Awaitable: wait for room for one value. On OK, a `push` with no
        `__await` in between is guaranteed to succeed:

            if (__await ch.reserve()).ok():
                ch.push(v^)

        (Mojo 1.1.0 and 1.2.0 cannot lower an awaitable that carries the value across
        its suspension point, so there is no one-step `send`.)
        """
        return Reserve[Self.T](self._state)

    def push(self, var v: Self.T):
        """Append after a successful `reserve`. Aborts if full or closed."""
        var st = self._st()
        if st[].closed or st[].len == st[].cap:
            abort("mojo_http: Channel.push without a reserved slot")
        st[].push(v^)
        _ = _wake_one(st[].recv_waiters, exec_at(st[].executor))

    def ready(self) -> Ready[Self.T]:
        """Awaitable: wait until a value is buffered. OK means `pop()` will
        succeed; CLOSED means closed and drained; CANCELLED if cancelled."""
        return Ready[Self.T](self._state, -1)

    def ready_until(self, deadline_ns: Int) -> Ready[Self.T]:
        """Like `ready`, but gives up with TIMED_OUT at `deadline_ns`."""
        return Ready[Self.T](self._state, deadline_ns)


@always_inline
def _wait_for_item[T: Movable & Deinitable](state: Int, deadline: Int) -> Status:
    """Suspend until the channel has an item, is closed, the deadline passes
    or the task is cancelled. Items take priority over closure/timeouts."""
    var st = Pointer[_ChanState[T], MutUntrackedOrigin](unsafe_from_address=state)
    var ex = exec_at(st[].executor)
    while True:
        if st[].len > 0:
            return Status.OK
        if st[].closed:
            return Status.CLOSED
        var cur = ex[].current
        if rec_at(cur)[].cancel_requested:
            return Status.CANCELLED
        if deadline >= 0 and deadline <= ex[].now():
            return Status.TIMED_OUT
        var tok = ex[].begin_wait()
        _park_token(st[].recv_waiters, tok)
        if deadline >= 0:
            ex[].arm_timer(deadline, tok)
        suspend_into(_cont_slot(cur))
        if rec_at(cur)[].wake_reason != WAKE_NOTIFY:
            _drop_stale(st[].recv_waiters)  # woken by the clock or a cancellation: this wait's entry is still there
        if rec_at(cur)[].wake_reason == WAKE_CANCEL and st[].len == 0:
            return Status.CANCELLED


@always_inline
def _wait_for_space[T: Movable & Deinitable](state: Int) -> Status:
    # Shape matters on Mojo 1.1.0 and 1.2.0: every exit is inside the loop. A loop with a
    # suspension followed by a conditional `return` fails to lower ("operand
    # does not dominate this use"); see tests/envelope.
    var st = Pointer[_ChanState[T], MutUntrackedOrigin](unsafe_from_address=state)
    var ex = exec_at(st[].executor)
    while True:
        if st[].closed:
            return Status.CLOSED
        if st[].len < st[].cap:
            return Status.OK
        var cur = ex[].current
        if rec_at(cur)[].cancel_requested:
            return Status.CANCELLED
        var tok = ex[].begin_wait()
        _park_token(st[].send_waiters, tok)
        suspend_into(_cont_slot(cur))
        if rec_at(cur)[].wake_reason == WAKE_CANCEL:
            _drop_stale(st[].send_waiters)
            return Status.CANCELLED


@always_inline
def _yield_if_over_budget(ex: ExecPtr):
    """Immediate completions still count against the task's budget, so a
    task that always finds data ready cannot starve the others."""
    if ex[].consume_budget():
        var cur = ex[].current
        ex[].requeue_current()
        suspend_into(_cont_slot(cur))


struct Ready[T: Movable & Deinitable]:
    """Awaitable: wait until the channel has a value (or closes/times out)."""

    var state: Int
    var deadline: Int

    def __init__(out self, state: Int, deadline: Int):
        self.state = state
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Status:
        # Canonical awaitable shape (docs/ASYNC-ENVELOPE.md): budget yield first, then
        # the wait loop with all exits inside it.
        var st = Pointer[_ChanState[Self.T], MutUntrackedOrigin](
            unsafe_from_address=self.state
        )
        _yield_if_over_budget(exec_at(st[].executor))
        return _wait_for_item[Self.T](self.state, self.deadline)


struct Reserve[T: Movable & Deinitable]:
    """Awaitable: wait until the channel can take one more value."""

    var state: Int

    def __init__(out self, state: Int):
        self.state = state

    @always_inline
    def __await__(self) -> Status:
        var st = Pointer[_ChanState[Self.T], MutUntrackedOrigin](
            unsafe_from_address=self.state
        )
        _yield_if_over_budget(exec_at(st[].executor))
        return _wait_for_space[Self.T](self.state)
