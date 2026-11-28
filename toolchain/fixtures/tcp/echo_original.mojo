"""A bounded native TCP echo server and fragmented client in one worker.

Run: pixi run mojo run -O 3 -I . examples/echo_server.mojo
The server binds 127.0.0.1 on an ephemeral port. Both sides use this runtime's
nonblocking TCP awaitables; no blocking client or external event loop is used.
"""

from std.collections import Optional
from std.time import perf_counter_ns
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import TcpStream, TcpListener, Transfer, IoResult, connect


struct Echo(TaskJob):
    comptime Result = Int
    var listener: TcpListener[Int]
    var stream: Optional[TcpStream[Int]]
    var buffer: ByteBuffer
    var writing: Bool
    var count: Int
    var total: Int
    var deadline: Int

    def __init__(out self, listener: TcpListener[Int]):
        self.listener = listener
        self.stream = None
        self.buffer = ByteBuffer(97)
        self.writing = False
        self.count = 0
        self.total = 0
        self.deadline = perf_counter_ns() + 5_000_000_000

    @no_inline
    def accepted(mut self, var outcome: TaskOutcome[TcpStream[Int]]) -> Bool:
        if not outcome.is_success():
            return False
        self.stream = outcome.take_value()
        return True

    @no_inline
    def operation(self, context: TaskContext[Int]) -> Transfer[Int]:
        if self.writing:
            return self.stream.value().write_all(
                context, self.buffer, self.count, deadline=self.deadline
            )
        return self.stream.value().read(
            context, self.buffer, deadline=self.deadline
        )

    @no_inline
    def step(mut self, outcome: IoResult) -> Bool:
        if outcome.err:
            self.total = -1
            return False
        if self.writing:
            self.writing = False
            self.total += outcome.n
            return True
        self.count = outcome.n
        self.writing = outcome.n > 0
        return self.writing

    @no_inline
    def finish(self) -> TaskOutcome[Int]:
        if self.stream:
            _ = self.stream.value().close()
        return TaskOutcome[Int].success(self.total)

    async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not self.accepted(await self.listener.accept(context, self.deadline)):
            return TaskOutcome[Int].failed(1, "accept failed")
        while True:
            if not self.step(await self.operation(context)):
                return self.finish()


struct Client(TaskJob):
    comptime Result = Int
    var port: Int
    var stream: Optional[TcpStream[Int]]
    var outgoing: ByteBuffer
    var incoming: ByteBuffer
    var writing: Bool
    var received: Int
    var fragments: Int
    var total: Int
    var deadline: Int

    def __init__(out self, port: Int):
        self.port = port
        self.stream = None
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
    def connected(mut self, var outcome: TaskOutcome[TcpStream[Int]]) -> Bool:
        if not outcome.is_success():
            return False
        self.stream = outcome.take_value()
        return True

    @no_inline
    def operation(self, context: TaskContext[Int]) -> Transfer[Int]:
        if self.writing:
            return self.stream.value().write_all(
                context, self.outgoing, deadline=self.deadline
            )
        return self.stream.value().read(
            context, self.incoming, 257 - self.received, self.received,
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
        if self.stream:
            _ = self.stream.value().shutdown_write()
            _ = self.stream.value().close()
        return TaskOutcome[Int].success(self.total)

    async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not self.connected(await connect(context, self.port, self.deadline)):
            return TaskOutcome[Int].failed(1, "connect failed")
        while True:
            if not self.step(await self.operation(context)):
                return self.finish()


def main() raises:
    var scope = Executor[Int](real_time=True, operation_budget=8)
    var listener = TcpListener(scope)
    print("Echo listening on 127.0.0.1:", listener.local_port(), sep="")
    var server = scope.spawn(Echo(listener))
    var client = scope.spawn(Client(listener.local_port()))
    assert_true(scope.run())
    var echoed = scope.take_result(server)
    var checked = scope.take_result(client)
    assert_true(echoed.is_success())
    assert_true(checked.is_success())
    assert_equal(echoed.take_value(), 4112)
    assert_equal(checked.take_value(), 4112)
    print("PASS 4,112 exact bytes in 16 fragmented echo exchanges")
    scope.close()
