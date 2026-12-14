# HTTP/3's client unidirectional streams, with bytes arriving in pieces.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.h3.frames import (
    H3_CLOSED_CRITICAL_STREAM,
    H3_EXCESSIVE_LOAD,
    H3_FRAME_ERROR,
    H3_FRAME_UNEXPECTED,
    H3_GOAWAY,
    H3_ID_ERROR,
    H3_MAX_PUSH_ID,
    H3_SETTINGS,
    H3_STREAM_CREATION_ERROR,
    put_frame_header,
    put_varint_buf,
)
from mojo_http.h3.server import H3Conn, H3Stream, _read_uni
from mojo_http.http.buffer import ByteBuf
from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.conn import QuicConn
from mojo_http.tls.session import TlsConfig


def _read(name: String) raises -> String:
    with open(String("tests/tls/data/", name), "r") as f:
        return f.read()


def _quic(config: Int) raises -> QuicConn:
    var id = List[UInt8](length=8, fill=1)
    return QuicConn(config, id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)


def _feed(mut h: H3Conn, mut q: QuicConn, mut s: H3Stream, bytes: ByteBuf, fin: Bool = False) raises -> Int:
    var i = -1
    assert_equal(q._open_client_stream(s.id, i), 0)
    assert_true(i >= 0)
    var start = q.streams[i].recv.highest
    var limit = q.streams[i].recv_limit
    assert_equal(q.streams[i].recv.insert(start, bytes.read_ptr(), bytes.readable(), fin, limit), 0)
    return _read_uni(
        Pointer(to=h).unsafe_origin_cast[MutUntrackedOrigin](),
        Pointer(to=q).unsafe_origin_cast[MutUntrackedOrigin](),
        i,
        Pointer(to=s).unsafe_origin_cast[MutUntrackedOrigin](),
    )


def _bytes(text: StringSpan) -> ByteBuf:
    var b = ByteBuf(0)
    b.append_str(text)
    return b^


def test_unknown_frames_do_not_need_a_buffer() raises:
    var config = TlsConfig(_read("test_ecdsa_cert.pem"), _read("test_ecdsa_key.pem"), "\x04alpn")
    var q = _quic(Int(Pointer(to=config)))
    var h = H3Conn(0, 0)
    var s = H3Stream(2, 0, 0)
    var b = _bytes("\x00\x04\x00")  # control stream, empty SETTINGS
    put_frame_header(b, 0x21, 32768)
    assert_equal(_feed(h, q, s, b), 0)
    assert_true(h.have_settings)
    var cap = s.block.cap
    assert_equal(cap, 0)
    var chunk = ByteBuf(1024)
    for _ in range(1024):
        chunk.append_byte(0)
    for _ in range(32):
        assert_equal(_feed(h, q, s, chunk), 0)
        assert_equal(s.block.cap, cap)
        assert_equal(q.stream_readable(0), 0)
    # A split control frame immediately follows the skipped payload.
    assert_equal(_feed(h, q, s, _bytes("\x0d\x02\x40")), 0)
    assert_equal(h.max_push_id, -1)
    assert_equal(_feed(h, q, s, _bytes("\x7b")), 0)
    assert_equal(h.max_push_id, 123)
    b.clear()
    put_frame_header(b, 0x21, (1 << 62) - 1)
    assert_equal(_feed(h, q, s, b), 0)
    assert_equal(s.frame_left, (1 << 62) - 1)
    assert_equal(s.block.readable(), 0)
    _ = config^


def test_push_ids_and_control_errors() raises:
    var config = TlsConfig(_read("test_ecdsa_cert.pem"), _read("test_ecdsa_key.pem"), "\x04alpn")
    for t in [H3_MAX_PUSH_ID, H3_GOAWAY]:
        var q = _quic(Int(Pointer(to=config)))
        var h = H3Conn(0, 0)
        var s = H3Stream(2, 0, 0)
        assert_equal(_feed(h, q, s, _bytes("\x00\x04\x00")), 0)
        var ids = [1, 1, 2 if t == H3_MAX_PUSH_ID else 0, 1]
        for k in range(len(ids)):
            var b = ByteBuf(0)
            put_frame_header(b, t, 1)
            put_varint_buf(b, ids[k])
            assert_equal(_feed(h, q, s, b), H3_ID_ERROR if k == 3 else 0)
    var q = _quic(Int(Pointer(to=config)))
    var h = H3Conn(0, 0)
    var s = H3Stream(2, 0, 0)
    assert_equal(_feed(h, q, s, _bytes("\x00\x04\x00\x03\x01\x00")), H3_ID_ERROR)
    _ = config^


def test_control_stream_limits_and_lifetime() raises:
    var config = TlsConfig(_read("test_ecdsa_cert.pem"), _read("test_ecdsa_key.pem"), "\x04alpn")
    var q = _quic(Int(Pointer(to=config)))
    var h = H3Conn(0, 0)
    var s = H3Stream(2, 0, 0)
    var b = _bytes("\x00")
    put_frame_header(b, H3_SETTINGS, 16385)
    assert_equal(_feed(h, q, s, b), H3_EXCESSIVE_LOAD)
    assert_equal(s.block.cap, 0)
    for code in [H3_FRAME_ERROR, H3_FRAME_UNEXPECTED, H3_CLOSED_CRITICAL_STREAM, H3_STREAM_CREATION_ERROR]:
        var other = _quic(Int(Pointer(to=config)))
        var hc = H3Conn(0, 0)
        var first = H3Stream(2, 0, 0)
        assert_equal(_feed(hc, other, first, _bytes("\x00\x04\x00")), 0)
        if code == H3_FRAME_ERROR:
            assert_equal(_feed(hc, other, first, _bytes("\x0d\x02\x01\x02")), code)
        elif code == H3_FRAME_UNEXPECTED:
            assert_equal(_feed(hc, other, first, _bytes("\x04\x00")), code)
        elif code == H3_CLOSED_CRITICAL_STREAM:
            assert_equal(_feed(hc, other, first, _bytes("\x40"), True), code)
        else:
            var second = H3Stream(6, 0, 0)
            assert_equal(_feed(hc, other, second, _bytes("\x00")), code)
    _ = config^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
