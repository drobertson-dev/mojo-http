"""Native persistent echo load: port connections roundtrips payload_bytes.

Output is raw latency CSV plus one wall/CPU summary. Every byte of every reply
is verified against connection/request-specific content. Output happens only
after all tasks complete, so printing is outside the measured request path.
"""

from std.collections import List, Optional
from std.memory import OwnedPointer
from std.sys import argv
from std.time import perf_counter_ns
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from net.buffer import ByteBuffer
from net.tcp import TcpStream, IoResult, Transfer, connect
from platform.threads import process_cpu_time_ns


struct Samples:
    var latencies: List[Int]
    var completed: Int

    def __init__(out self, count: Int):
        self.latencies = List[Int](capacity=count)
        for _ in range(count):
            self.latencies.append(0)
        self.completed = 0


struct EchoLoad(TaskJob):
    comptime Result = Int
    var port: Int
    var connection: Int
    var requests: Int
    var payload: Int
    var samples: Pointer[Samples, MutUntrackedOrigin]
    var stream: Optional[TcpStream[Int]]
    var outgoing: ByteBuffer
    var incoming: ByteBuffer
    var writing: Bool
    var received: Int
    var completed: Int
    var started: Int
    var deadline: Int
    var error: Int

    def __init__(
        out self,
        port: Int,
        connection: Int,
        requests: Int,
        payload: Int,
        samples: Pointer[Samples, MutUntrackedOrigin],
        deadline: Int,
    ):
        self.port = port
        self.connection = connection
        self.requests = requests
        self.payload = payload
        self.samples = samples
        self.stream = None
        self.outgoing = ByteBuffer(payload)
        self.incoming = ByteBuffer(payload)
        self.writing = True
        self.received = 0
        self.completed = 0
        self.started = 0
        self.deadline = deadline
        self.error = 0
        self.fill()

    @no_inline
    def fill(self):
        for i in range(self.payload):
            _ = self.outgoing.set(
                i, (i + self.connection * 7 + self.completed) % 251
            )

    @no_inline
    def connected(mut self, var result: TaskOutcome[TcpStream[Int]]) -> Bool:
        if not result.is_success():
            self.error = result.error.code if result.error.code else -1
            return False
        self.stream = result.take_value()
        return True

    @no_inline
    def operation(mut self, context: TaskContext[Int]) -> Transfer[Int]:
        if self.writing:
            self.started = perf_counter_ns()
            return self.stream.value().write_all(
                context, self.outgoing, deadline=self.deadline
            )
        return self.stream.value().read(
            context,
            self.incoming,
            self.payload - self.received,
            self.received,
            self.deadline,
        )

    @no_inline
    def step(mut self, result: IoResult) -> Bool:
        if result.err or result.n == 0:
            self.error = result.err if result.err else -2
            return False
        if self.writing:
            self.writing = False
            return True
        self.received += result.n
        if self.received < self.payload:
            return True
        var latency = perf_counter_ns() - self.started
        for i in range(self.payload):
            if (
                self.incoming.get(i)
                != (i + self.connection * 7 + self.completed) % 251
            ):
                self.error = -9
                return False
        self.samples[].latencies[
            self.connection * self.requests + self.completed
        ] = latency
        self.samples[].completed += 1
        self.completed += 1
        self.received = 0
        self.writing = True
        self.fill()
        return self.completed < self.requests

    @no_inline
    def finish(self) -> TaskOutcome[Int]:
        if self.stream:
            _ = self.stream.value().close()
        if self.error:
            return TaskOutcome[Int].failed(
                self.error, "native echo verification failed"
            )
        return TaskOutcome[Int].success(self.completed)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not self.connected(
            __await connect(context, self.port, self.deadline)
        ):
            return self.finish()
        while True:
            if not self.step(__await self.operation(context)):
                return self.finish()


def process_cpu_ns() -> Int:
    return process_cpu_time_ns()


def main() raises:
    var args = argv()
    var port = Int(args[1]) if len(args) > 1 else 9090
    var connections = Int(args[2]) if len(args) > 2 else 16
    var requests = Int(args[3]) if len(args) > 3 else 500
    var payload = Int(args[4]) if len(args) > 4 else 256
    if connections < 1 or connections > 64 or requests < 1 or requests > 100000:
        raise Error("connections must be 1..64 and requests 1..100000")
    if payload < 1 or payload > 65536:
        raise Error("payload must be 1..65536")
    var ex = Executor[Int](real_time=True, operation_budget=32)
    ex.enable_io()
    var samples = OwnedPointer(Samples(connections * requests))
    var pointer = samples.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var tasks = List[TaskHandle[Int]]()
    var deadline = perf_counter_ns() + 60_000_000_000
    for i in range(connections):
        tasks.append(
            ex.spawn(EchoLoad(port, i, requests, payload, pointer, deadline))
        )
    var cpu_start = process_cpu_ns()
    var start = perf_counter_ns()
    var ran = ex.run()
    var elapsed = perf_counter_ns() - start
    var cpu = process_cpu_ns() - cpu_start
    var failures = 0
    for task in tasks:
        var result = ex.take_result(task)
        if not result.is_success():
            failures += 1
            print("error", result.error.code, sep=",")
        elif result.take_value() != requests:
            failures += 1
    if not ran or failures or pointer[].completed != requests * connections:
        ex.close()
        raise Error("native echo load did not complete")
    print("latency,connection,request,ns")
    for connection in range(connections):
        for request in range(requests):
            print(
                "latency",
                connection,
                request,
                pointer[].latencies[connection * requests + request],
                sep=",",
            )
    print("summary,connections,roundtrips,payload_bytes,wall_ns,cpu_ns")
    print("summary", connections, requests, payload, elapsed, cpu, sep=",")
    ex.close()
    _ = samples^
