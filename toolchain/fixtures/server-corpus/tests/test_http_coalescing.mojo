"""Queued-response ownership, native writes, deadlines and bounded fairness."""

from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.socket import socket_pair, recv, EAGAIN
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import TcpStream, ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT
from http.connection import (
    ConnectionRef,
    Connection,
    WorkerState,
    Settings,
    Request,
    BodyReader,
    ResponseWriter,
)
from http.parser import range_equal, ByteRange

comptime EXPLICIT_FLUSH = 1
comptime CANCEL = 2
comptime EXPIRE = 3
comptime CLOSE = 4
comptime SMALL_BUFFER = 5
comptime INVALID_NEXT = 6


struct SendJob(TaskJob):
    comptime Result = Int
    var reference: ConnectionRef
    var mode: Int

    def __init__(out self, reference: ConnectionRef, mode: Int):
        self.reference = reference
        self.mode = mode

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.reference.pointer[].task = context.task
        var text = String("x") * (190 if self.mode == SMALL_BUFFER else 1)
        var i = 0
        while i < 8:
            var old = self.reference
            if not self.reference.pointer[].next_request():
                return TaskOutcome[Int].success(-801)
            self.reference = self.reference.request()
            if old.valid():
                return TaskOutcome[Int].success(-802)
            self.reference.pointer[].parser.head.version_minor = 1
            self.reference.pointer[].position = 0
            # Simulate already-buffered next input; the last response flushes.
            self.reference.pointer[].end = 0 if i == 7 else 1
            var writer = ResponseWriter(self.reference)
            if i == 1:
                if self.mode == CANCEL:
                    _ = context.worker[].cancel(context.task)
                elif self.mode == EXPIRE:
                    self.reference.pointer[].queued_deadline = 0
                elif self.mode == CLOSE:
                    _ = self.reference.pointer[].stream.close()
                elif self.mode == INVALID_NEXT:
                    var invalid = String("z") * 16385
                    var invalid_code = __await writer.send(
                        context, 200, invalid
                    )
                    _ = invalid^
                    if invalid_code != -101:
                        return TaskOutcome[Int].success(-803)
                    var flushed = __await writer.flush(context)
                    return TaskOutcome[Int].success(flushed)
            var code = __await writer.send(context, 200, text)
            if code:
                return TaskOutcome[Int].success(code)
            if (
                self.reference.pointer[].output.length
                > self.reference.pointer[].output.limit
            ):
                return TaskOutcome[Int].success(-804)
            if i == 0 and (
                self.reference.pointer[].queued_bytes == 0
                or self.reference.pointer[].worker[].bytes_written != 0
                or context.worker[].io.value().operation_records != 0
            ):
                return TaskOutcome[Int].success(-805)
            if i == 0 and self.mode == EXPLICIT_FLUSH:
                code = __await writer.flush(context)
                if code or self.reference.pointer[].queued_bytes:
                    return TaskOutcome[Int].success(-806)
            i += 1
        # Keep the owned text alive past every borrowed StringSpan await.
        _ = text^
        return TaskOutcome[Int].success(0)


def settings() -> Settings:
    var now = perf_counter_ns()
    return Settings(
        now + 10_000_000_000,
        now + 11_000_000_000,
        1_000_000_000,
        1_000_000_000,
        1_000_000_000,
        1_000_000_000,
    )


def count_responses(buffer: ByteBuffer, count: Int) -> Int:
    var found = 0
    for i in range(max(0, count - 8)):
        if range_equal(buffer._address(0), ByteRange(i, 9), "HTTP/1.1 "):
            found += 1
    return found


def check_send(
    mode: Int, expected: Int, responses: Int, writes: Int, budget: Int = 32
) raises:
    var ex = Executor[Int](real_time=True, operation_budget=budget)
    ex.enable_io()
    ex.worker[].io.value().metrics_enabled = True
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var owner = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(owner.ptr())
    )
    pointer[].active = 1
    var reference = ConnectionRef(stream, pointer, settings())
    if mode == SMALL_BUFFER:
        reference.pointer[].output.limit = 512
    var task = ex.spawn(SendJob(reference, mode))
    assert_true(ex.run())
    var result = ex.take_result(task)
    assert_true(result.is_success())
    assert_equal(result.take_value(), expected)
    assert_equal(ex.worker[].io.value().write_attempts, writes)
    # Flushes share one completed-operation allocation per connection.
    assert_equal(ex.worker[].io.value().operation_records, 1 if writes else 0)
    assert_true(not reference.pointer[].output.bytes.busy())
    if budget == 2:
        assert_true(ex.worker[].resumes >= 4)
    var buffer = ByteBuffer(8192)
    var received = recv(peer.fd(), buffer._address(0), buffer.size())
    if responses:
        assert_true(received > 0)
        assert_equal(count_responses(buffer, received), responses)
        assert_equal(pointer[].bytes_written, received)
        assert_equal(reference.pointer[].queued_bytes, 0)
        assert_equal(reference.pointer[].output.length, 0)
    else:
        assert_equal(received, 0 if mode == CLOSE else -EAGAIN)
        assert_equal(pointer[].bytes_written, 0)
    reference.pointer[].finish_connection()
    ex.close()
    # State and worker pointers used by the job remain owned through cleanup.
    _ = reference^
    _ = owner^
    _ = peer^
    _ = ex^


__async def unused_handler(
    request: Request,
    body: BodyReader,
    response: ResponseWriter,
    context: TaskContext[Int],
) -> Int:
    return -900


def test_admission_close_flushes_prefix() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    ex.worker[].io.value().metrics_enabled = True
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var owner = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(owner.ptr())
    )
    pointer[].active = 1
    var connection = Connection[unused_handler](stream, pointer, settings())
    var reference = connection.state
    var writer = ResponseWriter(reference)
    assert_equal(writer.prepare(200, 0, "text/plain"), 0)
    reference.pointer[].finished = True
    reference.pointer[].queued_bytes = reference.pointer[].output.length
    reference.pointer[].queued_deadline = reference.pointer[].write_deadline
    # No next request is admitted, but the complete earlier response is owed.
    reference.pointer[].settings.admission_deadline = 0
    var task = ex.spawn(connection^)
    assert_true(ex.run())
    var result = ex.take_result(task)
    assert_true(result.is_success())
    assert_equal(result.take_value(), 0)
    var buffer = ByteBuffer(1024)
    var received = recv(peer.fd(), buffer._address(0), buffer.size())
    assert_equal(count_responses(buffer, received), 1)
    assert_equal(recv(peer.fd(), buffer._address(0), buffer.size()), 0)
    assert_equal(pointer[].active, 0)
    assert_true(reference.pointer[].closed)
    assert_equal(ex.worker[].io.value().write_attempts, 1)
    ex.close()
    _ = reference^
    _ = owner^
    _ = peer^
    _ = ex^


def main() raises:
    check_send(0, 0, 8, 1)
    check_send(EXPLICIT_FLUSH, 0, 8, 2)
    check_send(CANCEL, ERR_CANCELLED, 0, 0)
    check_send(EXPIRE, ERR_TIMED_OUT, 0, 0)
    check_send(CLOSE, ERR_CLOSED, 0, 0)
    check_send(SMALL_BUFFER, 0, 8, 8)
    check_send(INVALID_NEXT, 0, 1, 1)
    check_send(0, 0, 8, 4, 2)
    test_admission_close_flushes_prefix()
    print(
        "PASS pipelined writes, bounds, generations, deadlines, cancellation"
        " and budget"
    )
