"""Bounded echo service built and owned independently on each worker."""

from std.time import perf_counter_ns
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.channel import Channel
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from runtime.workers import WorkerContext
from net.buffer import ByteBuffer
from net.tcp import TcpStream, Transfer, IoResult, ERR_TIMED_OUT
from net.shared_listener import WorkerListener


@fieldwise_init
struct EchoConfig(TrivialRegisterPassable):
    var listener_fd: Int
    var deadline: Int
    var capacity: Int
    var connection_timeout_ns: Int


struct EchoConnection(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var completed: Channel[Int, TaskHandle[Int]]
    var buffer: ByteBuffer
    var writing: Bool
    var count: Int
    var total: Int
    var deadline: Int

    def __init__(
        out self,
        stream: TcpStream[Int],
        completed: Channel[Int, TaskHandle[Int]],
        deadline: Int,
    ):
        self.stream = stream
        self.completed = completed
        self.buffer = ByteBuffer(4096)
        self.writing = False
        self.count = 0
        self.total = 0
        self.deadline = deadline

    @no_inline
    def operation(self, context: TaskContext[Int]) -> Transfer[Int]:
        if self.writing:
            return self.stream.write_all(
                context, self.buffer, self.count, deadline=self.deadline
            )
        return self.stream.read(context, self.buffer, deadline=self.deadline)

    @no_inline
    def step(mut self, result: IoResult) -> Bool:
        if result.err:
            return False
        if self.writing:
            self.total += result.n
            self.writing = False
            return True
        self.count = result.n
        self.writing = result.n > 0
        return self.writing

    @no_inline
    def close(self):
        _ = self.stream.close()

    @no_inline
    def result(self) -> TaskOutcome[Int]:
        return TaskOutcome[Int].success(self.total)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        while self.step(__await self.operation(context)):
            pass
        self.close()
        # This channel has capacity equal to the maximum active children.
        # During cancellation send may fail immediately; scope teardown still
        # owns and reclaims this job and its completed result.
        _ = __await self.completed.send(context, context.handle())
        return self.result()


struct EchoRoot(TaskJob):
    comptime Result = Int
    var worker: WorkerContext
    var listener: WorkerListener[Int]
    var completed: Channel[Int, TaskHandle[Int]]
    var capacity: Int
    var active: Int
    var total: Int
    var deadline: Int
    var connection_timeout_ns: Int
    var failure: Int

    def __init__(
        out self,
        worker: WorkerContext,
        listener: WorkerListener[Int],
        completed: Channel[Int, TaskHandle[Int]],
        config: EchoConfig,
    ):
        self.worker = worker
        self.listener = listener
        self.completed = completed
        self.capacity = config.capacity
        self.active = 0
        self.total = 0
        self.deadline = config.deadline
        self.connection_timeout_ns = config.connection_timeout_ns
        self.failure = 0

    @no_inline
    def should_reap(self) -> Bool:
        return self.completed.size() > 0 or self.active >= self.capacity

    @no_inline
    def should_stop(self, context: TaskContext[Int]) -> Bool:
        return (
            context.is_cancelled()
            or self.worker.stopping()
            or perf_counter_ns() >= self.deadline
        )

    @no_inline
    def accepted(
        mut self,
        var outcome: TaskOutcome[TcpStream[Int]],
        context: TaskContext[Int],
    ) -> Int:
        if not outcome.is_success():
            if outcome.kind == TaskOutcome[TcpStream[Int]].CANCELLED:
                return -1
            if outcome.error.code == ERR_TIMED_OUT:
                return 0
            self.failure = outcome.error.code
            return -1
        _ = context.spawn(
            EchoConnection(
                outcome.take_value(),
                self.completed,
                min(
                    self.deadline,
                    perf_counter_ns() + self.connection_timeout_ns,
                ),
            )
        )
        self.active += 1
        return 0

    @no_inline
    def reaped(mut self, var result: TaskOutcome[Int]):
        self.active -= 1
        if result.is_success():
            self.total += result.take_value()

    @no_inline
    def finish(self) -> TaskOutcome[Int]:
        _ = self.listener.close()
        if self.failure:
            return TaskOutcome[Int].failed(self.failure, "worker accept failed")
        return TaskOutcome[Int].success(self.total)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        while True:
            if self.should_reap():
                var completed = __await self.completed.receive(
                    context, self.deadline
                )
                if not completed.is_success():
                    return self.finish()
                self.reaped(__await context.join(completed.take_value()))
                continue
            if self.should_stop(context):
                return self.finish()
            var accepted = __await self.listener.accept(context, self.deadline)
            if self.accepted(accepted^, context) != 0:
                return self.finish()


def echo_entry(
    worker: WorkerContext, executor: Executor[Int], arg: Int
) raises -> TaskHandle[Int]:
    # Parent initializes immutable POD before pthread_create and retains it
    # until join; only this synchronous entry reads the cross-thread pointer.
    var config = Pointer[EchoConfig, MutUntrackedOrigin](
        unsafe_from_address=arg
    )[]
    if config.capacity < 1 or config.capacity > 1024:
        raise Error("echo capacity must be 1..1024 per worker")
    var listener = WorkerListener[Int].attach(executor, config.listener_fd)
    var completed = Channel[Int, TaskHandle[Int]](executor, config.capacity)
    return executor.spawn(EchoRoot(worker, listener, completed, config))
