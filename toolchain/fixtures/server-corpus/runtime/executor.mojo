"""A structured, worker-local cooperative executor. No coroutine migration."""

from std.collections import List, Optional
from std.memory import OwnedPointer
from std.os import abort
from std.time import perf_counter_ns, sleep
from runtime.coroutine_bridge import (
    CoroutineControl,
    NativeRoot,
    ResultSlot,
    resume,
    suspend,
)
from runtime.outcome import TaskOutcome
from runtime.scheduling import TaskId, WaitToken, TimerId, ReadyQueue, TimerHeap
from runtime.storage import ErasedOwned, StableOwned
from runtime.resources import ResourceRegistry
from runtime.completion import WaitList, CompletionGroup
from runtime.reactor import Reactor, SourceId
from platform.poller import EVFILT_USER, EV_ERROR
from platform.socket import EINTR

comptime READY = 1
comptime RUNNING = 2
comptime WAITING = 3
comptime COMPLETE = 4
comptime RECLAIMING = 5
comptime NOTIFIED = 0
comptime TIMED_OUT = 1
comptime CANCELLED = 2
comptime CLOSED = 3


struct TaskHandle[T: Movable & Deinitable](ImplicitlyCopyable):
    """Worker-bound access to a task result; execution remains scope-owned.

    Handles stay on the owner thread. Retaining the worker prevents its address
    being recycled while a stale handle exists. IDs remain compact internally.
    Dropping a handle does not detach execution, cancel it or discard its result.
    """

    var _worker: Optional[Pointer[Worker[Self.T], MutUntrackedOrigin]]
    var id: TaskId

    def __init__(out self):
        self._worker = None
        self.id = TaskId()

    def __init__(
        out self,
        worker: Pointer[Worker[Self.T], MutUntrackedOrigin],
        task: TaskId,
    ):
        """Internal binding; public spawn/current-handle methods supply the ID.
        """
        self._worker = worker
        self.id = task
        retain_worker(worker)

    def __init__(out self, *, copy: Self):
        self._worker = copy._worker
        self.id = copy.id
        if Bool(self._worker):
            retain_worker(self._worker.value())

    def __deinit__(deinit self):
        if Bool(self._worker):
            release_worker(self._worker.value())

    def belongs_to(
        self, worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    ) -> Bool:
        return Bool(self._worker) and self._worker.value() == worker

    def valid(self) -> Bool:
        return (
            Bool(self._worker)
            and not self._worker.value()[].closed
            and self._worker.value()[].valid(self.id)
        )

    def complete(self) -> Bool:
        return (
            self.valid()
            and self._worker.value()[].record(self.id)[].state == COMPLETE
        )

    def cancel(self) -> Bool:
        return self._worker.value()[].cancel(self.id) if Bool(
            self._worker
        ) else False

    def take_result(self) -> TaskOutcome[Self.T]:
        if not Bool(self._worker):
            return TaskOutcome[Self.T].failed(1, "empty task handle")
        return Worker[Self.T].take_result(self._worker.value(), self.id)

    def __eq__(self, other: Self) -> Bool:
        return self._worker == other._worker and self.id == other.id

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct WakeHandle[T: Movable & Deinitable](ImplicitlyCopyable):
    var task: TaskHandle[Self.T]
    var generation: UInt64

    def __init__(out self, task: TaskHandle[Self.T], generation: UInt64):
        self.task = task
        self.generation = generation

    def __eq__(self, other: Self) -> Bool:
        return self.task == other.task and self.generation == other.generation

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct TaskContext[T: Movable & Deinitable](ImplicitlyCopyable):
    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var task: TaskId

    def __init__(
        out self,
        worker: Pointer[Worker[Self.T], MutUntrackedOrigin],
        task: TaskId,
    ):
        self.worker = worker
        self.task = task
        retain_worker(worker)

    def __init__(out self, *, copy: Self):
        self.worker = copy.worker
        self.task = copy.task
        retain_worker(self.worker)

    def __deinit__(deinit self):
        release_worker(self.worker)

    def is_cancelled(self) -> Bool:
        if self.worker[].closed or not self.worker[].valid(self.task):
            return True
        return self.worker[].record(self.task)[].cancelled

    def yield_now(self) -> Yield[Self.T]:
        return Yield(self)

    def checkpoint(self) -> BudgetCheckpoint[Self.T]:
        return BudgetCheckpoint(self)

    def sleep_until(self, deadline: Int) -> Sleep[Self.T]:
        return Sleep(self, deadline)

    def park(self) -> Park[Self.T]:
        return Park(self)

    @no_inline
    def join(self, task: TaskHandle[Self.T]) -> Join[Self.T]:
        return Join(self, task)

    @no_inline
    def finish_join(self, task: TaskHandle[Self.T]) -> Join[Self.T]:
        """Join owned finalization without forwarding this task's cancellation.

        The caller must retain the child's borrowed owners until this finishes.
        This shields only the join; executor shutdown still cancels both tasks.
        No cancellation flag is cleared, and the child's actual result is kept.
        """
        return Join(self, task, True)

    def handle(self) -> TaskHandle[Self.T]:
        return TaskHandle(self.worker, self.task)

    @no_inline
    def spawn[
        J: TaskJob
    ](self, var job: J) -> TaskHandle[Self.T] where J.Result == Self.T:
        """Spawn a child in this executor's scope, on the current worker."""
        if (
            not self.worker[].valid(self.task)
            or self.worker[].record(self.task)[].state != RUNNING
        ):
            abort("child spawn requires a running task context")
        return TaskHandle(self.worker, Worker[Self.T].spawn(self.worker, job^))


