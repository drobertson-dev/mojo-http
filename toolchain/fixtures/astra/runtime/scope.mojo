"""Owned worker-local child scopes with completion-driven waits.

ChildScope is a unique owner, not a detached-task handle. Join active children
before dropping it, preferably through run_scoped. Children must own captured
resources or borrow owners kept in the ScopedJob until cleanup has finished.
Task records borrow the stable CompletionGroup until their results are consumed;
awaitables retain its state independently so unawaited operations may safely
outlive the closed owner. All access stays on the executor's thread.
"""
from std.collections import Optional
from std.memory import OwnedPointer
from std.os import abort
from runtime.coroutine_bridge import CoroutineControl, suspend
from runtime.completion import CompletionGroup
from runtime.executor import (
    Executor,
    Worker,
    TaskJob,
    TaskContext,
    TaskHandle,
    retain_worker,
    release_worker,
    RUNNING,
    TIMED_OUT,
    CLOSED,
)
from runtime.outcome import TaskOutcome, RuntimeError
from runtime.scheduling import TaskId
from runtime.storage import ErasedOwned

comptime SCOPE_INVALID = 40
comptime SCOPE_TIMEOUT = 41
comptime SCOPE_CLOSED = 42
comptime _PENDING = -1
comptime _CANCELLED = -2
comptime _READY = 0
comptime _EMPTY = 1


struct ChildCompletion[T: Movable & Deinitable](Movable):
    var task: TaskHandle[Self.T]
    var tag: Int
    var result: TaskOutcome[Self.T]

    def __init__(
        out self,
        task: TaskHandle[Self.T],
        tag: Int,
        var result: TaskOutcome[Self.T],
    ):
        self.task = task
        self.tag = tag
        self.result = result^


struct _State[T: Movable & Deinitable]:
    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var group: CompletionGroup
    var references: Int
    var closed: Bool
    var cancelling: Bool

    def __init__(out self, worker: Pointer[Worker[Self.T], MutUntrackedOrigin]):
        self.worker = worker
        retain_worker(worker)
        self.group = CompletionGroup()
        self.references = 1
        self.closed = False
        self.cancelling = False

    def __deinit__(deinit self):
        if self.group.count or self.group.waiters.count:
            abort("cannot reclaim linked child scope state")
        release_worker(self.worker)


def _release[
    T: Movable & Deinitable
](state: Pointer[_State[T], MutUntrackedOrigin]):
    state[].references -= 1
    if state[].references == 0:
        _ = OwnedPointer[_State[T]](unsafe_from_raw_pointer=state)


struct _Reference[T: Movable & Deinitable](ImplicitlyCopyable):
    var pointer: Pointer[_State[Self.T], MutUntrackedOrigin]

    def __init__(
        out self, pointer: Pointer[_State[Self.T], MutUntrackedOrigin]
    ):
        self.pointer = pointer
        if pointer[].references >= (1 << 62):
            abort("child scope reference count exhausted")
        pointer[].references += 1

    def __init__(out self, *, copy: Self):
        self = Self(copy.pointer)

    def __deinit__(deinit self):
        _release(self.pointer)


def _cancel[
    T: Movable & Deinitable
](state: Pointer[_State[T], MutUntrackedOrigin]):
    if state[].cancelling or state[].closed or state[].worker[].closed:
        return
    state[].cancelling = True
    var id = state[].group.head
    while id.slot >= 0:
        var next = state[].worker[].record(id)[].group_next
        _ = state[].worker[].cancel(id)
        id = next


def _close[
    T: Movable & Deinitable
](state: Pointer[_State[T], MutUntrackedOrigin]):
    if state[].closed:
        return
    if state[].group.active:
        abort("child scope must join active children before being dropped")
    state[].closed = True
    # No mutable state/worker borrow spans owned-result destruction. Taking a
    # result unlinks it first; its destructor may affect other completed tasks.
    while state[].group.head.slot >= 0:
        _ = Worker[T].take_result(state[].worker, state[].group.head)
    var queue = Pointer(to=state[].group.waiters).unsafe_origin_cast[
        MutUntrackedOrigin
    ]()
    while state[].worker[].wake_first(queue, CLOSED):
        pass


