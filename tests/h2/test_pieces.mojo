"""Account for partial file payloads on either side of a TLS record."""

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.h2.server import H2, _ext_add, _ext_clear, _flush_pieces
from mojo_http.http import Router, ServerConfig
from mojo_http.http.app import _resolve
from mojo_http.http.buffer import ByteBuf, bytes_equal, copy_bytes
from mojo_http.http.server import Conn, ServerCtx
from mojo_http.http.shared import shared_bytes, shared_new, shared_release
from mojo_http.net.transport import TcpTransport, transport_ops, WANT_WRITE


@fieldwise_init
struct _Sink(Movable):
    var bytes: ByteBuf
    var paused: Bool


def _room(state: Int) -> Int:
    return 5


def _take(src: Int, gen: Int, state: Int, pieces: Int, count: Int, n: Int) -> Int:
    # Accept one record at a time, blocking before the next.
    var sink = Pointer[_Sink, MutUntrackedOrigin](unsafe_from_address=state)
    if sink[].paused:
        sink[].paused = False
        return WANT_WRITE
    sink[].paused = True
    var p = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=pieces)
    for i in range(count):
        sink[].bytes.append(p[unsafe_offset=2 * i], p[unsafe_offset=2 * i + 1])
    return n


def test_record_starts_and_ends_in_different_files() raises:
    var sink = _Sink(ByteBuf(16), False)
    var tx = transport_ops[TcpTransport]()
    tx.record_room = _room
    tx.send_pieces = _take
    var ctx = ServerCtx(0, _resolve[Router], ServerConfig.default(), 0, tx, 0, 0)
    var c = Conn(0, 0, Int(Pointer(to=ctx)), Int(Pointer(to=sink)))
    var state = H2(Int(Pointer(to=c)), 0, 0, 0)
    var h = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()

    # Two file payloads between bytes in the ordinary output buffer.
    # The queue owns the last reference to each.
    var a = shared_new(7)
    var b = shared_new(5)
    copy_bytes(shared_bytes(a), Int("bcdefgh".ptr()), 7)
    copy_bytes(shared_bytes(b), Int("jklmn".ptr()), 5)
    c.out.append_str("a")
    _ext_add(h, shared_bytes(a), 7, a)
    shared_release(a)
    c.out.append_str("i")
    _ext_add(h, shared_bytes(b), 5, b)
    shared_release(b)
    c.out.append_str("op")
    assert_equal(h[].ext_bytes, 12)

    assert_equal(_flush_pieces(h), WANT_WRITE)  # abcde
    assert_equal(h[].ext_bytes, 8)
    assert_equal(c.out.readable(), 3)
    assert_equal(_flush_pieces(h), WANT_WRITE)  # fghij
    assert_equal(h[].ext_bytes, 4)
    assert_equal(c.out.readable(), 2)
    assert_equal(_flush_pieces(h), 1)  # klmno
    assert_equal(h[].ext_bytes, 0)
    assert_equal(c.out.readable(), 1)
    assert_true(bytes_equal(c.out.read_ptr(), Int("p".ptr()), 1))
    assert_equal(sink.bytes.readable(), 15)
    assert_true(bytes_equal(sink.bytes.read_ptr(), Int("abcdefghijklmno".ptr()), 15))
    _ext_clear(h)
    _ = state^
    _ = c^
    _ = ctx^
    _ = sink^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
