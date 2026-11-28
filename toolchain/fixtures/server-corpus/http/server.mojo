"""Worker-owned HTTP service; its root owns every connection through drain.

Parent configuration and report arrays are POD and remain allocated until join.
Each report element has one writer. WorkerState is never shared across threads;
connection handles retain their own storage and become invalid before it dies.
"""

from std.memory import OwnedPointer
from std.os import abort
from std.time import perf_counter_ns
from runtime.executor import Executor, Worker, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.scope import ChildScope
from runtime.executor import TaskHandle
from runtime.workers import WorkerContext
from net.shared_listener import WorkerListener
from net.tcp import TcpStream, ERR_TIMED_OUT, ERR_CLOSED
from net.stream import ByteStream
from http.connection import Handler, Connection, Settings, WorkerState


struct ServiceReport(TrivialRegisterPassable):
    var accepted: Int
    var requests: Int
    var active: Int
    var bytes_read: Int
    var bytes_written: Int
    var parser_bytes: Int
    var project_allocations: Int
    var read_attempts: Int
    var write_attempts: Int
    var accept_attempts: Int
    var registration_adds: Int
    var registration_deletes: Int
    var operation_records: Int
    var polls: Int
    var events: Int
    var registration_calls: Int
    var useful_wakes: Int
    var removal_batch_1: Int
    var removal_batch_2_4: Int
    var removal_batch_5_16: Int
    var removal_batch_17_64: Int

    def __init__(
        out self,
        accepted: Int = 0,
        requests: Int = 0,
        active: Int = 0,
        bytes_read: Int = 0,
        bytes_written: Int = 0,
        parser_bytes: Int = 0,
        project_allocations: Int = 0,
        read_attempts: Int = 0,
        write_attempts: Int = 0,
        accept_attempts: Int = 0,
        registration_adds: Int = 0,
        registration_deletes: Int = 0,
        operation_records: Int = 0,
        polls: Int = 0,
        events: Int = 0,
    ):
        self.accepted = accepted
        self.requests = requests
        self.active = active
        self.bytes_read = bytes_read
        self.bytes_written = bytes_written
        self.parser_bytes = parser_bytes
        self.project_allocations = project_allocations
        self.read_attempts = read_attempts
        self.write_attempts = write_attempts
        self.accept_attempts = accept_attempts
        self.registration_adds = registration_adds
        self.registration_deletes = registration_deletes
        self.operation_records = operation_records
        self.polls = polls
        self.events = events
        self.registration_calls = 0
        self.useful_wakes = 0
        self.removal_batch_1 = 0
        self.removal_batch_2_4 = 0
        self.removal_batch_5_16 = 0
        self.removal_batch_17_64 = 0


@fieldwise_init
struct ServiceConfig(TrivialRegisterPassable):
    var listener_fds: Int
    var report_slots: Int
    var per_worker: Bool
    var capacity: Int
    var metrics: Bool
    var admission_deadline: Int
    var drain_deadline: Int
    var head_ns: Int
    var body_ns: Int
    var write_ns: Int
    var idle_ns: Int

    def settings(self) -> Settings:
        return Settings(
            self.admission_deadline,
            self.drain_deadline,
            self.head_ns,
            self.body_ns,
            self.write_ns,
            self.idle_ns,
        )


trait ConnectionFactory(Deinitable, ImplicitlyCopyable):
    def spawn[
        handler: Handler
    ](
        self,
        socket: TcpStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
        context: TaskContext[Int],
    ) -> TaskHandle[Int]:
        ...


@fieldwise_init
struct Http1Factory(ConnectionFactory):
    def spawn[
        handler: Handler
    ](
        self,
        socket: TcpStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
        context: TaskContext[Int],
    ) -> TaskHandle[Int]:
        return context.spawn(
            Connection[handler](ByteStream(socket), worker, settings)
        )