struct ChildScope[T: Movable & Deinitable](Movable):
    var _state: Pointer[_State[Self.T], MutUntrackedOrigin]

    def __init__(out self, worker: Pointer[Worker[Self.T], MutUntrackedOrigin]):
        if worker[].closed:
            abort("child scope needs an open executor")
        var owner = OwnedPointer(_State(worker))
        self._state = owner^.unsafe_take_allocation().unsafe_leak()

    def __init__(out self, executor: Executor[Self.T]):
        self = Self(executor.worker)

    def __init__(out self, context: TaskContext[Self.T]):
        self = Self(context.worker)

    def __deinit__(deinit self):
        _close(self._state)
        _release(self._state)

    def pending(self) -> Int:
        return self._state[].group.count

    def active(self) -> Int:
        return self._state[].group.active

    def track(self, task: TaskHandle[Self.T], tag: Int = 0) -> Bool:
        var state = self._state
        if (
            state[].closed
            or state[].cancelling
            or not task.belongs_to(state[].worker)
        ):
            return False
        return (
            state[]
            .worker[]
            .attach_group(
                task.id,
                Pointer(to=state[].group).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
                tag,
            )
        )

    def spawn[
        J: TaskJob
    ](
        self,
        context: TaskContext[Self.T],
        var job: J,
        tag: Int = 0,
    ) -> TaskHandle[Self.T] where (J.Result == Self.T):
        if self._state[].closed or context.worker != self._state[].worker:
            abort("cannot spawn into a closed or foreign child scope")
        # Cooperative cancellation may arrive before the parent's first resume.
        # Decline new work while still allowing an empty scope to join normally.
        if self._state[].cancelling or context.is_cancelled():
            self.cancel()
            return TaskHandle[Self.T]()
        var task = context.spawn(job^)
        if not self.track(task, tag):
            abort("new child could not join its scope")
        return task

    def cancel(self):
        _cancel(self._state)

    def take_ready(self) -> Optional[ChildCompletion[Self.T]]:
        var state = self._state
        var id = state[].group.completed.head
        if state[].closed or id.slot < 0:
            return None
        var task = TaskHandle(state[].worker, id)
        var tag = state[].worker[].record(id)[].group_tag
        return ChildCompletion(
            task, tag, Worker[Self.T].take_result(state[].worker, id)
        )

    def wait(
        self,
        context: TaskContext[Self.T],
        deadline: Optional[Int] = None,
    ) -> CompletionWait[Self.T]:
        """Wait for a completed child or an empty scope; consumes no result."""
        return CompletionWait(_Reference(self._state), context, deadline, False)

    def cleanup_wait(
        self, context: TaskContext[Self.T]
    ) -> CompletionWait[Self.T]:
        """Finish cooperative cleanup despite cancellation of the parent.

        Parent cancellation requests cancellation of every remaining child.
        This shields only the completion wait, not arbitrary application work.
        """
        return CompletionWait(_Reference(self._state), context, None, True)

    __async def join_all(
        self,
        context: TaskContext[Self.T],
        cancel: Bool = False,
    ) -> TaskOutcome[Int]:
        """Consume remaining results and join all children before reporting errors.

        Unhandled child failures cancel siblings. Results consumed explicitly by
        take_ready belong to the caller and are not reported a second time.
        """
        if context.worker != self._state[].worker:
            return TaskOutcome[Int].failed(SCOPE_INVALID, "foreign scope join")
        if cancel:
            self.cancel()
        var completed = 0
        var failed = False
        var cancelled = False
        var first_error = RuntimeError()
        while self.pending():
            var ready = self.take_ready()
            if ready:
                var child = ready.take()
                completed += 1
                if child.result.kind == TaskOutcome[Self.T].FAILED:
                    if not failed:
                        first_error = child.result.error
                    failed = True
                    self.cancel()
                elif child.result.kind == TaskOutcome[Self.T].CANCELLED:
                    cancelled = True
                _ = child^
                if context.is_cancelled():
                    self.cancel()
                    if completed % context.worker[].operation_budget == 0:
                        _ = __await context.yield_now()
                else:
                    _ = __await context.checkpoint()
            else:
                var waited = __await self.cleanup_wait(context)
                if not waited.is_success():
                    return TaskOutcome[Int].failed(
                        waited.error.code, waited.error.message
                    )
        if failed:
            return TaskOutcome[Int].failed(
                first_error.code, first_error.message
            )
        if cancelled or context.is_cancelled():
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(completed)