trait TaskJob(Deinitable, Movable):
    comptime Result: Movable & Deinitable

    __async def run(
        mut self, context: TaskContext[Self.Result]
    ) -> TaskOutcome[Self.Result]:
        ...


struct TaskRecord[T: Movable & Deinitable]:
    var context: TaskContext[Self.T]
    var control: CoroutineControl
    var root: Optional[NativeRoot]
    var payload: Optional[ErasedOwned]
    var result: ResultSlot[TaskOutcome[Self.T]]
    var state: Int
    var cancelled: Bool
    var wait_generation: UInt64
    var timer: TimerId
    var wait_list: Optional[Pointer[WaitList, MutUntrackedOrigin]]
    var previous: TaskId
    var next: TaskId
    var joiners: WaitList
    var wake_reason: Int
    var budget: Int
    var io_ticket: UInt64
    var io_ticket_other: UInt64
    var io_source: SourceId
    var io_error: Int
    var group: Int
    var group_tag: Int
    var group_previous: TaskId
    var group_next: TaskId

    def __init__(out self, context: TaskContext[Self.T], budget: Int):
        self.context = context
        self.control = CoroutineControl()
        self.root = None
        self.payload = None
        self.result = ResultSlot[TaskOutcome[Self.T]]()
        self.state = READY
        self.cancelled = False
        self.wait_generation = 0
        self.timer = TimerId()
        self.wait_list = None
        self.previous = TaskId()
        self.next = TaskId()
        self.joiners = WaitList()
        self.wake_reason = NOTIFIED
        self.budget = budget
        self.io_ticket = 0
        self.io_ticket_other = 0
        self.io_source = SourceId()
        self.io_error = 0
        self.group = 0
        self.group_tag = 0
        self.group_previous = TaskId()
        self.group_next = TaskId()


struct _TaskSlot[T: Movable & Deinitable](Movable):
    var generation: UInt64
    var value: Optional[OwnedPointer[TaskRecord[Self.T]]]
    var next_free: Int

    def __init__(out self):
        self.generation = 1
        self.value = None
        self.next_free = -1


