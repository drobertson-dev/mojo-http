"""S3 admission at a precise drain boundary, including kernel-queued input."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns, sleep
from platform.socket import socket_pair, send, recv, shutdown
from runtime.executor import Executor, TaskContext
from runtime.resources import ResourceRegistry
from http.connection import (
    Connection,
    WorkerState,
    Settings,
    Request,
    BodyReader,
    ResponseWriter,
)
from net.tcp import TcpStream


__async def handler(
    request: Request,
    body: BodyReader,
    response: ResponseWriter,
    context: TaskContext[Int],
) -> Int:
    _ = request
    _ = body
    if not __await context.sleep_until(perf_counter_ns() + 5_000_000):
        return -1
    return __await response.send(context, 200, "finished")


def write(fd: Int, text: StringSpan) raises:
    assert_equal(
        send(fd, Int(text.as_bytes().unsafe_ptr()), text.byte_length()),
        text.byte_length(),
    )


def check(mode: Int, natural: Bool = False) raises:
    # 0: idle then late input; 1: partial head; 2: unread kernel input;
    # 3: a handler active with more pipelined input already buffered.
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var socket = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var owner = OwnedPointer(WorkerState())
    var worker = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    worker[].active = 1
    var now = perf_counter_ns()
    var connection = Connection[handler](
        socket,
        worker,
        Settings(
            now + (50_000_000 if natural else 5_000_000_000),
            now + 6_000_000_000,
            1_000_000_000,
            1_000_000_000,
            1_000_000_000,
            1_000_000_000,
        ),
    )
    var reference = connection.state
    var request = String("GET / HTTP/1.1\r\nHost: t\r\n\r\n")
    if mode == 1:
        write(peer.fd(), "GET / HTTP/1.1\r\nHost: t\r\n")
    elif mode == 3:
        write(peer.fd(), request + request + request)
    var root = ex.spawn(connection^)
    _ = ex.turn(perf_counter_ns(), 1)
    assert_true(Bool(ex.wait_token(root)))
    assert_equal(len(worker[].drain_connections), 1)
    if mode == 2:
        # No executor poll occurs between this send and the drain callback.
        write(peer.fd(), request + request + request)
    if natural:
        sleep(0.08)
    WorkerState.begin_drain(worker, perf_counter_ns() + 1_000_000_000)
    assert_equal(len(worker[].drain_connections), 0)
    if mode == 0:
        write(peer.fd(), request)
    elif mode == 1:
        write(peer.fd(), String("\r\n") + request)
    assert_equal(shutdown(peer.fd()), 0)
    assert_true(ex.run())
    var result = root.take_result()
    assert_true(result.is_success())
    var wire = Array[UInt8, 4096](fill=0)
    var n = recv(peer.fd(), Int(wire.unsafe_ptr()), 4096)
    assert_true(n >= 0)
    var success = False
    var ok_marker = String("200 OK\r\n")
    for i in range(max(0, n - ok_marker.byte_length() + 1)):
        var matches = True
        for j in range(ok_marker.byte_length()):
            matches = (
                matches
                and wire[i + j] == ok_marker.unsafe_ptr()[unsafe_offset=j]
            )
        success = success or matches
    assert_true(mode == 0 or success)
    var responses = 0
    var connection_close = False
    var marker = String("HTTP/1.1 ")
    var close_marker = String("Connection: close\r\n")
    for i in range(n):
        if i + marker.byte_length() <= n:
            var matches = True
            for j in range(marker.byte_length()):
                matches = (
                    matches
                    and wire[i + j] == marker.unsafe_ptr()[unsafe_offset=j]
                )
            responses += Int(matches)
        if i + close_marker.byte_length() <= n:
            var matches = True
            for j in range(close_marker.byte_length()):
                matches = (
                    matches
                    and wire[i + j]
                    == close_marker.unsafe_ptr()[unsafe_offset=j]
                )
            connection_close = connection_close or matches
    assert_equal(responses, 0 if mode == 0 else 1)
    assert_equal(worker[].requests, 0 if mode == 0 else 1)
    assert_true(mode == 0 or connection_close)
    assert_equal(worker[].active, 0)
    assert_true(not reference.valid())
    ex.close()
    _ = wire^
    _ = peer^
    _ = reference^
    _ = owner^


def main() raises:
    for mode in range(4):
        check(mode)
        check(mode, True)
    print(
        "PASS S3: partial head, kernel-queued first request, pipeline discard, idle late input refused"
    )
