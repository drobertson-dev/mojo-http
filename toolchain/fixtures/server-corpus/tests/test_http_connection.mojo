"""Retained HTTP views, bounded reuse and response framing contracts."""

from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true, assert_false
from std.time import perf_counter_ns
from runtime.executor import Executor
from runtime.reactor import SourceId
from runtime.scheduling import TaskId
from net.tcp import TcpStream
from http.connection import (
    ConnectionRef,
    WorkerState,
    Settings,
    Request,
    BodyReader,
    ResponseWriter,
)
from http.parser import range_equal, ByteRange
from http.storage import BoundedBuffer


def test_buffer_growth() raises:
    var buffer = BoundedBuffer(17, initial=0)
    assert_true(buffer.byte(97))
    assert_equal(buffer.bytes.size(), 1)
    assert_true(buffer.append("bcd"))
    assert_equal(buffer.bytes.size(), 4)
    # The source is the very allocation being replaced. It stays live until
    # both the retained prefix and appended bytes have been copied.
    assert_true(buffer.append_raw(buffer.bytes._address(0), 4))
    assert_equal(buffer.bytes.size(), 8)
    assert_true(
        range_equal(buffer.bytes._address(0), ByteRange(0, 8), "abcdabcd")
    )
    assert_true(buffer.bytes._acquire())
    assert_false(buffer.append("x"))
    assert_false(buffer.byte(120))
    assert_equal(buffer.bytes.size(), 8)
    buffer.bytes._release()
    assert_true(buffer.append("123456789"))
    assert_equal(buffer.bytes.size(), 17)
    assert_equal(buffer.length, 17)
    assert_false(buffer.byte(120))
    assert_false(buffer.append("x"))
    var growths = buffer.growths
    buffer.clear()
    assert_true(buffer.append("reused"))
    assert_equal(buffer.growths, growths)
    assert_equal(buffer.bytes.size(), 17)


def test_growing_connection(executor: Executor[Int]) raises:
    var worker = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(worker.ptr())
    )
    var owner = state(pointer, executor)
    assert_equal(owner.pointer[].head.bytes.size(), 1024)
    assert_equal(owner.pointer[].output.bytes.size(), 1024)
    assert_true(owner.pointer[].next_request())
    var first = String("GET /hello HTTP/1.1\r\nHost: localhost\r\nX-Large: ")
    first += String("x") * 1500
    feed(owner, first)
    assert_equal(owner.pointer[].parse_head(), -100)
    assert_equal(owner.pointer[].head.growths, 1)
    feed(owner, String("y") * 1500 + "\r\n\r\n")
    assert_equal(owner.pointer[].parse_head(), 0)
    var request = Request(owner.request())
    var value = request.header_value(1)
    assert_true(value.equal(String("x") * 1500 + String("y") * 1500))
    var writer = ResponseWriter(owner.request())
    assert_equal(writer.prepare(200, 16384, "text/plain"), 0)
    var payload = String("z") * 16384
    assert_equal(writer.prepare_body(Int(payload.unsafe_ptr()), 16384, True), 0)
    var count = owner.pointer[].output.length
    assert_true(count > 16384)
    assert_true(
        range_equal(
            owner.pointer[].output.bytes._address(0),
            ByteRange(count - 16384, 16384),
            payload,
        )
    )
    assert_true(value.valid())
    var allocations = worker[].allocations
    var growths = owner.pointer[].head.growths + owner.pointer[].output.growths
    assert_equal(writer.prepare_finish(), 0)
    owner.pointer[].finish_connection()
    assert_equal(worker[].allocations, allocations + growths)
    assert_false(value.valid())
    _ = payload^
    _ = owner^
    _ = worker^


def feed(reference: ConnectionRef, text: StringSpan):
    for i in range(text.byte_length()):
        var bytes = text.as_bytes()
        _ = reference.pointer[].input.set(i, Int(bytes[i]))
    reference.pointer[].position = 0
    reference.pointer[].end = text.byte_length()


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


