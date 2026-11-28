"""Non-consuming observation must preserve bytes and suspended driver leases."""
from std.testing import assert_equal, assert_true
from platform.socket import socket_pair, send, close, shutdown
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.storage import RawPtr
from net.buffer import ByteBuffer
from net.stream import ByteStream
from net.tcp import TcpStream, ERR_ARGUMENT, ERR_TRANSPORT_BUSY, ERR_TRANSPORT_RESULT
from net.transport import ByteTransport, TransportStep, WANT_READ, WANT_AGAIN


struct Driver:
    var calls: ByteBuffer
    var malformed: Bool

    def __init__(out self, calls: ByteBuffer, malformed: Bool):
        self.calls = calls
        self.malformed = malformed


def poll(raw: RawPtr, fd: Int, mode: Int, address: Int, count: Int) -> TransportStep:
    var state = raw.unsafe_bitcast[Driver]()
    _ = state[].calls.set(0, state[].calls.get(0) + 1)
    if state[].malformed:
        return TransportStep(2, 0)
    return ByteTransport().poll(fd, mode, address, count)


struct Probe(TaskJob):
    comptime Result = Int
    var stream: ByteStream[Int]
    var peer: Int
    var calls: ByteBuffer
    var mode: Int

    def __init__(out self, stream: ByteStream[Int], peer: Int, calls: ByteBuffer, mode: Int):
        self.stream = stream
        self.peer = peer
        self.calls = calls
        self.mode = mode

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if self.mode == 1:
            var result = self.stream.peek(context)
            return TaskOutcome[Int].success(Int(result.err == ERR_ARGUMENT and self.calls.get(0) == 0 and self.stream.fd() >= 0))
        if self.mode == 3:
            var result = self.stream.peek(context)
            return TaskOutcome[Int].success(Int(result.err == ERR_TRANSPORT_RESULT and self.stream.fd() < 0 and not self.stream.transport._driver.value()[].leased))
        var ok = self.stream.peek(context).want == WANT_READ
        if self.mode == 2:
            ok &= self.stream.transport._acquire() == 0
            var before = self.calls.get(0)
            ok &= self.stream.peek(context).err == ERR_TRANSPORT_BUSY
            ok &= self.calls.get(0) == before and self.stream.transport._driver.value()[].leased
            self.stream.transport._release(False)
        context.worker[].record(context.task)[].budget = 0
        var before = self.calls.get(0)
        ok &= self.stream.peek(context).want == WANT_AGAIN
        ok &= self.calls.get(0) == before
        _ = __await context.checkpoint()
        var bytes = Array[UInt8, 3](fill=11)
        bytes[1] = 22
        bytes[2] = 33
        ok &= send(self.peer, Int(bytes.unsafe_ptr()), 3) == 3
        _ = bytes^
        ok &= self.stream.peek(context).n == 1
        ok &= self.stream.peek(context).n == 1
        var buffer = ByteBuffer(3)
        var read = __await self.stream.read(context, buffer)
        ok &= read.n == 3 and not read.err
        ok &= buffer.get(0) == 11 and buffer.get(1) == 22 and buffer.get(2) == 33
        ok &= shutdown(self.peer) == 0
        var ended = self.stream.peek(context)
        ok &= not ended.n and not ended.err and not ended.want
        ok &= self.stream.fd() >= 0
        return TaskOutcome[Int].success(Int(ok))


def main() raises:
    for mode in range(4):
        var ex = Executor[Int](real_time=True)
        ex.enable_io()
        var fd = -1
        var peer = -1
        assert_equal(socket_pair(fd, peer), 0)
        var socket = TcpStream(ex.worker, ex.worker[].io.value().adopt(fd))
        var calls = ByteBuffer(1)
        _ = calls.set(0, 0)
        var stream = ByteStream(socket) if mode == 0 else ByteStream(
            socket, Driver(calls, mode == 3), poll, peek_capable=mode != 1
        )
        var task = ex.spawn(Probe(stream, peer, calls, mode))
        assert_true(ex.run())
        var result = ex.take_result(task)
        assert_equal(result.take_value(), 1)
        assert_equal(close(peer), 0)
        ex.close()
    print("PASS byte peek: bytes preserved, EOF, capability, busy lease, budget and malformed driver")
