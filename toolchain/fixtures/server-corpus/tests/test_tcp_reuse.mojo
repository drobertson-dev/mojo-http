"""Read storage reuse must preserve wait identities, leases and task ownership."""

from std.collections import Optional
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.socket import socket_pair, send, close
from runtime.executor import Executor, TaskContext, TaskJob, WakeHandle
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import TcpStream, Transfer, ERR_INTERRUPTED, ERR_CANCELLED


struct Control:
    var operation: Optional[Transfer[Int]]
    var context: Optional[TaskContext[Int]]
    var buffer: ByteBuffer

    def __init__(out self):
        self.operation = None
        self.context = None
        self.buffer = ByteBuffer(1)


struct ReadLoop(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var control: Pointer[Control, MutUntrackedOrigin]
    var cycles: Int
    var interrupt: Bool

    def __init__(
        out self,
        stream: TcpStream[Int],
        control: Pointer[Control, MutUntrackedOrigin],
        cycles: Int,
        interrupt: Bool = False,
    ):
        self.stream = stream
        self.control = control
        self.cycles = cycles
        self.interrupt = interrupt

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.control[].context = context
        self.control[].operation = self.stream.read(
            context,
            self.control[].buffer,
            deadline=perf_counter_ns() + 5_000_000_000,
        )
        var address = Int(self.control[].operation.value()._state())
        var total = 0
        for i in range(self.cycles):
            if i:
                if (
                    not self.control[]
                    .operation.value()
                    .read_again(context, perf_counter_ns() + 5_000_000_000)
                ):
                    return TaskOutcome[Int].failed(1, "read reset rejected")
                if self.control[].operation.value().read_again(context):
                    return TaskOutcome[Int].failed(2, "reset accepted twice")
            var got = __await self.control[].operation.value()
            if self.control[].buffer.busy():
                return TaskOutcome[Int].failed(3, "buffer lease survived read")
            if Int(self.control[].operation.value()._state()) != address:
                return TaskOutcome[Int].failed(4, "operation storage moved")
            if got.err == ERR_CANCELLED:
                if self.control[].operation.value().read_again(context):
                    return TaskOutcome[Int].failed(
                        5, "reset revived cancelled task"
                    )
                return TaskOutcome[Int].cancelled()
            if self.interrupt and i + 1 < self.cycles:
                if got.err != ERR_INTERRUPTED or context.is_cancelled():
                    return TaskOutcome[Int].failed(
                        6, "interruption changed task"
                    )
            else:
                if got.err or got.n != 1 or self.control[].buffer.get(0) != 37:
                    return TaskOutcome[Int].failed(7, "read payload mismatch")
                total += 1
        # Reject an explicitly retired source while the original task is still
        # RUNNING, even after the reactor recycles that source slot.
        var old_source = self.stream.source
        _ = self.stream.close()
        var a = -1
        var b = -1
        if socket_pair(a, b):
            return TaskOutcome[Int].failed(8, "replacement socket pair failed")
        var fresh = TcpStream(
            context.worker, context.worker[].io.value().adopt(a)
        )
        _ = close(b)
        if (
            fresh.source.slot != old_source.slot
            or fresh.source.generation == old_source.generation
        ):
            return TaskOutcome[Int].failed(9, "source slot was not recycled")
        if self.control[].operation.value().read_again(context):
            return TaskOutcome[Int].failed(10, "read reset revived old source")
        _ = fresh^
        return TaskOutcome[Int].success(total)


struct RejectOld(TaskJob):
    comptime Result = Int
    var control: Pointer[Control, MutUntrackedOrigin]

    def __init__(out self, control: Pointer[Control, MutUntrackedOrigin]):
        self.control = control

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if self.control[].operation.value().read_again(context):
            return TaskOutcome[Int].failed(
                1, "old read accepted new task identity"
            )
        return TaskOutcome[Int].success(0)


def run_case(persistent: Bool, interrupt: Bool, cancel: Bool) raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    ex.worker[].io.value().metrics_enabled = True
    if persistent:
        ex.worker[].io.value().use_persistent_filters()
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var owner = OwnedPointer(Control())
    var control = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var cycles = 32
    var root = ex.spawn(ReadLoop(stream, control, cycles, interrupt))
    _ = ex.turn(perf_counter_ns(), 1)
    var previous: Optional[WakeHandle[Int]] = None
    var output = Array[UInt8, 1](fill=37)
    for i in range(cycles):
        var token = ex.wait_token(root).value()
        if previous:
            assert_true(token != previous.value())
            assert_true(not ex.wake(previous.value()))
        assert_true(control[].buffer.busy())
        assert_true(
            not control[]
            .operation.value()
            .read_again(control[].context.value())
        )
        if cancel and i == 3:
            assert_true(ex.cancel(root))
            break
        if interrupt and i + 1 < cycles:
            assert_true(control[].operation.value().interrupt_read())
        else:
            assert_equal(send(peer.fd(), Int(output.unsafe_ptr()), 1), 1)
            assert_true(ex.wake(token))
        previous = token
        _ = ex.turn(perf_counter_ns(), 1)
    assert_true(ex.run())
    var outcome = root.take_result()
    if cancel:
        assert_equal(outcome.kind, TaskOutcome[Int].CANCELLED)
    else:
        assert_equal(outcome.take_value(), 1 if interrupt else cycles)
    assert_equal(ex.worker[].io.value().operation_records, 1)
    assert_true(not control[].buffer.busy())
    var reused = ex.spawn(RejectOld(control))
    assert_equal(reused.id.slot, root.id.slot)
    assert_true(reused.id.generation != root.id.generation)
    assert_true(ex.run())
    var reused_result = reused.take_result()
    assert_equal(reused_result.take_value(), 0)
    var foreign = Executor[Int]()
    var other = foreign.spawn(RejectOld(control))
    assert_true(foreign.run())
    var other_result = other.take_result()
    assert_equal(other_result.take_value(), 0)
    foreign.close()
    assert_equal(stream.close(), 0 if cancel else -2)
    assert_true(
        not control[].operation.value().read_again(control[].context.value())
    )
    ex.close()
    _ = ex^
    assert_true(
        not control[].operation.value().read_again(control[].context.value())
    )
    _ = output^
    _ = peer^
    _ = owner^


def main() raises:
    for persistent in range(2):
        run_case(Bool(persistent), False, False)
        run_case(Bool(persistent), True, False)
        run_case(Bool(persistent), False, True)
    print(
        "PASS read reuse: one allocation, new wait identities, interruption, cancellation, closed source, foreign and recycled tasks"
    )