struct Worker[T: Movable & Deinitable]:
    # Methods which resume user code or destroy captured state take a raw
    # pointer explicitly. A `mut self` borrow would promise LLVM noalias while
    # that code legitimately reaches this worker through TaskContext.
    var slots: List[_TaskSlot[Self.T]]
    var free_slot: Int
    var ready: ReadyQueue
    var timers: TimerHeap
    var resources: ResourceRegistry
    var io: Optional[Reactor]
    var active: Int
    var now: Int
    var operation_budget: Int
    var real_time: Bool
    var running: Bool
    var entered: Bool
    var closing: Bool
    var closed: Bool
    var references: Int
    var resumes: Int
    var roots_reclaimed: Int
    var task_lookups: Int

    def __init__(out self, real_time: Bool, operation_budget: Int):
        if operation_budget < 1:
            abort("operation budget must be positive")
        self.slots = List[_TaskSlot[Self.T]]()
        self.free_slot = -1
        self.ready = ReadyQueue()
        self.timers = TimerHeap()
        self.resources = ResourceRegistry()
        self.io = None
        self.active = 0
        self.now = perf_counter_ns() if real_time else 0
        self.operation_budget = operation_budget
        self.real_time = real_time
        self.running = False
        self.entered = False
        self.closing = False
        self.closed = False
        self.references = 1
        self.resumes = 0
        self.roots_reclaimed = 0
        self.task_lookups = 0

    def valid(self, task: TaskId) -> Bool:
        return (
            task.slot >= 0
            and task.slot < len(self.slots)
            and self.slots[task.slot].generation == task.generation
            and Bool(self.slots[task.slot].value)
        )

    @no_inline
    def record(
        mut self, task: TaskId
    ) -> Pointer[TaskRecord[Self.T], MutUntrackedOrigin]:
        self.task_lookups += 1
        if not self.valid(task):
            abort("invalid task ID")
        return (
            self.slots[task.slot]
            .value.value()
            .ptr()
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )

    @no_inline
    def begin_wait(mut self, task: TaskId) -> WaitToken:
        var rec = self.record(task)
        if rec[].state != RUNNING:
            abort("only a running task may register a wait")
        if rec[].wait_generation == ~UInt64(0):
            abort("wait generation exhausted")
        rec[].wait_generation += 1
        rec[].state = WAITING
        rec[].wake_reason = NOTIFIED
        rec[].io_error = 0
        return WaitToken(task, rec[].wait_generation)

    @no_inline
    def link_wait(
        mut self, token: WaitToken, queue: Pointer[WaitList, MutUntrackedOrigin]
    ):
        var rec = self.record(token.task)
        if rec[].wait_list:
            abort("task already has a resource wait")
        rec[].wait_list = queue
        rec[].previous = queue[].tail
        rec[].next = TaskId()
        if queue[].tail.slot >= 0:
            self.record(queue[].tail)[].next = token.task
        else:
            queue[].head = token.task
        queue[].tail = token.task
        queue[].count += 1

    def unlink_wait(mut self, task: TaskId):
        var rec = self.record(task)
        if rec[].wait_list:
            var queue = rec[].wait_list.take()
            if rec[].previous.slot >= 0:
                self.record(rec[].previous)[].next = rec[].next
            else:
                queue[].head = rec[].next
            if rec[].next.slot >= 0:
                self.record(rec[].next)[].previous = rec[].previous
            else:
                queue[].tail = rec[].previous
            queue[].count -= 1
            rec[].previous = TaskId()
            rec[].next = TaskId()
        if rec[].timer.slot >= 0:
            _ = self.timers.cancel(rec[].timer)
            rec[].timer = TimerId()
        if rec[].io_ticket != 0:
            if self.io:
                self.io.value().disarm(rec[].io_source, rec[].io_ticket)
            rec[].io_ticket = 0
        if rec[].io_ticket_other != 0:
            if self.io:
                self.io.value().disarm(rec[].io_source, rec[].io_ticket_other)
            rec[].io_ticket_other = 0
        rec[].io_source = SourceId()

    @no_inline
    def wait_io(
        mut self,
        task: TaskId,
        source: SourceId,
        write: Bool,
        deadline: Optional[Int] = None,
    ) -> Int:
        if self.closed or not self.io or not self.io.value().valid(source):
            return -2
        if deadline and deadline.value() <= self.now:
            return -3
        var token = self.begin_wait(task)
        var ticket = UInt64(0)
        var error = self.io.value().arm(source, token, write, ticket, deadline)
        var rec = self.record(task)
        if error != 0:
            # Registration failed before suspension. Do not enqueue this task;
            # its caller is still running and will return the explicit error.
            rec[].state = RUNNING
            return error
        rec[].io_ticket = ticket
        rec[].io_source = source
        if deadline:
            rec[].timer = self.timers.schedule(deadline.value(), token)
        return 0

    @no_inline
    def wait_io_any(
        mut self,
        task: TaskId,
        source: SourceId,
        want_read: Bool,
        want_write: Bool,
        deadline: Optional[Int] = None,
    ) -> Int:
        """One wait identity for either direction; the first wake removes both.

        Call only after attempting each requested operation. If the second
        registration fails, remove the first without queuing the running task.
        """
        if not want_read and not want_write:
            return -4
        if self.closed or not self.io or not self.io.value().valid(source):
            return -2
        if deadline and deadline.value() <= self.now:
            return -3
        var token = self.begin_wait(task)
        var rec = self.record(task)
        var first = UInt64(0)
        var second = UInt64(0)
        var error = self.io.value().arm(
            source, token, not want_read, first, deadline
        )
        if error == 0 and want_read and want_write:
            error = self.io.value().arm(source, token, True, second, deadline)
        if error != 0:
            self.io.value().disarm(source, first)
            rec[].state = RUNNING
            return error
        rec[].io_ticket = first
        rec[].io_ticket_other = second
        rec[].io_source = source
        if deadline:
            rec[].timer = self.timers.schedule(deadline.value(), token)
        return 0

    @no_inline
    def close_io(mut self, source: SourceId) -> Int:
        if self.closed or not self.io:
            return -2
        if not self.io.value().valid(source):
            return -2
        var waiters = self.io.value().close_source(source)
        for token in waiters:
            _ = self.wake(token, CLOSED)
        return self.io.value().last_close_error

    @staticmethod
    @no_inline
    def dispatch_io(worker: Pointer[Self, MutUntrackedOrigin]):
        if not worker[].io or worker[].closing:
            return
        if worker[].io.value().pending_count == 0:
            worker[].io.value().polls += 1
            var count = worker[].io.value().poll(0)
            if count < 0:
                if -count != EINTR:
                    worker[].io.value().last_error = -count
                return
            worker[].io.value().pending_count = count
        var count = worker[].io.value().pending_count
        worker[].io.value().pending_count = 0
        worker[].io.value().begin_removals()
        for i in range(count):
            var event = worker[].io.value().poller.event(i)
            if event.filter == EVFILT_USER:
                continue
            worker[].io.value().events += 1
            var found = worker[].io.value().event_registration(event)
            if not found:
                continue
            var registration = found.take()
            var token = registration.token
            if not worker[].valid(token.task):
                worker[].io.value().disarm(registration.source, event.udata)
                continue
            var rec = worker[].record(token.task)
            if (
                rec[].state != WAITING
                or rec[].wait_generation != token.generation
                or rec[].io_source != registration.source
                or (
                    rec[].io_ticket != event.udata
                    and rec[].io_ticket_other != event.udata
                )
            ):
                worker[].io.value().disarm(registration.source, event.udata)
                continue
            if (event.flags & EV_ERROR) != 0:
                rec[].io_error = Int(event.data)
            # Timer batches are bounded. This event's timer may already be due
            # but not yet popped from the heap; it must still beat readiness.
            var reason = NOTIFIED
            if (
                registration.deadline
                and registration.deadline.value() <= worker[].now
            ):
                reason = TIMED_OUT
            # EOF is also readiness: recv must drain buffered bytes first.
            var woke = worker[].wake(token, reason)
            if woke and worker[].io.value().metrics_enabled:
                worker[].io.value().useful_wakes += 1
        # No callback, new wait, close, or poll can run before these are applied.
        worker[].io.value().end_removals()

    @no_inline
    def wake(mut self, token: WaitToken, reason: Int = NOTIFIED) -> Bool:
        if self.closed:
            return False
        if not self.valid(token.task):
            return False
        var rec = self.record(token.task)
        if rec[].state != WAITING or rec[].wait_generation != token.generation:
            return False
        self.unlink_wait(token.task)
        rec[].state = READY
        rec[].wake_reason = reason
        self.ready.enqueue(token.task)
        return True

    def wake_first(
        mut self,
        queue: Pointer[WaitList, MutUntrackedOrigin],
        reason: Int = NOTIFIED,
    ) -> Bool:
        if queue[].head.slot < 0:
            return False
        var task = queue[].head
        return self.wake(
            WaitToken(task, self.record(task)[].wait_generation), reason
        )

    def cancel(mut self, task: TaskId) -> Bool:
        if self.closed:
            return False
        if not self.valid(task):
            return False
        var rec = self.record(task)
        if rec[].state == COMPLETE or rec[].state == RECLAIMING:
            return False
        rec[].cancelled = True
        rec[].control.cancelled = True
        if rec[].state == WAITING:
            _ = self.wake(WaitToken(task, rec[].wait_generation), CANCELLED)
        return True

    def attach_group(
        mut self,
        task: TaskId,
        group: Pointer[CompletionGroup, MutUntrackedOrigin],
        tag: Int,
    ) -> Bool:
        if self.closed or not self.valid(task):
            return False
        var rec = self.record(task)
        if rec[].group:
            return False
        rec[].group = Int(group)
        rec[].group_tag = tag
        rec[].group_previous = group[].tail
        rec[].group_next = TaskId()
        if group[].tail.slot >= 0:
            self.record(group[].tail)[].group_next = task
        else:
            group[].head = task
        group[].tail = task
        group[].count += 1
        group[].active += 1
        if rec[].state == COMPLETE:
            self.complete_group(task)
        return True

    def complete_group(mut self, task: TaskId):
        var rec = self.record(task)
        if not rec[].group:
            return
        var group = Pointer[CompletionGroup, MutUntrackedOrigin](
            unsafe_from_address=rec[].group
        )
        group[].active -= 1
        # A completed task no longer has a wait, so its wait links can serve
        # the completion list without enlarging every record again.
        rec[].previous = group[].completed.tail
        rec[].next = TaskId()
        if group[].completed.tail.slot >= 0:
            self.record(group[].completed.tail)[].next = task
        else:
            group[].completed.head = task
        group[].completed.tail = task
        group[].completed.count += 1
        var waiters = Pointer(to=group[].waiters).unsafe_origin_cast[
            MutUntrackedOrigin
        ]()
        while self.wake_first(waiters):
            pass

    def detach_group(mut self, task: TaskId):
        var rec = self.record(task)
        if not rec[].group:
            return
        if rec[].state != COMPLETE:
            abort("cannot detach an active child")
        var group = Pointer[CompletionGroup, MutUntrackedOrigin](
            unsafe_from_address=rec[].group
        )
        if rec[].group_previous.slot >= 0:
            self.record(rec[].group_previous)[].group_next = rec[].group_next
        else:
            group[].head = rec[].group_next
        if rec[].group_next.slot >= 0:
            self.record(
                rec[].group_next
            )[].group_previous = rec[].group_previous
        else:
            group[].tail = rec[].group_previous
        if rec[].previous.slot >= 0:
            self.record(rec[].previous)[].next = rec[].next
        else:
            group[].completed.head = rec[].next
        if rec[].next.slot >= 0:
            self.record(rec[].next)[].previous = rec[].previous
        else:
            group[].completed.tail = rec[].previous
        group[].count -= 1
        group[].completed.count -= 1
        rec[].group = 0
        rec[].group_previous = TaskId()
        rec[].group_next = TaskId()
        rec[].previous = TaskId()
        rec[].next = TaskId()

    @no_inline
    @staticmethod
    def take_result(
        worker: Pointer[Self, MutUntrackedOrigin], task: TaskId
    ) -> TaskOutcome[Self.T]:
        if worker[].closed:
            return TaskOutcome[Self.T].failed(1, "scope is closed")
        if not worker[].valid(task):
            return TaskOutcome[Self.T].failed(1, "stale or already joined task")
        var rec = worker[].record(task)
        if rec[].state != COMPLETE:
            return TaskOutcome[Self.T].failed(2, "task has not completed")
        var result = rec[].result.take()
        Self.recycle(worker, task)
        return result^

    @staticmethod
    def recycle(worker: Pointer[Self, MutUntrackedOrigin], task: TaskId):
        var rec = worker[].record(task)
        if rec[].state != COMPLETE or rec[].joiners.count != 0:
            abort("cannot recycle a live task or a task with join waiters")
        if rec[].group:
            worker[].detach_group(task)
        worker[].slots[task.slot].value = None
        if worker[].slots[task.slot].generation != ~UInt64(0):
            worker[].slots[task.slot].generation += 1
            worker[].slots[task.slot].next_free = worker[].free_slot
            worker[].free_slot = task.slot

    @staticmethod
    @no_inline
    def spawn[
        J: TaskJob
    ](worker: Pointer[Self, MutUntrackedOrigin], var job: J) -> TaskId where (
        J.Result == Self.T
    ):
        if worker[].closing:
            abort("cannot spawn into a closing scope")
        var slot = worker[].free_slot
        if slot < 0:
            slot = len(worker[].slots)
            worker[].slots.append(_TaskSlot[Self.T]())
        else:
            worker[].free_slot = worker[].slots[slot].next_free
        var task = TaskId(slot, worker[].slots[slot].generation)
        worker[].slots[slot].value = OwnedPointer(
            TaskRecord[Self.T](
                TaskContext(worker, task), worker[].operation_budget
            )
        )
        var rec = worker[].record(task)
        rec[].payload = ErasedOwned(job^)
        var payload = rec[].payload.value().pointer.unsafe_bitcast[J]()
        var control = Pointer(to=rec[].control).unsafe_origin_cast[
            MutUntrackedOrigin
        ]()
        var context = rebind[
            Pointer[TaskContext[J.Result], MutUntrackedOrigin]
        ](Pointer(to=rec[].context).unsafe_origin_cast[MutUntrackedOrigin]())
        rec[].root = NativeRoot(
            payload[].run(context[]),
            control,
            rebind[Pointer[TaskOutcome[J.Result], MutUntrackedOrigin]](
                rec[].result.pointer()
            ),
        )
        worker[].active += 1
        worker[].ready.enqueue(task)
        return task

    @staticmethod
    def turn(
        worker: Pointer[Self, MutUntrackedOrigin], now: Int, limit: Int = 64
    ) -> Int:
        if worker[].entered:
            abort("executor entry is not reentrant")
        if now < worker[].now or limit < 1:
            abort("time must be monotonic and resume limit positive")
        worker[].now = now
        worker[].entered = True
        for _ in range(limit):
            var expired = worker[].timers.pop_due(now)
            if not expired:
                break
            _ = worker[].wake(expired.take(), TIMED_OUT)
        Self.dispatch_io(worker)
        var count = 0
        while count < limit:
            var entry = worker[].ready.dequeue()
            if not entry:
                break
            var task = entry.take()
            if not worker[].valid(task):
                continue
            var rec = worker[].record(task)
            if rec[].state != READY:
                continue
            rec[].state = RUNNING
            rec[].budget = worker[].operation_budget
            worker[].running = True
            resume(
                Pointer(to=rec[].control).unsafe_origin_cast[
                    MutUntrackedOrigin
                ]()
            )
            worker[].running = False
            worker[].resumes += 1
            count += 1
            if rec[].control.completed:
                rec[].result.initialized = True
                # Result consumption must not free this record from a frame
                # or job destructor while we are still reclaiming its owners.
                rec[].state = RECLAIMING
                # Resume has returned. Destroy root before its captured payload.
                rec[].root = None
                worker[].roots_reclaimed += 1
                rec[].payload = None
                rec[].state = COMPLETE
                worker[].active -= 1
                if rec[].group:
                    worker[].complete_group(task)
                var joiners = Pointer(to=rec[].joiners).unsafe_origin_cast[
                    MutUntrackedOrigin
                ]()
                while worker[].wake_first(joiners):
                    pass
            elif rec[].state == RUNNING:
                if not rec[].control.continuation:
                    abort("task suspended outside the native bridge")
                rec[].state = READY
                worker[].ready.enqueue(task)
            elif rec[].state != WAITING:
                abort("invalid state on suspension")
        worker[].entered = False
        return count

    @staticmethod
    def run(worker: Pointer[Self, MutUntrackedOrigin], limit: Int = 64) -> Bool:
        while worker[].active > 0:
            _ = Self.turn(
                worker,
                perf_counter_ns() if worker[].real_time else worker[].now,
                limit,
            )
            if worker[].io and worker[].io.value().last_error != 0:
                return False
            if worker[].active == 0:
                break
            if len(worker[].ready) > 0:
                continue
            var deadline = worker[].timers.next_deadline()
            if worker[].io and worker[].io.value().active_waits > 0:
                var timeout = -1
                if deadline:
                    timeout = max(0, deadline.value() - perf_counter_ns())
                worker[].io.value().polls += 1
                var count = worker[].io.value().poll(timeout)
                if count < 0:
                    if -count == EINTR:
                        continue
                    worker[].io.value().last_error = -count
                    return False
                # Apply events in the next turn, after due timers. The copied
                # batch retains its old tickets even if a timer disarms a fd.
                worker[].io.value().pending_count = count
                continue
            if not deadline:
                return worker[].active == 0
            if worker[].real_time:
                var delay = deadline.value() - perf_counter_ns()
                if delay > 0:
                    sleep(Float64(delay) / 1_000_000_000.0)
            else:
                worker[].now = max(worker[].now, deadline.value())
        return True

    @staticmethod
    def request_stop(worker: Pointer[Self, MutUntrackedOrigin]):
        """Owner-thread cancellation phase; completion values stay available."""
        if worker[].closing:
            return
        if worker[].entered:
            abort("cannot close a scope from its task or cleanup callback")
        worker[].closing = True
        # A full scan is confined to explicit scope shutdown, never a turn.
        for i in range(len(worker[].slots)):
            if worker[].slots[i].value:
                _ = worker[].cancel(TaskId(i, worker[].slots[i].generation))

    @staticmethod
    def shutdown(worker: Pointer[Self, MutUntrackedOrigin]):
        if worker[].closed:
            return
        if worker[].entered:
            abort("cannot close a scope from its task or cleanup callback")
        Self.request_stop(worker)
        while worker[].active > 0:
            _ = Self.turn(worker, worker[].now)
            if worker[].active > 0 and len(worker[].ready) == 0:
                abort(
                    "cancelled task parked again without observing cancellation"
                )
        worker[].closed = True
        # Detach every group before any result destructor can release a group
        # that also owns another completed result still in this directory.
        for i in range(len(worker[].slots)):
            if worker[].slots[i].value:
                worker[].detach_group(TaskId(i, worker[].slots[i].generation))
        worker[].slots.clear()
        ResourceRegistry.close(
            Pointer(to=worker[].resources).unsafe_origin_cast[
                MutUntrackedOrigin
            ]()
        )
        worker[].io = None


