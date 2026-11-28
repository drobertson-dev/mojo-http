"""HTTP uses decoded transport bytes; framing never reaches the scheduler.

The XOR driver is a test fixture, not encryption. It forces short reads/writes
and a read-to-write readiness change while keeping wire bytes distinct.
"""

from std.memory import OwnedPointer
from std.testing import assert_true, assert_equal
from std.time import perf_counter_ns
from platform.socket import socket_pair, send, recv
from runtime.executor import Executor, TaskContext
from runtime.storage import RawPtr
from net.tcp import TcpStream
from net.stream import ByteStream
from net.transport import ByteTransport, TransportStep, WANT_WRITE
from http.connection import (
    Connection,
    WorkerState,
    Settings,
    Request,
    BodyReader,
    ResponseWriter,
)
from http.parser import range_equal, ByteRange


struct XorDriver(Movable):
    var first: Bool
    var scratch: Array[UInt8, 7]

    def __init__(out self):
        self.first = True
        self.scratch = Array[UInt8, 7](fill=0)


@no_inline
def xor_poll(
    raw: RawPtr, fd: Int, mode: Int, address: Int, count: Int
) -> TransportStep:
    if mode >= 4:
        return TransportStep(0, 0)
    var writing = mode == 1
    var state = raw.unsafe_bitcast[XorDriver]()
    if state[].first:
        state[].first = False
        return TransportStep(0, 0, WANT_WRITE)
    var buffer = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=address)
    var size = min(7, count)
    if writing:
        for i in range(size):
            state[].scratch[i] = buffer[unsafe_offset=i] ^ UInt8(90)
    var step = ByteTransport().poll(
        fd, mode, Int(state[].scratch.unsafe_ptr()), size
    )
    if not writing and step.n > 0:
        for i in range(step.n):
            buffer[unsafe_offset=i] = state[].scratch[i] ^ UInt8(90)
    return step


__async def handler(
    request: Request,
    body: BodyReader,
    response: ResponseWriter,
    context: TaskContext[Int],
) -> Int:
    if not request.target().equal("/transport"):
        return -700
    return __await response.send(context, 200, "decoded bytes")


def main() raises:
    var ex = Executor[Int](real_time=True, operation_budget=2)
    ex.enable_io()
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var socket = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var transport = ByteStream(socket, XorDriver(), xor_poll)
    var worker = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(worker.ptr())
    )
    var now = perf_counter_ns()
    var settings = Settings(
        now + 2_000_000_000,
        now + 3_000_000_000,
        1_000_000_000,
        1_000_000_000,
        1_000_000_000,
        1_000_000_000,
    )
    var wire = Array[UInt8, 1024](fill=0)
    var request = String(
        "GET /transport HTTP/1.1\r\nHost: localhost\r\nConnection:"
        " close\r\n\r\n"
    )
    for i in range(request.byte_length()):
        wire[i] = request.unsafe_ptr()[unsafe_offset=i] ^ UInt8(90)
    assert_equal(
        send(peer.fd(), Int(wire.unsafe_ptr()), request.byte_length()),
        request.byte_length(),
    )
    pointer[].active = 1
    var task = ex.spawn(Connection[handler](transport, pointer, settings))
    assert_true(ex.run())
    var outcome = ex.take_result(task)
    assert_true(outcome.is_success())
    assert_equal(outcome.take_value(), 0)
    var count = recv(peer.fd(), Int(wire.unsafe_ptr()), 1024)
    assert_true(count > 13)
    assert_true(
        not range_equal(Int(wire.unsafe_ptr()), ByteRange(0, 8), "HTTP/1.1")
    )
    for i in range(count):
        wire[i] ^= UInt8(90)
    assert_true(
        range_equal(Int(wire.unsafe_ptr()), ByteRange(0, 12), "HTTP/1.1 200")
    )
    assert_true(
        range_equal(
            Int(wire.unsafe_ptr()), ByteRange(count - 13, 13), "decoded bytes"
        )
    )
    assert_equal(pointer[].requests, 1)
    assert_equal(pointer[].active, 0)
    ex.close()
    _ = request^
    _ = wire^
    _ = transport^
    _ = worker^
    print(
        "PASS HTTP through transforming transport with cross-direction"
        " readiness and short transfers"
    )
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = peer^
