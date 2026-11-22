"""Pump capability, exclusive custom ownership, buffers and cancellation."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from platform.socket import socket_pair, send, recv, close
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.storage import RawPtr
from net.tcp import (
    TcpStream,
    ERR_ARGUMENT,
    ERR_TRANSPORT_BUSY,
    ERR_TRANSPORT_RESULT,
)
from net.stream import ByteStream
from net.buffer import ByteBuffer
from net.pump import BytePump
from net.transport import (
    TransportStep,
    PUMP_READ,
    PUMP_WRITE,
    PUMP_FLUSH,
    WANT_READ,
    WANT_WRITE,
)


struct Spy:
    var calls: Int
    var destroyed: Int
    var leased: Bool

    def __init__(out self):
        self.calls = 0
        self.destroyed = 0
        self.leased = True


struct Fake:
    var spy: Pointer[Spy, MutUntrackedOrigin]
    var buffer: ByteBuffer
    var malformed: Bool
    var writes: Int

    def __init__(
        out self,
        spy: Pointer[Spy, MutUntrackedOrigin],
        buffer: ByteBuffer,
        malformed: Bool,
    ):
        self.spy = spy
        self.buffer = buffer
        self.malformed = malformed
        self.writes = 0

    def __deinit__(deinit self):
        self.spy[].destroyed += 1


def fake_poll(
    raw: RawPtr, fd: Int, mode: Int, address: Int, count: Int
) -> TransportStep:
    var state = raw.unsafe_bitcast[Fake]()
    state[].spy[].calls += 1
    if state[].malformed:
        return TransportStep(1, 0, WANT_READ)
    if mode == PUMP_READ or mode == PUMP_WRITE:
        state[].spy[].leased = state[].spy[].leased and state[].buffer.busy()
    if mode == PUMP_READ:
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=address)[] = 42
        return TransportStep(1, 0)
    if mode == PUMP_WRITE:
        state[].writes += 1
        if state[].writes == 1:
            return TransportStep(0, 0, WANT_WRITE)
        return TransportStep(count, 0)
    if mode == PUMP_FLUSH and state[].writes == 1:
        return TransportStep(0, 0, WANT_WRITE)
    return TransportStep(0, 0)


@no_inline
def competing_pump(stream: ByteStream[Int], context: TaskContext[Int]) -> Int:
    var other = BytePump(stream, context)
    return other.error()


struct Job(TaskJob):
    comptime Result = Int
    var stream: ByteStream[Int]
    var buffer: ByteBuffer
    var mode: Int

    def __init__(
        out self, stream: ByteStream[Int], buffer: ByteBuffer, mode: Int
    ):
        self.stream = stream
        self.buffer = buffer
        self.mode = mode

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var pump = BytePump(self.stream, context)
        if self.mode == 1:
            return TaskOutcome[Int].success(pump.error())
        if pump.error():
            return TaskOutcome[Int].failed(pump.error(), "pump acquisition")
        if self.mode == 4:
            _ = __await context.park()
            # Explicit last use retains the pump's lease across suspension.
            pump.close()
            return TaskOutcome[Int].cancelled()
        if self.mode == 5:
            var ok = pump.poll(True, self.buffer, 1).want == WANT_WRITE
            ok = ok and pump.flush().want == WANT_WRITE
            ok = ok and not pump.release()
            ok = ok and competing_pump(self.stream, context) == ERR_TRANSPORT_BUSY
            ok = ok and pump.poll(True, self.buffer, 1).n == 1
            ok = ok and not pump.release()
            ok = ok and not pump.flush().want
            context.worker[].record(context.task)[].budget = 0
            ok = ok and pump.release() and not pump.release()
            var resumed = __await self.stream.read(context, self.buffer, 1)
            ok = ok and not resumed.err and self.stream.fd() >= 0
            return TaskOutcome[Int].success(Int(ok))
        var ok = True
        if self.mode != 0:
            ok = competing_pump(self.stream, context) == ERR_TRANSPORT_BUSY
            var busy = __await self.stream.read(context, self.buffer, 1)
            ok = ok and busy.err == ERR_TRANSPORT_BUSY
        if self.mode == 3:
            var bad = pump.poll(True, self.buffer, 1)
            var again = pump.poll(False, self.buffer, 1)
            ok = (
                ok
                and bad.err == ERR_TRANSPORT_RESULT
                and again.err == ERR_TRANSPORT_RESULT
            )
        else:
            if self.mode == 2:
                ok = ok and pump.poll(True, self.buffer, 1).want == WANT_WRITE
            var got = pump.poll(False, self.buffer, 1)
            ok = ok and got.err == 0 and got.n == 1 and self.buffer.get(0) == 42
            var sent = pump.poll(True, self.buffer, 1)
            ok = ok and sent.err == 0 and sent.n == 1
            ok = ok and pump.flush().err == 0 and pump.shutdown().err == 0
        return TaskOutcome[Int].success(Int(ok))


@no_inline
def make_stream(
    socket: TcpStream[Int],
    buffer: ByteBuffer,
    spy: Pointer[Spy, MutUntrackedOrigin],
    mode: Int,
) -> ByteStream[Int]:
    if mode:
        return ByteStream(
            socket,
            Fake(spy, buffer, mode == 3),
            fake_poll,
            pump_capable=mode != 1,
        )
    return ByteStream(socket)


def run_case(mode: Int) raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var socket = TcpStream(ex.worker, ex.worker[].io.value().adopt(fd))
    var buffer = ByteBuffer(16)
    var spy = OwnedPointer(Spy())
    var p = spy.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var stream = make_stream(socket, buffer, p, mode)
    if mode == 0:
        var byte = Array[UInt8, 1](fill=42)
        assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
        _ = byte^
    var task = ex.spawn(Job(stream, buffer, mode))
    if mode == 4:
        _ = ex.turn(ex.worker[].now, 1)
        assert_true(stream.transport._driver.value()[].leased)
        assert_true(ex.cancel(task))
    assert_true(ex.run())
    var result = ex.take_result(task)
    if mode == 4:
        assert_equal(result.kind, TaskOutcome[Int].CANCELLED)
    else:
        assert_equal(result.take_value(), ERR_ARGUMENT if mode == 1 else 1)
    if mode == 1 or mode == 5:
        assert_true(socket.fd() >= 0)
        if mode == 1:
            assert_equal(p[].calls, 0)
    else:
        assert_equal(socket.fd(), -1)
    if mode == 3:
        assert_equal(p[].calls, 1)
    assert_true(not buffer.busy())
    assert_true(p[].leased)
    if mode:
        var retained = stream.transport
        assert_true(not retained._driver.value()[].leased)
        _ = retained^
    _ = stream^
    assert_equal(p[].destroyed, 1 if mode else 0)
    assert_equal(close(peer), 0)
    ex.close()
    _ = spy^


def main() raises:
    for mode in range(6):
        run_case(mode)
    print(
        "PASS byte pump: TCP, capability, leases, duplex callbacks, sticky"
        " failure, cancellation"
    )
