"""Final-handle reuse, owner release, bounded storage and late cache shutdown."""
from std.collections import List
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true, assert_false
from runtime.executor import Executor, TaskContext
from runtime.scheduling import TaskId
from platform.socket import socket_pair
from net.tcp import TcpStream
from http.connection import ConnectionRef, WorkerState, Settings
from http.storage import BoundedBuffer
from http.h2.hpack import Field
from http.parser import COMPLETE
from http_app.core import (
    ControlPool,
    Ref,
    Request,
    Response,
    Options,
    response_header_bytes,
    byte_view,
    map_output,
    ERR_CLOSED,
    ERR_CANCELLED,
    MAX_CACHED_CONTROLS,
    MAX_CACHED_CONTROL_BYTES,
)


def options() -> Options:
    return Options(1_048_576, 1_000_000_000, 0, 1_000_000_000)


def test_final_handle_and_reset() raises:
    var ex = Executor[Int]()
    var context = TaskContext(ex.worker, TaskId())
    var pool = ControlPool()
    var old = pool.acquire(context, options(), 1)
    var old_address = Int(old.p)
    var req = Request(old)
    var res = Response(old)
    old.p[].active = False
    _ = old^
    for _ in range(1000):
        var current = pool.acquire(context, options(), 2)
        assert_true(Int(current.p) != old_address)
        assert_equal(current.p[].status, 200)
        assert_equal(current.p[].declared_length, -1)
        assert_false(current.p[].observing)
        assert_equal(current.p[].response.length, 0)
        assert_equal(current.p[].response_field_count, 0)
        assert_false(current.p[].committed)
        assert_equal(current.p[].api_route, 0)
        assert_equal(current.p[].api_overrides, 0)
        assert_equal(current.p[].api_uploads, 0)
        assert_false(current.p[].await_response_flush)
        current.p[].status = 418
        current.p[].declared_length = 999
        current.p[].committed = True
        current.p[].await_response_flush = True
        current.p[].api_route = 123
        current.p[].api_overrides = 456
        current.p[].api_uploads = 789
        _ = current.p[].response.append("discard me")
        current.p[].response_field_count = 1
        assert_false(req.is_live())
        assert_true(req.context().cancelled())
        res.status(599)
        res.text("stale write")
        assert_equal(current.p[].status, 418)
        _ = current^
    assert_equal(pool.p[].count, 1)
    _ = res^
    _ = req^
    assert_equal(pool.p[].count, 2)
    var reused = pool.acquire(context, options(), 3)
    assert_equal(Int(reused.p), old_address)
    _ = reused^
    assert_equal(ex.worker[].references, 2)  # Executor and context only.
    _ = pool^
    _ = context^
    ex.close()


def test_connection_and_header_reuse() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var context = TaskContext(ex.worker, TaskId())
    var worker = OwnedPointer(WorkerState())
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var socket = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var native = ConnectionRef(
        socket,
        worker.ptr().unsafe_origin_cast[MutUntrackedOrigin](),
        Settings(0, 0, 1, 1, 1, 1),
    )
    var pool = ControlPool()
    var first = pool.acquire(context, options(), 1)
    var address = Int(first.p)
    first.p[].h1 = native
    var response = Response(first)
    response.text(-9223372036854775807 - 1)
    assert_equal(first.p[].response.length, 20)
    assert_equal(first.p[].response.bytes.get(0), 45)
    response.header("Content-Length", "20")
    response.header("X-Rejected", "  old  ")
    response.header("X-First", "old")
    response.header("X-Second", "must disappear")
    assert_equal(
        String(unsafe_from_utf8=response_header_bytes(first)),
        "x-first: old\r\nx-second: must disappear\r\n",
    )
    var retained_capacity = first.p[].response_fields[0].name.capacity()
    _ = response^
    _ = first^
    assert_equal(native.pointer[].refs, 1)
    var cached = pool.p[].head.value()
    assert_false(Bool(cached[].context))
    assert_false(Bool(cached[].h1))
    assert_false(Bool(cached[].h2))
    var second = pool.acquire(context, options(), 2)
    assert_equal(Int(second.p), address)
    assert_equal(
        second.p[].response_fields[0].name.capacity(), retained_capacity
    )
    second.p[].h1 = native
    var next = Response(second)
    next.header("X-New", "yes")
    assert_equal(
        String(unsafe_from_utf8=response_header_bytes(second)), "x-new: yes\r\n"
    )
    assert_equal(second.p[].response_field_count, 1)
    var raw: Array[UInt8, 3] = [97, 233, 98]
    next.header_bytes("X-Raw", byte_view(Int(raw.unsafe_ptr()), 3))
    raw[1] = 99
    assert_equal(second.p[].response_fields[1].value[1], UInt8(233))
    for reserved in ["Content-Length", "Trailer", "TE"]:
        next.header_bytes(reserved, byte_view(Int(raw.unsafe_ptr()), 3))
    assert_equal(second.p[].response_field_count, 2)
    second.p[].committed = True
    next.header_bytes("X-Late", byte_view(Int(raw.unsafe_ptr()), 3))
    assert_equal(second.p[].response_field_count, 2)
    _ = raw^
    _ = next^
    _ = second^
    assert_equal(native.pointer[].refs, 1)
    _ = pool^
    _ = native^
    _ = socket^
    _ = peer^
    _ = worker^
    _ = context^
    ex.close()


