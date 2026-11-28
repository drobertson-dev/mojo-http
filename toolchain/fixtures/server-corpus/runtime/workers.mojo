"""Scoped native workers with bounded POD messages and local coroutine ownership.

The group owns every mailbox and thread argument until all native threads join.
Each thread constructs, drives and closes its own executor. WorkerContext is a
scoped capability: it may be captured by jobs on that worker, but must not escape
the entry function's executor scope or be passed to another native thread.
Message contains plain integers only; transferring an address does not transfer
ownership of a Mojo value. Group methods never enter a foreign executor.
"""

from std.collections import List, Optional
from std.memory import OwnedPointer
from std.os import abort
from std.time import perf_counter_ns, sleep
from platform.threads import (
    NativeThread,
    VoidPtr,
    current_thread,
    thread_cpu_time_ns,
)
from platform.socket import EINTR
from runtime.coroutine_bridge import CoroutineControl, suspend
from runtime.executor import (
    Executor,
    Worker,
    TaskContext,
    WaitList,
    COMPLETE,
    RUNNING,
    TIMED_OUT,
)
from runtime.mailbox import Mailbox, MailboxHandle, Message, OK, EMPTY, CLOSED
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from runtime.storage import ErasedOwned

comptime RECEIVE_CANCELLED = -1
comptime RECEIVE_CLOSED = -2
comptime RECEIVE_TIMED_OUT = -3
comptime RECEIVE_WRONG_WORKER = -5
comptime RECEIVE_ALREADY_AWAITED = -7


struct WorkerReport(ImplicitlyCopyable):
    var value: Int
    var error: Int
    var cancelled: Bool
    var thread: UInt
    var executor_address: Int
    var resumes: Int
    var roots_reclaimed: Int
    var cpu_ns: Int
    var wall_ns: Int

    def __init__(out self):
        self.value = 0
        self.error = 0
        self.cancelled = False
        self.thread = 0
        self.executor_address = 0
        self.resumes = 0
        self.roots_reclaimed = 0
        self.cpu_ns = 0
        self.wall_ns = 0


struct _Slot(Movable):
    var id: Int
    var group: Int
    var mailbox: Mailbox
    var thread: NativeThread
    # Only this slot's thread writes the report. Parent reads after join.
    var report: WorkerReport

    def __init__(out self, id: Int, capacity: Int) raises:
        self.id = id
        self.group = 0
        self.mailbox = Mailbox(capacity)
        self.thread = NativeThread()
        self.report = WorkerReport()


struct _Group(Movable):
    var slots: List[OwnedPointer[_Slot]]
    var arg: Int
    var started: Int
    var joined: Bool

    def __init__(out self, count: Int, arg: Int, capacity: Int) raises:
        self.slots = List[OwnedPointer[_Slot]]()
        self.arg = arg
        self.started = 0
        self.joined = False
        for i in range(count):
            self.slots.append(OwnedPointer(_Slot(i, capacity)))


struct _Local:
    var group: Pointer[_Group, MutUntrackedOrigin]
    var worker: Pointer[Worker[Int], MutUntrackedOrigin]
    var id: Int
    var waiters: WaitList
    var drain_waiters: WaitList
    var drain_deadline: Int

    def __init__(
        out self,
        group: Pointer[_Group, MutUntrackedOrigin],
        worker: Pointer[Worker[Int], MutUntrackedOrigin],
        id: Int,
    ):
        self.group = group
        self.worker = worker
        self.id = id
        self.waiters = WaitList()
        self.drain_waiters = WaitList()
        self.drain_deadline = 0