def retain_worker[
    T: Movable & Deinitable
](worker: Pointer[Worker[T], MutUntrackedOrigin]):
    if worker[].references >= (1 << 62):
        abort("worker reference count exhausted")
    worker[].references += 1


def release_worker[
    T: Movable & Deinitable
](worker: Pointer[Worker[T], MutUntrackedOrigin]):
    worker[].references -= 1
    if worker[].references == 0:
        _ = OwnedPointer[Worker[T]](unsafe_from_raw_pointer=worker)


struct Executor[T: Movable & Deinitable](Movable):
    """Owns task execution. Handles may survive close but cannot start new work.
    """

    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]

    def __init__(out self, real_time: Bool = False, operation_budget: Int = 32):
        var owner = OwnedPointer(Worker[Self.T](real_time, operation_budget))
        self.worker = owner^.unsafe_take_allocation().unsafe_leak()

    def __deinit__(deinit self):
        Worker[Self.T].shutdown(self.worker)
        release_worker(self.worker)

    def enable_io(self, persistent: Bool = False) raises:
        if self.worker[].closing:
            raise Error("cannot enable I/O on a closed scope")
        if not self.worker[].real_time:
            raise Error("I/O requires a real-time executor")
        if not self.worker[].io:
            self.worker[].io = Reactor()
        if persistent:
            self.worker[].io.value().use_persistent_filters()

    def io_error(self) -> Int:
        return self.worker[].io.value().last_error if self.worker[].io else 0

    @no_inline
    def spawn[
        J: TaskJob
    ](self, var job: J) -> TaskHandle[Self.T] where J.Result == Self.T:
        return TaskHandle(self.worker, Worker[Self.T].spawn(self.worker, job^))

    def turn(self, now: Int, limit: Int = 64) -> Int:
        return Worker[Self.T].turn(self.worker, now, limit)

    def run(self, limit: Int = 64) -> Bool:
        return Worker[Self.T].run(self.worker, limit)

    def cancel(self, task: TaskHandle[Self.T]) -> Bool:
        if not task.belongs_to(self.worker):
            return False
        return self.worker[].cancel(task.id)

    def wake(self, token: WakeHandle[Self.T]) -> Bool:
        if not token.task.belongs_to(self.worker):
            return False
        return self.worker[].wake(WaitToken(token.task.id, token.generation))

    def wait_token(
        self, task: TaskHandle[Self.T]
    ) -> Optional[WakeHandle[Self.T]]:
        if not task.belongs_to(self.worker) or not self.worker[].valid(task.id):
            return None
        var rec = self.worker[].record(task.id)
        if rec[].state != WAITING:
            return None
        return WakeHandle(task, rec[].wait_generation)

    def take_result(self, task: TaskHandle[Self.T]) -> TaskOutcome[Self.T]:
        if not task.belongs_to(self.worker):
            return TaskOutcome[Self.T].failed(
                4, "task belongs to another executor"
            )
        return Worker[Self.T].take_result(self.worker, task.id)

    def close(self):
        Worker[Self.T].shutdown(self.worker)

    def request_stop(self):
        """Cancel this scope on its owning thread without discarding results.

        Drive turns to completion and then close. WorkerGroup's cross-thread
        stop uses its synchronized mailbox; this method itself is not atomic.
        """
        Worker[Self.T].request_stop(self.worker)


