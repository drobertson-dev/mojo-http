"""A read's interruption belongs to its operation, without cancelling its task."""
from std.collections import Optional
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.socket import socket_pair
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.storage import RawPtr
from net.buffer import ByteBuffer
from net.tcp import TcpStream, Transfer, ERR_INTERRUPTED
from net.stream import ByteStream
from net.transport import TransportStep, WANT_READ, TRANSPORT_SHUTDOWN


struct Fake:
    var stats: ByteBuffer

    def __init__(out self, stats: ByteBuffer):
        self.stats = stats


@no_inline
def poll(
    raw: RawPtr, fd: Int, mode: Int, address: Int, count: Int
) -> TransportStep:
    _ = fd
    _ = address
    _ = count
    var state = raw.unsafe_bitcast[Fake]()
    if mode == TRANSPORT_SHUTDOWN:
        _ = state[].stats.set(0, state[].stats.get(0) + 1)
        return TransportStep(0, 0)
    return TransportStep(0, 0, WANT_READ)


struct Control:
    var operation: Optional[Transfer[Int]]
    var old: Optional[Transfer[Int]]

    def __init__(out self):
        self.operation = None
        self.old = None


struct Read(TaskJob):
    comptime Result = Int
    var stream: ByteStream[Int]
    var state: Pointer[Control, MutUntrackedOrigin]
    var retain_old: Bool
    var timed: Bool
    var expired: Bool

    def __init__(
        out self,
        stream: ByteStream[Int],
        state: Pointer[Control, MutUntrackedOrigin],
        retain_old: Bool,
        timed: Bool = False,
        expired: Bool = False,
    ):
        self.stream = stream
        self.state = state
        self.retain_old = retain_old
        self.timed = timed
        self.expired = expired

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var buffer = ByteBuffer(8)
        var deadline = Optional[Int](
            0 if self.expired else perf_counter_ns() + 2_000_000
        ) if self.timed else Optional[Int](None)
        self.state[].operation = self.stream.read(
            context, buffer, deadline=deadline
        )
        if (
            self.timed
            and not self.state[].operation.value().interrupt_on_timeout()
        ):
            return TaskOutcome[Int].failed(2, "timeout opt-in rejected")
        var got = __await self.state[].operation.value()
        if self.retain_old:
            self.state[].old = self.state[].operation.take()
        else:
            self.state[].operation = None
        if (
            got.err != ERR_INTERRUPTED
            or context.is_cancelled()
            or buffer.busy()
        ):
            return TaskOutcome[Int].failed(
                1, "read interruption changed task or lease"
            )
        var closed = __await self.stream.shutdown(context)
        return TaskOutcome[Int].success(closed.err)


def main() raises:
    for custom in range(2):
        var ex = Executor[Int](real_time=True)
        ex.enable_io()
        var a = -1
        var b = -1
        assert_equal(socket_pair(a, b), 0)
        var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
        var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
        var stats = ByteBuffer(1)
        var bytes = ByteStream(
            stream, Fake(stats), poll
        ) if custom else ByteStream(stream)
        var owner = OwnedPointer(Control())
        var state = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        for i in range(4):
            var root = ex.spawn(Read(bytes, state, i == 0, i >= 2, i == 3))
            _ = ex.turn(perf_counter_ns(), 1)
            if i < 2:
                assert_true(Bool(ex.wait_token(root)))
            if i == 1:
                var token = ex.wait_token(root).value()
                assert_true(not state[].old.value().interrupt_read())
                assert_true(ex.wait_token(root).value() == token)
            if i < 2:
                assert_true(state[].operation.value().interrupt_read())
            assert_true(ex.run())
            var result = root.take_result()
            assert_equal(result.take_value(), 0)
            assert_true(stream.fd() >= 0)
        assert_equal(stats.get(0), 4 if custom else 0)
        assert_equal(len(ex.worker[].timers), 0)
        ex.close()
        _ = peer^
        _ = owner^
    print(
        "PASS read interruption: task remains live, custom transport remains"
        " usable, old operation cannot interrupt new wait"
    )