struct WorkerContext(TrivialRegisterPassable):
    var _local: Pointer[_Local, MutUntrackedOrigin]

    def __init__(out self, local: Pointer[_Local, MutUntrackedOrigin]):
        self._local = local

    def id(self) -> Int:
        return self._local[].id

    def size(self) -> Int:
        return len(self._local[].group[].slots)

    def mailbox(self) -> MailboxHandle:
        return self._local[].group[].slots[self.id()][].mailbox.handle()

    def stopping(self) -> Bool:
        return self.mailbox().stopping()

    def drain_deadline(self) -> Int:
        return self.mailbox().control().drain_deadline

    def acknowledge_admission_closed(self):
        """Call after retiring every listener attachment owned by this worker.
        """
        self.mailbox().acknowledge_admission_closed()

    def wait_drain(self, task: TaskContext[Int]) -> DrainWait:
        return DrainWait(self, task)

    def send(self, target: Int, message: Message) -> Int:
        if target < 0 or target >= self.size():
            return CLOSED
        return (
            self._local[]
            .group[]
            .slots[target][]
            .mailbox.handle()
            .try_send(message)
        )

    @no_inline
    def receive(
        self,
        task: TaskContext[Int],
        deadline: Optional[Int] = None,
    ) -> Receive:
        return Receive(self, task, deadline)


comptime WorkerEntry = def(
    WorkerContext, Executor[Int], Int
) raises thin -> TaskHandle[Int]


@fieldwise_init
struct ReceiveResult(ImplicitlyCopyable):
    var message: Message
    var err: Int

    def ok(self) -> Bool:
        return self.err == 0


struct _ReceiveState:
    var context: WorkerContext
    var task: TaskContext[Int]
    var deadline: Optional[Int]
    var result: ReceiveResult
    var started: Bool
    var done: Bool
    var charged: Bool

    def __init__(
        out self,
        context: WorkerContext,
        task: TaskContext[Int],
        deadline: Optional[Int],
    ):
        self.context = context
        self.task = task
        self.deadline = deadline
        self.result = ReceiveResult(Message(), 0)
        self.started = False
        self.done = False
        self.charged = False

    @no_inline
    def begin(mut self) -> Bool:
        if self.started:
            return False
        self.started = True
        return True

    @no_inline
    def poll(mut self) -> Bool:
        if self.done:
            return False
        var worker = self.task.worker
        if worker != self.context._local[].worker or not worker[].valid(
            self.task.task
        ):
            self.result.err = RECEIVE_WRONG_WORKER
            self.done = True
            return False
        var record = worker[].record(self.task.task)
        if record[].state != RUNNING:
            self.result.err = RECEIVE_WRONG_WORKER
            self.done = True
            return False
        if record[].cancelled:
            self.result.err = RECEIVE_CANCELLED
            self.done = True
            return False
        if not self.charged:
            self.charged = True
            record[].budget -= 1
            if record[].budget <= 0:
                return True
        if self.deadline and self.deadline.value() <= worker[].now:
            self.result.err = RECEIVE_TIMED_OUT
            self.done = True
            return False
        var message = Message()
        var status = self.context.mailbox().try_recv(message)
        if status != EMPTY:
            self.result = ReceiveResult(
                message, 0 if status == OK else RECEIVE_CLOSED
            )
            self.done = True
            return False
        var token = worker[].begin_wait(self.task.task)
        worker[].link_wait(
            token,
            Pointer(to=self.context._local[].waiters).unsafe_origin_cast[
                MutUntrackedOrigin
            ](),
        )
        if self.deadline:
            record[].timer = worker[].timers.schedule(
                self.deadline.value(), token
            )
        return True

    @no_inline
    def control(self) -> Pointer[CoroutineControl, MutUntrackedOrigin]:
        return Pointer(
            to=self.task.worker[].record(self.task.task)[].control
        ).unsafe_origin_cast[MutUntrackedOrigin]()


struct Receive(Movable):
    var _owner: ErasedOwned

    def __init__(
        out self,
        context: WorkerContext,
        task: TaskContext[Int],
        deadline: Optional[Int],
    ):
        self._owner = ErasedOwned(_ReceiveState(context, task, deadline))

    @no_inline
    def _state(self) -> Pointer[_ReceiveState, MutUntrackedOrigin]:
        return self._owner.pointer.unsafe_bitcast[_ReceiveState]()

    @always_inline
    def __await__(self) -> ReceiveResult:
        var state = self._state()
        if not state[].begin():
            return ReceiveResult(Message(), RECEIVE_ALREADY_AWAITED)
        while state[].poll():
            suspend(state[].control())
        return state[].result