def state(
    worker: Pointer[WorkerState, MutUntrackedOrigin], executor: Executor[Int]
) -> ConnectionRef:
    worker[].active += 1
    return ConnectionRef(
        TcpStream(executor.worker, SourceId()), worker, settings()
    )


def test_coalesced_head_storage(executor: Executor[Int]) raises:
    var worker = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(worker.ptr())
    )
    var owner = state(pointer, executor)
    var head = String("GET /hello HTTP/1.1\r\nHost: localhost\r\nX: retained\r\n\r\n")
    var pipeline = head * 200
    feed(owner, pipeline)
    for i in range(200):
        assert_true(owner.pointer[].next_request())
        assert_equal(owner.pointer[].parse_head(), 0)
        assert_equal(owner.pointer[].position, (i + 1) * head.byte_length())
        assert_equal(owner.pointer[].head.length, head.byte_length())
        assert_true(Request(owner.request()).header_value(1).equal("retained"))
        # Unrelated pipelined bytes must not grow per-head storage.
        assert_equal(owner.pointer[].head.bytes.size(), 1024)
    var request = Request(owner.request())
    feed(owner, "overwritten network input")
    assert_true(request.path_is("/hello"))
    assert_true(request.header_value(1).equal("retained"))
    owner.pointer[].finish_connection()
    _ = pipeline^
    _ = head^
    _ = owner^
    _ = worker^


def test_large_body(executor: Executor[Int]) raises:
    var worker = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(worker.ptr())
    )
    var owner = state(pointer, executor)
    assert_true(owner.pointer[].next_request())
    var first = String(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length:"
        " 33000\r\n\r\n"
    )
    var prefix = first.byte_length()
    first += String("x") * (16384 - prefix)
    feed(owner, first)
    assert_equal(owner.pointer[].parse_head(), 0)
    var reader = BodyReader(owner.request())
    var one = reader.poll()
    assert_equal(one.n, 16384 - prefix)
    assert_equal(reader.poll().err, -100)
    var second = String("x") * 16384
    feed(owner, second)
    var two = reader.poll()
    assert_equal(two.n, 16384)
    assert_equal(reader.poll().err, -100)
    var tail_count = 33000 - one.n - two.n
    var tail = String("x") * tail_count
    tail += "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n"
    feed(owner, tail)
    var three = reader.poll()
    assert_equal(three.n, tail_count)
    assert_true(reader.poll().done)
    assert_equal(owner.pointer[].position, tail_count)
    assert_true(owner.pointer[].next_request())
    assert_equal(owner.pointer[].parse_head(), 0)
    assert_true(Request(owner.request()).path_is("/hello"))
    owner.pointer[].finish_connection()
    _ = owner^
    _ = worker^