def test_bounds() raises:
    var ex = Executor[Int]()
    var context = TaskContext(ex.worker, TaskId())
    var pool = ControlPool()
    var refs = List[Ref]()
    for i in range(MAX_CACHED_CONTROLS + 16):
        refs.append(pool.acquire(context, options(), i))
    refs.clear()
    assert_equal(pool.p[].count, MAX_CACHED_CONTROLS)
    assert_equal(pool.p[].refs, 1)
    assert_equal(ex.worker[].references, 2)
    var large = pool.acquire(context, options(), 1)
    large.p[].body = BoundedBuffer(MAX_CACHED_CONTROL_BYTES + 1)
    large.p[].response_fields.append(Field("x", "sensitive"))
    _ = large^
    var clean = pool.acquire(context, options(), 2)
    assert_equal(clean.p[].body.bytes.size(), 0)
    assert_equal(clean.p[].response.bytes.size(), 0)
    assert_equal(len(clean.p[].response_fields), 0)
    _ = clean^
    var accumulated = pool.acquire(context, options(), 3)
    for _ in range(40):
        var field = Field()
        field.value.reserve(1024)
        accumulated.p[].response_fields.append(field^)
    _ = accumulated^
    var bounded = pool.acquire(context, options(), 4)
    assert_equal(len(bounded.p[].response_fields), 0)
    _ = bounded^
    pool.close()
    assert_equal(pool.p[].count, 0)
    assert_false(Bool(pool.p[].head))
    assert_equal(ex.worker[].references, 2)
    _ = pool^
    _ = context^
    ex.close()


def test_pool_owner_before_escaped_handle() raises:
    var ex = Executor[Int]()
    var context = TaskContext(ex.worker, TaskId())
    var pool = ControlPool()
    var escaped = pool.acquire(context, options(), 1)
    var pool_address = pool.p
    escaped.p[].active = False
    _ = pool^
    # Escaped control owns the remaining pool reference after Local is gone.
    assert_true(pool_address[].closed)
    assert_equal(pool_address[].refs, 1)
    ex.close()
    assert_true(Request(escaped).context().cancelled())
    _ = escaped^
    assert_equal(ex.worker[].references, 2)
    _ = context^
    _ = ex^


def test_views_and_websocket_preflight() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var context = TaskContext(ex.worker, TaskId())
    var worker = OwnedPointer(WorkerState())
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var socket = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var native = ConnectionRef(
        socket,
        worker.ptr().unsafe_origin_cast[MutUntrackedOrigin](),
        Settings(0, 0, 1, 1, 1, 1),
    )
    var pool = ControlPool()
    var current = pool.acquire(context, options(), 1)
    current.p[].h1 = native
    var req = Request(current)
    var ws = Response(current).websocket()
    var targets: List[String] = [
        "http://example.test",
        "https://example.test?q=%2F",
        "http://[::1]:80/a%2Fb?x=1",
    ]
    var paths: List[String] = ["/", "/", "/a%2Fb"]
    var queries: List[String] = ["", "q=%2F", "x=1"]
    for i in range(len(targets)):
        native.pointer[].parser.reset()
        native.pointer[].head.clear()
        _ = native.pointer[].head.append(
            String(
                "GET ", targets[i], " HTTP/1.1\r\nHost: example.test\r\n\r\n"
            )
        )
        assert_equal(
            native.pointer[]
            .parser.parse(
                native.pointer[].head.bytes._address(0),
                native.pointer[].head.length,
            )
            .status,
            COMPLETE,
        )
        assert_equal(String(req.target()), targets[i])
        assert_equal(String(req.path()), paths[i])
        assert_equal(String(req.query()), queries[i])
    native.pointer[].parser.reset()
    native.pointer[].head.clear()
    _ = native.pointer[].head.append(
        "GET / HTTP/1.1\r\nHost: example.test\r\nConnection:"
        " Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key:"
        " dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version:"
        " 13\r\nSec-WebSocket-Protocol: chat, echo\r\nSec-WebSocket-Protocol:"
        " json\r\n\r\n"
    )
    assert_equal(
        native.pointer[]
        .parser.parse(
            native.pointer[].head.bytes._address(0),
            native.pointer[].head.length,
        )
        .status,
        COMPLETE,
    )
    assert_equal(ws.check(), 0)
    var offered = ws.offered()
    assert_equal(len(offered), 3)
    assert_equal(offered[0], "chat")
    assert_equal(offered[1], "echo")
    assert_equal(offered[2], "json")
    assert_false(current.p[].committed)
    assert_false(Bool(current.p[].ws))
    worker[].draining = True
    assert_equal(ws.check(), 503)
    worker[].draining = False
    # Peer departure requests task cancellation too. A writer must still see
    # connection loss regardless of whether the observer or write wakes first.
    assert_equal(map_output(current, ERR_CANCELLED), ERR_CANCELLED)
    native.pointer[].peer_departed = True
    assert_equal(map_output(current, ERR_CANCELLED), ERR_CLOSED)
    native.pointer[].settings.admission_deadline = 0x7FFFFFFFFFFFFFFF
    assert_true(native.pointer[].next_request())
    assert_false(native.pointer[].peer_departed)
    assert_equal(map_output(current, ERR_CANCELLED), ERR_CANCELLED)
    current.p[].active = False
    assert_equal(req.path().byte_length(), 0)
    assert_equal(req.query().byte_length(), 0)
    assert_equal(ws.check(), -2)
    assert_equal(len(ws.offered()), 0)
    # The owned offer list survives the request/head it came from.
    native.pointer[].head.clear()
    assert_equal(offered[2], "json")
    _ = ws^
    _ = req^
    _ = current^
    _ = pool^
    _ = native^
    _ = socket^
    _ = peer^
    _ = worker^
    _ = context^
    ex.close()


def main() raises:
    test_views_and_websocket_preflight()
    test_final_handle_and_reset()
    test_connection_and_header_reuse()
    test_bounds()
    test_pool_owner_before_escaped_handle()
    print(
        "PASS final-handle control reuse, header reset, bounded cache, owner"
        " release and late drop"
    )