struct _DrainState:
    var context: WorkerContext
    var task: TaskContext[Int]
    var done: Bool

    def __init__(out self, context: WorkerContext, task: TaskContext[Int]):
        self.context = context
        self.task = task
        self.done = False

    def poll(mut self) -> Int:
        var worker = self.task.worker
        if (
            self.done
            or worker != self.context._local[].worker
            or not worker[].valid(self.task.task)
        ):
            return RECEIVE_WRONG_WORKER
        var rec = worker[].record(self.task.task)
        if rec[].state != RUNNING:
            return RECEIVE_WRONG_WORKER
        if rec[].cancelled:
            return RECEIVE_CANCELLED
        var deadline = self.context.drain_deadline()
        if deadline:
            return deadline
        var token = worker[].begin_wait(self.task.task)
        worker[].link_wait(
            token,
            Pointer(to=self.context._local[].drain_waiters).unsafe_origin_cast[
                MutUntrackedOrigin
            ](),
        )
        return 0


struct DrainWait(Movable):
    var _owner: ErasedOwned

    def __init__(out self, context: WorkerContext, task: TaskContext[Int]):
        self._owner = ErasedOwned(_DrainState(context, task))

    @always_inline
    def __await__(self) -> TaskOutcome[Int]:
        var state = self._owner.pointer.unsafe_bitcast[_DrainState]()
        var result = state[].poll()
        while result == 0:
            suspend(
                Pointer(
                    to=state[].task.worker[].record(state[].task.task)[].control
                ).unsafe_origin_cast[MutUntrackedOrigin]()
            )
            result = state[].poll()
        state[].done = True
        if result == RECEIVE_CANCELLED:
            return TaskOutcome[Int].cancelled()
        if result < 0:
            return TaskOutcome[Int].failed(result, "invalid drain wait")
        return TaskOutcome[Int].success(result)


@no_inline
def _apply_control(
    executor: Executor[Int],
    local: Pointer[_Local, MutUntrackedOrigin],
    box: MailboxHandle,
):
    var control = box.control()
    if control.drain_deadline != local[].drain_deadline:
        local[].drain_deadline = control.drain_deadline
        var waiters = Pointer(to=local[].drain_waiters).unsafe_origin_cast[
            MutUntrackedOrigin
        ]()
        while local[].worker[].wake_first(waiters):
            pass
    if control.stopping or (
        control.drain_deadline and perf_counter_ns() >= control.drain_deadline
    ):
        executor.request_stop()


@no_inline
def _notify_inbox(local: Pointer[_Local, MutUntrackedOrigin], limit: Int = 64):
    var box = local[].group[].slots[local[].id][].mailbox.handle()
    if not box.has_data_or_closed():
        return
    var waiters = Pointer(to=local[].waiters).unsafe_origin_cast[
        MutUntrackedOrigin
    ]()
    for _ in range(limit):
        if not local[].worker[].wake_first(waiters):
            break