struct _DrainWatcher(TaskJob):
    comptime Result = Int
    var worker: WorkerContext
    var listener: WorkerListener[Int]
    # The Service owns this storage until the watcher and all connection jobs
    # have joined. The pointer never crosses workers or outlives that scope.
    var storage: Pointer[WorkerState, MutUntrackedOrigin]

    def __init__(
        out self,
        worker: WorkerContext,
        listener: WorkerListener[Int],
        storage: Pointer[WorkerState, MutUntrackedOrigin],
    ):
        self.worker = worker
        self.listener = listener
        self.storage = storage

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var drained = __await self.worker.wait_drain(context)
        if not drained.is_success():
            return TaskOutcome[Int].cancelled()
        _ = self.listener.close()
        self.worker.acknowledge_admission_closed()
        WorkerState.begin_drain(self.storage, drained.take_value())
        return TaskOutcome[Int].success(0)


struct Service[handler: Handler, Factory: ConnectionFactory = Http1Factory](
    TaskJob
):
    comptime Result = Int
    var worker: WorkerContext
    var listener: WorkerListener[Int]
    var config: ServiceConfig
    var factory: Self.Factory
    var report: Pointer[ServiceReport, MutUntrackedOrigin]
    var storage: OwnedPointer[WorkerState]
    var children: ChildScope[Int]
    var failed: Int
    var cancelling: Bool

    def __init__(
        out self,
        worker: WorkerContext,
        listener: WorkerListener[Int],
        config: ServiceConfig,
        factory: Self.Factory,
    ):
        self.factory = factory
        self.worker = worker
        self.listener = listener
        self.config = config
        self.report = Pointer[ServiceReport, MutUntrackedOrigin](
            unsafe_from_address=config.report_slots
        ).unsafe_offset(worker.id())
        self.storage = OwnedPointer(WorkerState())
        self.children = ChildScope(listener.stream.worker)
        self.failed = 0
        self.cancelling = False
        self.storage[].allocations += 1  # stable child-scope state

    @no_inline
    def reap(mut self):
        while True:
            var ready = self.children.take_ready()
            if not ready:
                break
            var child = ready.take()
            if child.result.kind == TaskOutcome[Int].FAILED and not self.failed:
                self.failed = child.result.error.code

    @no_inline
    def admitted(self, context: TaskContext[Int]) -> Bool:
        var control = self.worker.mailbox().control()
        return (
            not context.is_cancelled()
            and not control.stopping
            and not control.drain_deadline
            and perf_counter_ns() < self.config.admission_deadline
        )

    @no_inline
    def accepted(
        mut self,
        var outcome: TaskOutcome[TcpStream[Int]],
        context: TaskContext[Int],
    ) -> Bool:
        if not outcome.is_success():
            if (
                outcome.kind != TaskOutcome[TcpStream[Int]].CANCELLED
                and outcome.error.code != ERR_TIMED_OUT
                and not (
                    outcome.error.code == ERR_CLOSED
                    and self.worker.drain_deadline()
                )
            ):
                self.failed = outcome.error.code
            return False
        var stream = outcome.take_value()
        if not self.admitted(context):
            _ = stream.close()
            return False
        self.storage[].accepted += 1
        self.storage[].active += 1
        var task = self.factory.spawn[Self.handler](
            stream,
            Pointer[WorkerState, MutUntrackedOrigin](
                unsafe_from_address=Int(self.storage.ptr())
            ),
            self.config.settings(),
            context,
        )
        if not self.children.track(task):
            abort("connection could not join its service scope")
        return True

    @no_inline
    def close_listener(self):
        _ = self.listener.close()
        self.worker.acknowledge_admission_closed()

    @no_inline
    def begin_cancel(mut self):
        if self.cancelling:
            return
        self.cancelling = True
        self.children.cancel()

    @no_inline
    def finish(self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.report[] = ServiceReport(
            self.storage[].accepted,
            self.storage[].requests,
            self.storage[].active,
            self.storage[].bytes_read,
            self.storage[].bytes_written,
            self.storage[].parser_bytes,
            self.storage[]
            .allocations if self.storage[]
            .allocations_complete else -1,
        )
        if context.worker[].io:
            self.report[].read_attempts = (
                context.worker[].io.value().read_attempts
            )
            self.report[].write_attempts = (
                context.worker[].io.value().write_attempts
            )
            self.report[].accept_attempts = (
                context.worker[].io.value().accept_attempts
            )
            self.report[].registration_adds = (
                context.worker[].io.value().registration_adds
            )
            self.report[].registration_deletes = (
                context.worker[].io.value().registration_deletes
            )
            self.report[].operation_records = (
                context.worker[].io.value().operation_records
            )
            self.report[].polls = context.worker[].io.value().polls
            self.report[].events = context.worker[].io.value().events
            self.report[].registration_calls = (
                context.worker[].io.value().registration_calls
            )
            self.report[].useful_wakes = (
                context.worker[].io.value().useful_wakes
            )
            self.report[].removal_batch_1 = (
                context.worker[].io.value().removal_batches[0]
            )
            self.report[].removal_batch_2_4 = (
                context.worker[].io.value().removal_batches[1]
            )
            self.report[].removal_batch_5_16 = (
                context.worker[].io.value().removal_batches[2]
            )
            self.report[].removal_batch_17_64 = (
                context.worker[].io.value().removal_batches[3]
            )
        if self.failed:
            return TaskOutcome[Int].failed(self.failed, "HTTP service failed")
        return TaskOutcome[Int].success(self.storage[].requests)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var watcher = self.children.spawn(
            context,
            _DrainWatcher(
                self.worker,
                self.listener,
                Pointer[WorkerState, MutUntrackedOrigin](
                    unsafe_from_address=Int(self.storage.ptr())
                ),
            ),
            -1,
        )
        self.storage[].allocations += 1  # drain awaitable state
        while self.admitted(context):
            self.reap()
            if self.storage[].active >= self.config.capacity:
                self.storage[].allocations += 1  # completion awaitable state
                var ready = __await self.children.wait(
                    context, self.config.admission_deadline
                )
                if not ready.is_success():
                    break
                continue
            if not self.accepted(
                __await self.listener.accept(
                    context, self.config.admission_deadline
                ),
                context,
            ):
                break
        self.close_listener()
        var deadline = self.worker.drain_deadline()
        if not deadline:
            deadline = self.config.drain_deadline
        WorkerState.begin_drain(
            Pointer[WorkerState, MutUntrackedOrigin](
                unsafe_from_address=Int(self.storage.ptr())
            ),
            min(deadline, self.config.drain_deadline),
        )
        _ = watcher.cancel()
        while self.children.pending():
            self.reap()
            if not self.children.pending():
                break
            if (
                context.is_cancelled()
                or self.worker.stopping()
                or perf_counter_ns() >= self.storage[].drain_deadline
            ):
                self.begin_cancel()
            self.storage[].allocations += 1  # completion awaitable state
            if self.cancelling:
                _ = __await self.children.cleanup_wait(context)
            else:
                _ = __await self.children.wait(
                    context, self.storage[].drain_deadline
                )
        return self.finish(context)


def service_entry[
    handler: Handler
](
    worker: WorkerContext, executor: Executor[Int], argument: Int
) raises -> TaskHandle[Int]:
    var config = Pointer[ServiceConfig, MutUntrackedOrigin](
        unsafe_from_address=argument
    )[]
    var fds = Pointer[Int, MutUntrackedOrigin](
        unsafe_from_address=config.listener_fds
    )
    executor.worker[].io.value().use_persistent_filters()
    var listener = WorkerListener[Int].attach(
        executor, fds[unsafe_offset=worker.id() if config.per_worker else 0]
    )
    executor.worker[].io.value().metrics_enabled = config.metrics
    return executor.spawn(
        Service[handler](worker, listener, config, Http1Factory())
    )
