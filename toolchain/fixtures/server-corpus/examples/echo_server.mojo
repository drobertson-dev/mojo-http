"""Bounded native TCP echo server: echo_server [port=9090] [clients=1]."""
from std.collections import Optional
from std.time import perf_counter_ns
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import TcpStream, TcpListener, Transfer, IoResult, connect

from std.collections import List
from std.memory import OwnedPointer
from std.sys import argv
from runtime.executor import TaskHandle


struct Echo(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var buffer: ByteBuffer
    var writing: Bool
    var count: Int
    var total: Int
    var deadline: Int

    def __init__(out self, stream: TcpStream[Int]):
        self.stream = stream
        self.buffer = ByteBuffer(97)
        self.writing = False
        self.count = 0
        self.total = 0
        self.deadline = perf_counter_ns() + 5_000_000_000

    @no_inline
    def operation(self, context: TaskContext[Int]) -> Transfer[Int]:
        if self.writing:
            return self.stream.write_all(
                context, self.buffer, self.count, deadline=self.deadline
            )
        return self.stream.read(context, self.buffer, deadline=self.deadline)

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
        _ = self.stream.close()
        return TaskOutcome[Int].success(self.total)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        while True:
            if not self.step(__await self.operation(context)):
                return self.finish()


struct Acceptor(TaskJob):
    comptime Result = Int
    var listener: TcpListener[Int]
    var children: Pointer[List[TaskHandle[Int]], MutUntrackedOrigin]
    var count: Int
    var deadline: Int

    def __init__(
        out self,
        listener: TcpListener[Int],
        children: Pointer[List[TaskHandle[Int]], MutUntrackedOrigin],
        count: Int,
    ):
        self.listener = listener
        self.children = children
        self.count = count
        self.deadline = perf_counter_ns() + 30_000_000_000

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var listener = self.listener
        var children = self.children
        var count = self.count
        var deadline = self.deadline
        for _ in range(count):
            var outcome = __await listener.accept(context, deadline)
            if not accepted(children, outcome^, context):
                return TaskOutcome[Int].failed(1, "accept failed or timed out")
        return TaskOutcome[Int].success(0)


@no_inline
def accepted(
    children: Pointer[List[TaskHandle[Int]], MutUntrackedOrigin],
    var outcome: TaskOutcome[TcpStream[Int]],
    context: TaskContext[Int],
) -> Bool:
    if not outcome.is_success():
        return False
    children[].append(context.spawn(Echo(outcome.take_value())))
    return True


def main() raises:
    var args = argv()
    var port = Int(args[1]) if len(args) > 1 else 9090
    var count = Int(args[2]) if len(args) > 2 else 1
    if count < 1 or count > 1024:
        raise Error("client count must be 1..1024")
    var scope = Executor[Int](real_time=True, operation_budget=8)
    var listener = TcpListener(scope, port)
    # The caller owns this stable child-ID directory through scope completion.
    var children = OwnedPointer(List[TaskHandle[Int]]())
    var ids = children.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    print("Echo listening on 127.0.0.1:", listener.local_port(), sep="")
    var acceptor = scope.spawn(Acceptor(listener, ids, count))
    assert_true(scope.run())
    assert_true(scope.take_result(acceptor).is_success())
    var total = 0
    for task in ids[]:
        var outcome = scope.take_result(task)
        assert_true(outcome.is_success())
        var transferred = outcome.take_value()
        assert_true(transferred >= 0)
        total += transferred
    print("Echoed", total, "bytes across", count, "connections")
    scope.close()
    _ = children^