@no_inline
def _drive(
    executor: Executor[Int],
    local: Pointer[_Local, MutUntrackedOrigin],
    root: TaskHandle[Int],
) -> Int:
    var worker = executor.worker
    var box = local[].group[].slots[local[].id][].mailbox.handle()
    var error = 0
    while worker[].active > 0:
        if not worker[].valid(root.id):
            # The entry gives the driver exclusive consumption of this root's
            # completion. A sibling that consumes it violates that contract,
            # but must not leave the remaining scope parked forever.
            error = -13
            executor.request_stop()
        _apply_control(executor, local, box)
        if (
            worker[].valid(root.id)
            and worker[].record(root.id)[].state == COMPLETE
        ):
            executor.request_stop()
        _notify_inbox(local)
        _ = executor.turn(perf_counter_ns())
        if executor.io_error() != 0:
            error = executor.io_error()
            executor.request_stop()
        # Check after the turn's nonblocking event poll. No event poll occurs
        # between this check and the sleep below: a later producer's user event
        # stays pending, even if it is sent immediately before polling begins.
        if not worker[].valid(root.id):
            error = -13
            executor.request_stop()
        _apply_control(executor, local, box)
        if (
            worker[].valid(root.id)
            and worker[].record(root.id)[].state == COMPLETE
        ):
            executor.request_stop()
        _notify_inbox(local)
        if worker[].active == 0:
            break
        if len(worker[].ready) > 0:
            continue
        if worker[].closing:
            abort("cancelled worker parked without observing cancellation")
        var deadline = worker[].timers.next_deadline()
        var timeout = max(
            0, deadline.value() - perf_counter_ns()
        ) if deadline else -1
        if local[].drain_deadline:
            var left = max(0, local[].drain_deadline - perf_counter_ns())
            timeout = left if timeout < 0 else min(timeout, left)
        worker[].io.value().polls += 1
        var count = worker[].io.value().poll(timeout)
        if count < 0:
            if -count == EINTR:
                continue
            error = -count
            worker[].io.value().last_error = error
            executor.request_stop()
            continue
        worker[].io.value().pending_count = count
    return error


def _thread_main[entry: WorkerEntry](argument: VoidPtr) abi("C") -> VoidPtr:
    var slot = argument.value().unsafe_bitcast[_Slot]()
    var group = Pointer[_Group, MutUntrackedOrigin](
        unsafe_from_address=slot[].group
    )
    var began = perf_counter_ns()
    var cpu = thread_cpu_time_ns()
    var executor = Executor[Int](real_time=True)
    var local_owner = OwnedPointer(_Local(group, executor.worker, slot[].id))
    var local = local_owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var box = slot[].mailbox.handle()
    var report = WorkerReport()
    report.thread = current_thread()
    report.executor_address = Int(executor.worker)
    try:
        executor.enable_io()
        var wake_error = box.publish_wake_fd(
            executor.worker[].io.value().poller.wake_fd()
        )
        if wake_error != 0:
            report.error = wake_error
        else:
            # Instantiate the entry on this native thread. No coroutine frame,
            # TaskContext, TcpStream or reference-counted buffer is transferred.
            var root = entry(WorkerContext(local), executor, group[].arg)
            if not root.belongs_to(
                executor.worker
            ) or not executor.worker[].valid(root.id):
                report.error = -10
            else:
                report.error = _drive(executor, local, root)
                var outcome = executor.take_result(root)
                if outcome.is_success():
                    report.value = outcome.take_value()
                elif outcome.kind == TaskOutcome[Int].CANCELLED:
                    report.cancelled = True
                elif report.error == 0:
                    report.error = (
                        outcome.error.code if outcome.error.code != 0 else -11
                    )
    except:
        # Exceptions cannot cross a pthread's C entry boundary. Scope cleanup
        # below also covers an entry throwing after it spawned some children.
        report.error = -12
    # Stop admission and retire the borrowed wake descriptor under its mutex
    # BEFORE executor.close destroys the poller. Senders can never wake a reused fd.
    _ = box.close()
    box.unpublish_wake_fd()
    executor.close()
    box.acknowledge_admission_closed()
    report.resumes = executor.worker[].resumes
    report.roots_reclaimed = executor.worker[].roots_reclaimed
    report.cpu_ns = max(0, thread_cpu_time_ns() - cpu)
    report.wall_ns = perf_counter_ns() - began
    slot[].report = report
    _ = local_owner^
    _ = executor^
    return VoidPtr()