def test_response_frames(executor: Executor[Int]) raises:
    var worker = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(worker.ptr())
    )
    var owner = state(pointer, executor)
    assert_true(owner.pointer[].next_request())
    feed(owner, "GET /stream HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert_equal(owner.pointer[].parse_head(), 0)
    var writer = ResponseWriter(owner.request())
    assert_equal(writer.prepare(200, -1, "text/plain"), 0)
    comptime ABC = "abc"
    assert_equal(writer.prepare_body(Int(ABC.ptr()), 3), 0)
    assert_true(
        range_equal(
            owner.pointer[].output.bytes._address(0),
            ByteRange(0, owner.pointer[].output.length),
            "3\r\nabc\r\n",
        )
    )
    assert_equal(writer.prepare_finish(), 0)
    assert_true(
        range_equal(
            owner.pointer[].output.bytes._address(0),
            ByteRange(0, owner.pointer[].output.length),
            "0\r\n\r\n",
        )
    )
    owner.pointer[].finished = True
    assert_true(writer.prepare_body(Int(ABC.ptr()), 3) != 0)
    assert_true(owner.pointer[].next_request())
    feed(owner, "HEAD /hello HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert_equal(owner.pointer[].parse_head(), 0)
    var head = ResponseWriter(owner.request())
    assert_equal(head.prepare(200, 6, "text/plain"), 0)
    var header_length = owner.pointer[].output.length
    assert_equal(head.prepare_body(Int(ABC.ptr()), 3, True), 0)
    assert_equal(owner.pointer[].output.length, header_length)
    assert_equal(head.prepare_finish(), 0)
    assert_equal(owner.pointer[].output.length, 0)
    owner.pointer[].finished = True
    assert_true(owner.pointer[].next_request())
    feed(owner, "GET /stream HTTP/1.0\r\n\r\n")
    assert_equal(owner.pointer[].parse_head(), 0)
    var old = ResponseWriter(owner.request())
    assert_equal(old.prepare(200, -1, "text/plain"), 0)
    assert_equal(owner.pointer[].response_kind, 3)
    assert_true(owner.pointer[].close_after)
    assert_equal(old.prepare_body(Int(ABC.ptr()), 3), 0)
    assert_equal(owner.pointer[].output.length, 3)
    assert_equal(old.prepare_finish(), 0)
    assert_equal(owner.pointer[].output.length, 0)
    owner.pointer[].finished = True
    assert_true(owner.pointer[].next_request())
    feed(owner, "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert_equal(owner.pointer[].parse_head(), 0)
    var short = ResponseWriter(owner.request())
    assert_equal(short.prepare(200, 4, "text/plain"), 0)
    assert_equal(short.prepare_body(Int(ABC.ptr()), 3), 0)
    assert_true(short.prepare_finish() != 0)
    assert_true(owner.pointer[].fatal)
    owner.pointer[].finish_connection()
    _ = owner^
    _ = worker^


def test_first_chunk(executor: Executor[Int]) raises:
    var worker = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(worker.ptr())
    )
    var owner = state(pointer, executor)
    assert_true(owner.pointer[].next_request())
    feed(
        owner,
        (
            "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length:"
            " 4\r\n\r\ndata"
        ),
    )
    assert_equal(owner.pointer[].parse_head(), 0)
    var reader = BodyReader(owner.request())
    var first = reader.poll()
    var writer = ResponseWriter(owner.request())
    assert_equal(writer.prepare_with_chunk(200, first, 4, "text/plain"), 0)
    var size = owner.pointer[].output.length
    assert_true(
        range_equal(
            owner.pointer[].output.bytes._address(0),
            ByteRange(size - 8, 8),
            "\r\n\r\ndata",
        )
    )
    assert_equal(owner.pointer[].response_sent, 4)
    # Once copied, completing the read invalidates the input view but leaves
    # the prepared output intact for its later transport lease.
    assert_true(reader.poll().done)
    assert_false(first.valid())
    assert_true(
        range_equal(
            owner.pointer[].output.bytes._address(0),
            ByteRange(size - 4, 4),
            "data",
        )
    )
    assert_true(owner.pointer[].next_request())
    var current = ResponseWriter(owner.request())
    assert_true(current.prepare_with_chunk(200, first, 4, "text/plain") != 0)
    assert_false(owner.pointer[].started)

    feed(
        owner,
        (
            "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding:"
            " chunked\r\n\r\n4\r\ndata\r\n0\r\n\r\n"
        ),
    )
    assert_equal(owner.pointer[].parse_head(), 0)
    var chunks = BodyReader(owner.request())
    var value = chunks.poll()
    assert_equal(value.n, 4)
    assert_equal(current.prepare_with_chunk(200, value, -1, "text/plain"), 0)
    size = owner.pointer[].output.length
    assert_true(
        range_equal(
            owner.pointer[].output.bytes._address(0),
            ByteRange(size - 9, 9),
            "4\r\ndata\r\n",
        )
    )
    assert_equal(current.prepare_finish(), 0)
    assert_true(
        range_equal(
            owner.pointer[].output.bytes._address(0),
            ByteRange(0, 5),
            "0\r\n\r\n",
        )
    )

    assert_true(owner.pointer[].next_request())
    feed(
        owner,
        (
            "HEAD /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length:"
            " 4\r\n\r\ndata"
        ),
    )
    assert_equal(owner.pointer[].parse_head(), 0)
    var head_reader = BodyReader(owner.request())
    var head_chunk = head_reader.poll()
    var head_writer = ResponseWriter(owner.request())
    assert_equal(
        head_writer.prepare_with_chunk(200, head_chunk, 4, "text/plain"), 0
    )
    size = owner.pointer[].output.length
    assert_true(
        range_equal(
            owner.pointer[].output.bytes._address(0),
            ByteRange(size - 4, 4),
            "\r\n\r\n",
        )
    )
    assert_equal(owner.pointer[].response_sent, 0)
    owner.pointer[].finish_connection()
    _ = owner^
    _ = worker^


def main() raises:
    var executor = Executor[Int]()
    test_buffer_growth()
    test_growing_connection(executor)
    test_large_body(executor)
    test_coalesced_head_storage(executor)
    test_response_frames(executor)
    test_first_chunk(executor)
    var worker = OwnedPointer(WorkerState())
    var pointer = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(worker.ptr())
    )
    var owner = state(pointer, executor)
    assert_true(owner.pointer[].next_request())
    feed(
        owner,
        (
            "POST /echo?q=1 HTTP/1.1\r\nHost: localhost\r\nContent-Length:"
            " 4\r\nX-Test: retained\r\n\r\ndataGET /hello HTTP/1.1\r\nHost:"
            " localhost\r\n\r\n"
        ),
    )
    assert_equal(owner.pointer[].parse_head(), 0)
    var request = Request(owner.request())
    var target = request.target()
    var header = request.header_value(2)
    assert_true(request.method().equal("POST"))
    assert_true(target.equal("/echo?q=1"))
    assert_true(header.equal("retained"))
    assert_true(request.header_name(2).equal("x-test", True))
    assert_equal(request.content_length(), 4)
    var body = BodyReader(owner.request())
    var chunk = body.poll()
    assert_equal(chunk.n, 4)
    assert_equal(chunk.get(0), 100)
    assert_false(chunk.done)
    var done = body.poll()
    assert_true(done.done)
    assert_false(chunk.valid())
    assert_equal(chunk.get(0), -1)
    assert_true(target.valid())
    var writer = ResponseWriter(owner.request())
    assert_equal(writer.prepare(200, 4, "text/plain"), 0)
    assert_true(writer.prepare(200, 4, "text/plain") != 0)
    comptime DATA = "data"
    assert_equal(writer.prepare_body(Int(DATA.ptr()), 4, True), 0)
    assert_equal(writer.prepare_finish(), 0)
    owner.pointer[].finished = True
    assert_true(owner.pointer[].complete_request())
    assert_equal(worker[].requests, 1)
    assert_true(owner.pointer[].next_request())
    assert_false(target.valid())
    assert_false(header.valid())
    assert_false(request.path_is("/hello"))
    assert_equal(target.get(0), -1)
    assert_true(writer.prepare_finish() != 0)
    assert_equal(owner.pointer[].parse_head(), 0)
    assert_true(Request(owner.request()).path_is("/hello"))
    var writer2 = ResponseWriter(owner.request())
    assert_true(writer2.prepare(200, 0, "text/plain\r\nInjected: yes") != 0)
    assert_false(owner.pointer[].started)
    assert_equal(writer2.prepare(204, 0, "text/plain"), 0)
    assert_equal(writer2.prepare_body(Int(DATA.ptr()), 4, True), 0)
    assert_equal(owner.pointer[].response_sent, 0)
    assert_equal(writer2.prepare_finish(), 0)
    assert_equal(owner.pointer[].output.length, 0)
    owner.pointer[].finish_connection()
    assert_equal(worker[].active, 0)
    assert_false(Request(owner.request()).path_is("/hello"))
    assert_true(writer2.prepare_finish() != 0)
    # Escaped handles remain safely invalid after the worker statistics owner is
    # gone; they retain only their closed connection/buffer/runtime state.
    _ = worker^
    assert_false(target.valid())
    assert_equal(target.get(0), -1)
    assert_true(body.poll().err != 0)
    _ = owner^
    _ = executor^
    assert_false(target.valid())
    print(
        "HTTP connection: bounded body/pipeline, stale views, writer contracts"
        " and closed-owner retention passed"
    )