struct Yield[T: Movable & Deinitable]:
    var context: TaskContext[Self.T]

    def __init__(out self, context: TaskContext[Self.T]):
        self.context = context

    @always_inline
    def __await__(self) -> Bool:
        var rec = self.context.worker[].record(self.context.task)
        suspend(
            Pointer(to=rec[].control).unsafe_origin_cast[MutUntrackedOrigin]()
        )
        return not rec[].cancelled


struct BudgetCheckpoint[T: Movable & Deinitable]:
    var context: TaskContext[Self.T]

    def __init__(out self, context: TaskContext[Self.T]):
        self.context = context

    @always_inline
    def __await__(self) -> Bool:
        var rec = self.context.worker[].record(self.context.task)
        if rec[].cancelled:
            return False
        rec[].budget -= 1
        if rec[].budget <= 0:
            suspend(
                Pointer(to=rec[].control).unsafe_origin_cast[
                    MutUntrackedOrigin
                ]()
            )
        return not rec[].cancelled


struct Park[T: Movable & Deinitable]:
    var context: TaskContext[Self.T]

    def __init__(out self, context: TaskContext[Self.T]):
        self.context = context

    @always_inline
    def __await__(self) -> Bool:
        var rec = self.context.worker[].record(self.context.task)
        if rec[].cancelled:
            return False
        _ = self.context.worker[].begin_wait(self.context.task)
        suspend(
            Pointer(to=rec[].control).unsafe_origin_cast[MutUntrackedOrigin]()
        )
        return not rec[].cancelled