struct InlineWorker(Movable):
    """One worker driven by an outer event loop on its creating thread.

    The group, local context and executor have stable, explicitly owned storage.
    drive() runs a bounded turn and never sleeps. The borrowed poll descriptor
    remains valid until close(); an outer driver must unregister it first.
    Entry callbacks and all tasks stay on this thread. No Python is involved.
    """

    var _group: OwnedPointer[_Group]
    var executor: Executor[Int]
    var _local: OwnedPointer[_Local]
    var _root: Optional[TaskHandle[Int]]
    var _thread: UInt
    var _closed: Bool
    var _error: Int

    def __init__(out self, arg: Int = 0) raises:
        self._group = OwnedPointer(_Group(1, arg, 64))
        self.executor = Executor[Int](real_time=True)
        self._local = OwnedPointer(
            _Local(self._group.ptr().unsafe_origin_cast[MutUntrackedOrigin](),
                   self.executor.worker, 0)
        )
        self._root = None
        self._thread = current_thread()
        self._closed = False
        self._error = 0
        self.executor.enable_io()

    @staticmethod
    def start[entry: WorkerEntry](arg: Int = 0) raises -> Self:
        var result = Self(arg)
        var root = entry(
            WorkerContext(result._local.ptr().unsafe_origin_cast[MutUntrackedOrigin]()),
            result.executor, arg,
        )
        if not root.belongs_to(result.executor.worker) or not root.valid():
            raise Error("inline entry returned a foreign or stale root")
        result._root = root
        return result^

    def _check_thread(self):
        if self._thread != current_thread():
            abort("inline worker used from a different thread")

    def poll_fd(self) -> Int:
        self._check_thread()
        return -1 if self._closed else self.executor.worker[].io.value().poller.get_descriptor()

    def drive(mut self, limit: Int = 64) -> Int:
        """Nanoseconds until next turn; -1 idle, -2 completed, 0 runnable."""
        self._check_thread()
        if self._closed:
            return -2
        var local = self._local.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var box = self._group[].slots[0][].mailbox.handle()
        _apply_control(self.executor, local, box)
        _notify_inbox(local)
        _ = self.executor.turn(perf_counter_ns(), max(1, limit))
        if self.executor.io_error():
            self._error = self.executor.io_error()
            self.executor.request_stop()
        if self._root:
            if not self._root.value().valid():
                self._error = -13
                self.executor.request_stop()
            elif self._root.value().complete():
                self.executor.request_stop()
        _apply_control(self.executor, local, box)
        var worker = self.executor.worker
        if not worker[].active:
            return -2
        if len(worker[].ready):
            return 0
        var next = worker[].timers.next_deadline()
        var delay = max(0, next.value() - perf_counter_ns()) if next else -1
        if local[].drain_deadline:
            var left = max(0, local[].drain_deadline - perf_counter_ns())
            delay = left if delay < 0 else min(delay, left)
        return delay

    def drain(self, deadline: Int):
        self._check_thread()
        if not self._closed:
            _ = self._group[].slots[0][].mailbox.handle().request_drain(deadline)

    def stop(self):
        self._check_thread()
        if not self._closed:
            self.executor.request_stop()

    def close(mut self) -> Int:
        self._check_thread()
        if self._closed:
            return self._error
        self.executor.request_stop()
        while self.executor.worker[].active:
            _ = self.drive()
            if self.executor.worker[].active and not len(self.executor.worker[].ready):
                abort("cancelled inline worker parked without observing cancellation")
        _ = self._group[].slots[0][].mailbox.handle().close()
        if self._root:
            var result = self.executor.take_result(self._root.value())
            if result.kind == TaskOutcome[Int].FAILED and not self._error:
                self._error = result.error.code
            self._root = None
        self.executor.close()
        self._closed = True
        return self._error

    def __deinit__(deinit self):
        _ = self.close()
        _ = self._local^
        _ = self.executor^
        _ = self._group^


