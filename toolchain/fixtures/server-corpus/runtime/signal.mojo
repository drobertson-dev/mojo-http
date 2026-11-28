"""Retained worker-local notification with optional bidirectional I/O wait.

Snapshot the epoch before inspecting the condition, then wait on that epoch.
No other task runs between the epoch comparison and registration. All handles
stay on the worker's thread; this is not an atomic or cross-thread primitive.
"""
from std.collections import Optional
from std.memory import OwnedPointer
from std.os import abort
from runtime.coroutine_bridge import CoroutineControl, suspend
from runtime.executor import (
    Executor,
    Worker,
    TaskContext,
    WaitList,
    retain_worker,
    release_worker,
    RUNNING,
    NOTIFIED,
    TIMED_OUT,
    CLOSED,
)
from runtime.reactor import SourceId
from runtime.scheduling import WaitToken
from runtime.storage import ErasedOwned
from runtime.outcome import TaskOutcome

comptime SIGNAL_INVALID = 30
comptime SIGNAL_IO_ERROR = 31
comptime _PENDING = -1
comptime _CANCELLED = -2


struct _State[T: Movable & Deinitable]:
    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var references: Int
    var epoch: UInt64
    var closed: Bool
    var waiters: WaitList

    def __init__(out self, worker: Pointer[Worker[Self.T], MutUntrackedOrigin]):
        self.worker = worker
        self.references = 1
        self.epoch = 0
        self.closed = False
        self.waiters = WaitList()
        retain_worker(worker)

    def __deinit__(deinit self):
        if self.waiters.count:
            abort("cannot reclaim a signal with linked waiters")
        release_worker(self.worker)


struct WakeSignal[T: Movable & Deinitable](ImplicitlyCopyable):
    var _state: Pointer[_State[Self.T], MutUntrackedOrigin]

    def __init__(out self, worker: Pointer[Worker[Self.T], MutUntrackedOrigin]):
        if worker[].closing:
            abort("signal needs an open scope")
        var owner = OwnedPointer(_State(worker))
        self._state = owner^.unsafe_take_allocation().unsafe_leak()

    def __init__(out self, executor: Executor[Self.T]):
        self = Self(executor.worker)

    def __init__(out self, *, copy: Self):
        self._state = copy._state
        if self._state[].references >= (1 << 62):
            abort("signal reference count exhausted")
        self._state[].references += 1

    def __deinit__(deinit self):
        self._state[].references -= 1
        if self._state[].references == 0:
            _ = OwnedPointer[_State[Self.T]](
                unsafe_from_raw_pointer=self._state
            )

    def epoch(self) -> UInt64:
        return self._state[].epoch

    def waiting(self) -> Int:
        return self._state[].waiters.count

    @no_inline
    def notify(self):
        var state = self._state
        if state[].worker[].closed or state[].closed:
            return
        if state[].epoch == ~UInt64(0):
            abort("signal epoch exhausted")
        state[].epoch += 1
        var queue = Pointer(to=state[].waiters).unsafe_origin_cast[
            MutUntrackedOrigin
        ]()
        while state[].worker[].wake_first(queue):
            pass

    @no_inline
    def close(self):
        var state = self._state
        state[].closed = True
        if state[].worker[].closed:
            return
        var queue = Pointer(to=state[].waiters).unsafe_origin_cast[
            MutUntrackedOrigin
        ]()
        while state[].worker[].wake_first(queue, CLOSED):
            pass

    def wait(
        self,
        context: TaskContext[Self.T],
        observed: UInt64,
        deadline: Optional[Int] = None,
        source: SourceId = SourceId(),
        want_read: Bool = False,
        want_write: Bool = False,
    ) -> SignalWait[Self.T]:
        return SignalWait(
            self, context, observed, deadline, source, want_read, want_write
        )