struct _Wait[T: Movable & Deinitable]:
    var scope: _Reference[Self.T]
    var context: TaskContext[Self.T]
    var deadline: Optional[Int]
    var cleanup: Bool
    var started: Bool
    var finished: Bool
    var waiting: Bool

    def __init__(
        out self,
        scope: _Reference[Self.T],
        context: TaskContext[Self.T],
        deadline: Optional[Int],
        cleanup: Bool,
    ):
        self.scope = scope
        self.context = context
        self.deadline = deadline
        self.cleanup = cleanup
        self.started = False
        self.finished = False
        self.waiting = False

    @no_inline
    def poll(mut self) -> Int:
        if self.finished:
            return SCOPE_INVALID
        var state = self.scope.pointer
        var worker = self.context.worker
        if worker != state[].worker or not worker[].valid(self.context.task):
            return SCOPE_INVALID
        if worker[].closed or state[].closed:
            return SCOPE_CLOSED
        var rec = worker[].record(self.context.task)
        if rec[].state != RUNNING:
            return SCOPE_INVALID
        if rec[].cancelled:
            if not self.cleanup:
                return _CANCELLED
            _cancel(state)
        if self.waiting:
            self.waiting = False
            if rec[].wake_reason == TIMED_OUT:
                return SCOPE_TIMEOUT
        if self.deadline and self.deadline.value() <= worker[].now:
            return SCOPE_TIMEOUT
        if not self.started:
            self.started = True
            rec[].budget -= 1
            if rec[].budget <= 0:
                return _PENDING
        if state[].group.completed.head.slot >= 0:
            return _READY
        if state[].group.count == 0:
            return _EMPTY
        var token = worker[].begin_wait(self.context.task)
        worker[].link_wait(
            token,
            Pointer(to=state[].group.waiters).unsafe_origin_cast[
                MutUntrackedOrigin
            ](),
        )
        if self.deadline:
            rec[].timer = worker[].timers.schedule(self.deadline.value(), token)
        self.waiting = True
        return _PENDING

    def control(self) -> Pointer[CoroutineControl, MutUntrackedOrigin]:
        return Pointer(
            to=self.context.worker[].record(self.context.task)[].control
        ).unsafe_origin_cast[MutUntrackedOrigin]()


struct CompletionWait[T: Movable & Deinitable](Movable):
    var _owner: ErasedOwned

    def __init__(
        out self,
        scope: _Reference[Self.T],
        context: TaskContext[Self.T],
        deadline: Optional[Int],
        cleanup: Bool,
    ):
        self._owner = ErasedOwned(_Wait(scope, context, deadline, cleanup))

    @always_inline
    def __await__(self) -> TaskOutcome[Bool]:
        var state = self._owner.pointer.unsafe_bitcast[_Wait[Self.T]]()
        var code = state[].poll()
        while code == _PENDING:
            suspend(state[].control())
            code = state[].poll()
        state[].finished = True
        if code == _CANCELLED:
            return TaskOutcome[Bool].cancelled()
        if code == _READY or code == _EMPTY:
            return TaskOutcome[Bool].success(code == _READY)
        return TaskOutcome[Bool].failed(code, "child completion wait failed")


trait ScopedJob(Deinitable, Movable):
    comptime Result: Movable & Deinitable

    __async def run(
        mut self,
        context: TaskContext[Self.Result],
        children: ChildScope[Self.Result],
    ) -> TaskOutcome[Self.Result]:
        ...


__async def run_scoped[
    J: ScopedJob
](var job: J, context: TaskContext[J.Result],) -> TaskOutcome[J.Result]:
    """Keep the owned job alive until its children have completed and joined."""
    if context.is_cancelled():
        return TaskOutcome[J.Result].cancelled()
    var children = ChildScope(context)
    var result = __await job.run(context, children)
    var joined = __await children.join_all(
        context, cancel=not result.is_success()
    )
    _ = children^
    _ = job^
    if result.is_success() and not joined.is_success():
        if joined.kind == TaskOutcome[Int].CANCELLED:
            return TaskOutcome[J.Result].cancelled()
        return TaskOutcome[J.Result].failed(
            joined.error.code, joined.error.message
        )
    return result^