struct WorkerGroup(Movable):
    var _owner: OwnedPointer[_Group]

    def __init__(out self, count: Int, arg: Int, capacity: Int) raises:
        self._owner = OwnedPointer(_Group(count, arg, capacity))

    @staticmethod
    def start[
        entry: WorkerEntry
    ](
        count: Int,
        arg: Int = 0,
        mailbox_capacity: Int = 64,
        *,
        _fail_after: Int = -1,
    ) raises -> Self:
        if count < 1 or count > 64 or mailbox_capacity < 1:
            raise Error(
                "worker count must be 1..64 and mailbox capacity positive"
            )
        var result = Self(count, arg, mailbox_capacity)
        var group = result._owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        # Complete the slot directory before launching any reader. It is never
        # resized while threads are alive; every pointee is individually stable.
        for i in range(count):
            group[].slots[i][].group = Int(group)
        for i in range(count):
            var slot = (
                group[].slots[i].ptr().unsafe_origin_cast[MutUntrackedOrigin]()
            )
            # Deterministic failure injection tests partial startup cleanup; it
            # never changes the system pthread wrapper's behavior.
            var error = 11 if i == _fail_after else slot[].thread.start(
                _thread_main[entry], VoidPtr(slot.unsafe_bitcast[NoneType]())
            )
            if error != 0:
                result.stop()
                _ = result.join()
                raise Error(String("worker thread creation failed: ", error))
            group[].started += 1
        return result^

    def size(self) -> Int:
        return len(self._owner[].slots)

    def send(self, target: Int, message: Message) -> Int:
        if target < 0 or target >= self.size():
            return CLOSED
        return self._owner[].slots[target][].mailbox.handle().try_send(message)

    def stop(self):
        """Thread-safe request; cancellation is performed by each owner thread.

        Caller must keep the group alive through the call. Concurrent join or
        destruction of the group object itself is not supported.
        """
        for i in range(self.size()):
            _ = self._owner[].slots[i][].mailbox.handle().request_stop()

    def drain(self, deadline: Int):
        """Request owner-thread drain, then cancel unfinished work at deadline.

        The deadline uses perf_counter_ns. Repeated calls can only shorten it;
        stop escalates immediately. Keep this group alive through the call.
        """
        for i in range(self.size()):
            _ = (
                self._owner[]
                .slots[i][]
                .mailbox.handle()
                .request_drain(deadline)
            )

    def admission_closed(self) -> Bool:
        """Every started worker has retired its listener attachments or exited.
        """
        for i in range(self._owner[].started):
            if (
                not self._owner[]
                .slots[i][]
                .mailbox.handle()
                .control()
                .admission_closed
            ):
                return False
        return True

    def has_closed_worker(self) -> Bool:
        """Controller observation through each mailbox's synchronized state.

        Closure means a worker exited or was asked to stop; reports still
        require join. It lets a signal-waiting controller notice early failure.
        """
        for i in range(self._owner[].started):
            if self._owner[].slots[i][].mailbox.handle().is_closed():
                return True
        return False

    def wait_admission_closed(self):
        """Controller wait; applications must explicitly acknowledge admission.

        Worker exit acknowledges automatically. Like join, this relies on
        cooperative progress and must never be called from one of these workers.
        """
        while not self.admission_closed():
            sleep(0.001)

    def join(self) -> Int:
        # The group owner is kept alive by self. Mutation is confined to this
        # controller thread's join bookkeeping and disjoint NativeThread fields.
        var group = Pointer[_Group, MutUntrackedOrigin](
            unsafe_from_address=Int(self._owner.ptr())
        )
        if not group[].joined:
            for i in range(group[].started):
                var slot = (
                    group[]
                    .slots[i]
                    .ptr()
                    .unsafe_origin_cast[MutUntrackedOrigin]()
                )
                if slot[].thread.join() != 0:
                    abort("cannot release worker storage after a failed join")
            group[].joined = True
        var failures = 0
        for i in range(group[].started):
            if group[].slots[i][].report.error != 0:
                failures += 1
        return failures

    def result(self, index: Int) -> WorkerReport:
        if (
            not self._owner[].joined
            or index < 0
            or index >= self._owner[].started
        ):
            abort("worker results require join and a started worker index")
        return self._owner[].slots[index][].report

    def __deinit__(deinit self):
        self.stop()
        _ = self.join()
        _ = self._owner^