struct _Wait[T: Movable & Deinitable]:
    # Both the list and worker remain address-stable until this operation dies.
    var signal: WakeSignal[Self.T]
    var context: TaskContext[Self.T]
    var observed: UInt64
    var deadline: Optional[Int]
    var source: SourceId
    var want_read: Bool
    var want_write: Bool
    var started: Bool

    def __init__(
        out self,
        signal: WakeSignal[Self.T],
        context: TaskContext[Self.T],
        observed: UInt64,
        deadline: Optional[Int],
        source: SourceId,
        want_read: Bool,
        want_write: Bool,
    ):
        self.signal = signal
        self.context = context
        self.observed = observed
        self.deadline = deadline
        self.source = source
        self.want_read = want_read
        self.want_write = want_write
        self.started = False

    @no_inline
    def start(mut self) -> Int:
        if self.started:
            return SIGNAL_INVALID
        self.started = True
        var state = self.signal._state
        var worker = self.context.worker
        if worker != state[].worker:
            return SIGNAL_INVALID
        if worker[].closed or state[].closed:
            return CLOSED
        if not worker[].valid(self.context.task):
            return SIGNAL_INVALID
        var rec = worker[].record(self.context.task)
        if rec[].state != RUNNING:
            return SIGNAL_INVALID
        if rec[].cancelled:
            return _CANCELLED
        if self.deadline and self.deadline.value() <= worker[].now:
            return TIMED_OUT
        if state[].epoch != self.observed:
            return NOTIFIED
        var token: WaitToken
        if self.want_read or self.want_write:
            var error = worker[].wait_io_any(
                self.context.task,
                self.source,
                self.want_read,
                self.want_write,
                self.deadline,
            )
            if error:
                return SIGNAL_IO_ERROR
            token = WaitToken(self.context.task, rec[].wait_generation)
        else:
            token = worker[].begin_wait(self.context.task)
            if self.deadline:
                rec[].timer = worker[].timers.schedule(
                    self.deadline.value(), token
                )
        worker[].link_wait(
            token,
            Pointer(to=state[].waiters).unsafe_origin_cast[
                MutUntrackedOrigin
            ](),
        )
        return _PENDING

    @no_inline
    def control(self) -> Pointer[CoroutineControl, MutUntrackedOrigin]:
        return Pointer(
            to=self.context.worker[].record(self.context.task)[].control
        ).unsafe_origin_cast[MutUntrackedOrigin]()

    @no_inline
    def finish(self) -> Int:
        var rec = self.context.worker[].record(self.context.task)
        if rec[].cancelled:
            return _CANCELLED
        if rec[].io_error:
            return SIGNAL_IO_ERROR
        return rec[].wake_reason


struct SignalWait[T: Movable & Deinitable](Movable):
    var _owner: ErasedOwned

    def __init__(
        out self,
        signal: WakeSignal[Self.T],
        context: TaskContext[Self.T],
        observed: UInt64,
        deadline: Optional[Int],
        source: SourceId,
        want_read: Bool,
        want_write: Bool,
    ):
        self._owner = ErasedOwned(
            _Wait(
                signal,
                context,
                observed,
                deadline,
                source,
                want_read,
                want_write,
            )
        )

    @no_inline
    def _state(self) -> Pointer[_Wait[Self.T], MutUntrackedOrigin]:
        return self._owner.pointer.unsafe_bitcast[_Wait[Self.T]]()

    @staticmethod
    @no_inline
    def _result(code: Int) -> TaskOutcome[Int]:
        if code == _CANCELLED:
            return TaskOutcome[Int].cancelled()
        if code >= SIGNAL_INVALID:
            return TaskOutcome[Int].failed(code, "invalid signal or I/O wait")
        return TaskOutcome[Int].success(code)

    @always_inline
    def __await__(self) -> TaskOutcome[Int]:
        var state = self._state()
        var code = state[].start()
        if code == _PENDING:
            suspend(state[].control())
            code = state[].finish()
        return Self._result(code)
