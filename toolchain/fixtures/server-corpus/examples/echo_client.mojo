"""Native echo client: echo_client [port=9090]. Verifies 4,112 exact bytes."""
from std.collections import Optional
from std.time import perf_counter_ns
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import TcpStream, TcpListener, Transfer, IoResult, connect

from std.memory import OwnedPointer
from std.sys import argv
from runtime.executor import TaskHandle


struct Client(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var outgoing: ByteBuffer
    var incoming: ByteBuffer
    var writing: Bool
    var received: Int
    var fragments: Int
    var total: Int
    var deadline: Int

    def __init__(out self, stream: TcpStream[Int]):
        self.stream = stream
        self.outgoing = ByteBuffer(257)
        self.incoming = ByteBuffer(257)
        self.writing = True
        self.received = 0
        self.fragments = 16
        self.total = 0
        self.deadline = perf_counter_ns() + 5_000_000_000
        for i in range(257):
            _ = self.outgoing.set(i, i % 251)

    @no_inline
    def operation(self, context: TaskContext[Int]) -> Transfer[Int]:
        if self.writing:
            return self.stream.write_all(
                context, self.outgoing, deadline=self.deadline
            )
        return self.stream.read(
            context,
            self.incoming,
            257 - self.received,
            self.received,
            self.deadline,
        )

    @no_inline
    def step(mut self, outcome: IoResult) -> Bool:
        if outcome.err or outcome.n == 0:
            self.total = -1
            return False
        if self.writing:
            self.writing = False
            return True
        self.received += outcome.n
        if self.received < 257:
            return True
        for i in range(257):
            if self.incoming.get(i) != i % 251:
                self.total = -2
                return False
        self.received = 0
        self.total += 257
        self.fragments -= 1
        self.writing = True
        return self.fragments > 0

    @no_inline
    def finish(self) -> TaskOutcome[Int]:
        _ = self.stream.shutdown_write()
        _ = self.stream.close()
        return TaskOutcome[Int].success(self.total)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        while True:
            if not self.step(__await self.operation(context)):
                return self.finish()


struct Connector(TaskJob):
    comptime Result = Int
    var port: Int
    var child: Pointer[TaskHandle[Int], MutUntrackedOrigin]

    def __init__(
        out self, port: Int, child: Pointer[TaskHandle[Int], MutUntrackedOrigin]
    ):
        self.port = port
        self.child = child

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var port = self.port
        var child = self.child
        return connected(
            child,
            __await connect(context, port, perf_counter_ns() + 5_000_000_000),
            context,
        )


@no_inline
def connected(
    child: Pointer[TaskHandle[Int], MutUntrackedOrigin],
    var outcome: TaskOutcome[TcpStream[Int]],
    context: TaskContext[Int],
) -> TaskOutcome[Int]:
    if not outcome.is_success():
        return TaskOutcome[Int].failed(1, "connect failed")
    child[] = context.spawn(Client(outcome.take_value()))
    return TaskOutcome[Int].success(0)


def main() raises:
    var args = argv()
    var port = Int(args[1]) if len(args) > 1 else 9090
    var scope = Executor[Int](real_time=True, operation_budget=8)
    scope.enable_io()
    # The owner keeps the child-ID result slot alive until both tasks finish.
    var child = OwnedPointer(TaskHandle[Int]())
    var id = child.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var connector = scope.spawn(Connector(port, id))
    assert_true(scope.run())
    assert_true(scope.take_result(connector).is_success())
    var checked = scope.take_result(id[])
    assert_true(checked.is_success())
    assert_equal(checked.take_value(), 4112)
    print("PASS 4,112 exact bytes in 16 fragmented echo exchanges")
    scope.close()
    _ = child^