struct Sleep[T: Movable & Deinitable]:
    var context: TaskContext[Self.T]
    var deadline: Int

    def __init__(out self, context: TaskContext[Self.T], deadline: Int):
        self.context = context
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Bool:
        var worker = self.context.worker
        var rec = worker[].record(self.context.task)
        if rec[].cancelled:
            return False
        if self.deadline <= worker[].now:
            return BudgetCheckpoint(self.context).__await__()
        var token = worker[].begin_wait(self.context.task)
        rec[].timer = worker[].timers.schedule(self.deadline, token)
        suspend(
            Pointer(to=rec[].control).unsafe_origin_cast[MutUntrackedOrigin]()
        )
        return not rec[].cancelled


struct _JoinState[T: Movable & Deinitable]:
    var context: TaskContext[Self.T]
    var target: TaskHandle[Self.T]
    var phase: Int
    var finishing: Bool

    def __init__(
        out self,
        context: TaskContext[Self.T],
        target: TaskHandle[Self.T],
        finishing: Bool = False,
    ):
        self.context = context
        self.target = target
        self.phase = 0
        self.finishing = finishing

    @no_inline
    def poll(mut self) -> Bool:
        if self.phase == 0:
            self.phase = 1
            if self.needs_budget_yield():
                return True
        if self.finishing:
            # Cancellation can wake a registered join before the child ends.
            # Recheck identity/completion and register a fresh wait each time.
            return self.needs_wait()
        if self.phase == 1:
            self.phase = 2
            return self.needs_wait()
        return False

    @no_inline
    def control(self) -> Pointer[CoroutineControl, MutUntrackedOrigin]:
        return Pointer(
            to=self.context.worker[].record(self.context.task)[].control
        ).unsafe_origin_cast[MutUntrackedOrigin]()

    @no_inline
    def needs_budget_yield(self) -> Bool:
        var rec = self.context.worker[].record(self.context.task)
        rec[].budget -= 1
        return not rec[].cancelled and rec[].budget <= 0

    @no_inline
    def needs_wait(self) -> Bool:
        var worker = self.context.worker
        if (
            (
                worker[].record(self.context.task)[].cancelled
                and not self.finishing
            )
            or not self.target.belongs_to(worker)
            or self.target.id == self.context.task
        ):
            return False
        if (
            worker[].valid(self.target.id)
            and worker[].record(self.target.id)[].state != COMPLETE
        ):
            var token = worker[].begin_wait(self.context.task)
            var target = worker[].record(self.target.id)
            worker[].link_wait(
                token,
                Pointer(to=target[].joiners).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )
            return True
        return False

    @staticmethod
    @no_inline
    def finish(state: Pointer[Self, MutUntrackedOrigin]) -> TaskOutcome[Self.T]:
        var worker = state[].context.worker
        if (
            worker[].record(state[].context.task)[].cancelled
            and not state[].finishing
        ):
            return TaskOutcome[Self.T].cancelled()
        if not state[].target.belongs_to(worker):
            return TaskOutcome[Self.T].failed(
                4, "task belongs to another executor"
            )
        if state[].target.id == state[].context.task:
            return TaskOutcome[Self.T].failed(3, "a task cannot join itself")
        return Worker[Self.T].take_result(worker, state[].target.id)


struct Join[T: Movable & Deinitable](Movable):
    # Own the polling state across suspension; only the heterogeneous task
    # payloads in Worker need type-erased ownership.
    var _owner: StableOwned[_JoinState[Self.T]]

    def __init__(
        out self,
        context: TaskContext[Self.T],
        target: TaskHandle[Self.T],
        finishing: Bool = False,
    ):
        self._owner = StableOwned(_JoinState(context, target, finishing))

    @no_inline
    def _state(self) -> Pointer[_JoinState[Self.T], MutUntrackedOrigin]:
        # The borrowed await receiver retains this worker-local mutable state.
        return self._owner.pointer

    @always_inline
    def __await__(self) -> TaskOutcome[Self.T]:
        var state = self._state()
        while state[].poll():
            suspend(state[].control())
        return _JoinState[Self.T].finish(state)
