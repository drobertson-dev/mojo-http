# QUIC frames (`mojo_http/quic/frames.mojo`): each frame type read from its
# wire form, ACK ranges walked, the encodings and limits refused, and which
# frames each packet type may carry (RFC 9000 Table 3).

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.quic.frames import (
    ACK,
    ACK_ECN,
    CONNECTION_CLOSE,
    CONNECTION_CLOSE_APP,
    CRYPTO,
    FRAME_ENCODING_ERROR,
    HANDSHAKE_DONE,
    MAX_STREAMS_BIDI,
    NEW_CONNECTION_ID,
    NEW_TOKEN,
    PADDING,
    PATH_CHALLENGE,
    PING,
    PROTOCOL_VIOLATION,
    STREAM,
    Frame,
    frame_allowed,
    next_ack_range,
    read_frame,
)
from mojo_http.quic.packet import HANDSHAKE, INITIAL, ONE_RTT, ZERO_RTT


def unhex(text: StringSpan) -> List[UInt8]:
    var digits = List[Int]()
    for c in text.as_bytes():
        var v = Int(c)
        if v >= 48 and v <= 57:
            digits.append(v - 48)
        elif v >= 97 and v <= 102:
            digits.append(v - 87)
    var out = List[UInt8](capacity=len(digits) // 2)
    for i in range(len(digits) // 2):
        out.append(UInt8(digits[2 * i] * 16 + digits[2 * i + 1]))
    return out^


def read(b: List[UInt8], at: Int, mut f: Frame) -> Int:
    """By reference, so `b` lives through the call (runtime finding R3)."""
    return read_frame(Int(b.unsafe_ptr()), len(b), at, f)


def ranges(b: List[UInt8], f: Frame) -> String:
    """An ACK frame's ranges, largest first, as "hi-lo" pairs."""
    var largest = f.a
    var smallest = f.a - f.first_range
    var s = String(largest, "-", smallest)
    var at = f.data
    for _ in range(f.c):
        if not next_ack_range(Int(b.unsafe_ptr()), len(b), at, largest, smallest):
            return s + " BAD"
        s += String(" ", largest, "-", smallest)
    return s^


def test_padding_ping_and_done() raises:
    var b = unhex("000000011e")
    var f = Frame.empty()
    assert_equal(read(b, 0, f), 3)
    assert_true(f.type == PADDING and f.a == 3)
    assert_equal(read(b, 3, f), 4)
    assert_equal(f.type, PING)
    assert_equal(read(b, 4, f), 5)
    assert_equal(f.type, HANDSHAKE_DONE)
    assert_equal(read(b, 5, f), -FRAME_ENCODING_ERROR)  # past the end


def test_acks() raises:
    var f = Frame.empty()
    var one = unhex("0205000002")
    assert_equal(read(one, 0, f), 5)
    assert_true(f.type == ACK and f.a == 5 and f.c == 0)
    assert_equal(ranges(one, f), "5-3")
    var three = unhex("020a0002010001 0100")
    assert_equal(read(three, 0, f), len(three))
    assert_equal(ranges(three, f), "10-9 7-6 3-3")
    var ecn = unhex("0305000000010203")
    assert_equal(read(ecn, 0, f), 8)
    assert_true(f.type == ACK_ECN and f.ect0 == 1 and f.ect1 == 2 and f.ce == 3)
    # A first range past zero, a gap past zero, cut short.
    assert_equal(read(unhex("0202000005"), 0, f), -FRAME_ENCODING_ERROR)
    assert_equal(read(unhex("02020001000500"), 0, f), -FRAME_ENCODING_ERROR)
    assert_equal(read(unhex("020a000201"), 0, f), -FRAME_ENCODING_ERROR)


def test_crypto_stream_and_tokens() raises:
    var f = Frame.empty()
    var crypto = unhex("060004deadbeef")
    assert_equal(read(crypto, 0, f), 7)
    assert_true(f.type == CRYPTO and f.a == 0 and f.data == 3 and f.data_len == 4)
    assert_equal(read(unhex("060004dead"), 0, f), -FRAME_ENCODING_ERROR)
    var stream = unhex("0f040503616263")
    assert_equal(read(stream, 0, f), 7)
    assert_true(f.type == STREAM and f.a == 4 and f.b == 5 and f.data == 4 and f.data_len == 3 and f.fin)
    var to_end = unhex("0800616263")
    assert_equal(read(to_end, 0, f), 5)
    assert_true(f.a == 0 and f.b == 0 and f.data_len == 3 and not f.fin)
    var token = unhex("0703aabbcc")
    assert_equal(read(token, 0, f), 5)
    assert_true(f.type == NEW_TOKEN and f.data_len == 3)
    assert_equal(read(unhex("0700"), 0, f), -FRAME_ENCODING_ERROR)  # empty token


def test_connection_ids_paths_and_closes() raises:
    var f = Frame.empty()
    var cid = unhex("1801000811223344556677880102030405060708090a0b0c0d0e0f10")
    assert_equal(read(cid, 0, f), len(cid))
    assert_true(f.type == NEW_CONNECTION_ID and f.a == 1 and f.b == 0 and f.data == 4 and f.data_len == 8 and f.token == 12)
    var retires_ahead = unhex("1801020811223344556677880102030405060708090a0b0c0d0e0f10")
    assert_equal(read(retires_ahead, 0, f), -FRAME_ENCODING_ERROR)
    var empty_cid = unhex("180100000102030405060708090a0b0c0d0e0f10")
    assert_equal(read(empty_cid, 0, f), -FRAME_ENCODING_ERROR)
    var challenge = unhex("1a0102030405060708")
    assert_equal(read(challenge, 0, f), 9)
    assert_true(f.type == PATH_CHALLENGE and f.data == 1)
    var close = unhex("1c0a0603616263")
    assert_equal(read(close, 0, f), 7)
    assert_true(f.type == CONNECTION_CLOSE and f.a == 10 and f.b == 6 and f.data_len == 3)
    var app = unhex("1d0000")
    assert_equal(read(app, 0, f), 3)
    assert_true(f.type == CONNECTION_CLOSE_APP and f.data_len == 0)


def test_limits_and_encodings() raises:
    var f = Frame.empty()
    assert_equal(read(unhex("1240"), 0, f), -FRAME_ENCODING_ERROR)  # cut short
    var most = unhex("12d000000000000000")  # 2^60 streams: the most allowed
    assert_equal(read(most, 0, f), 9)
    assert_true(f.type == MAX_STREAMS_BIDI and f.a == 1 << 60)
    assert_equal(read(unhex("12d000000000000001"), 0, f), -FRAME_ENCODING_ERROR)
    assert_equal(read(unhex("4001"), 0, f), -PROTOCOL_VIOLATION)  # PING in two bytes
    assert_equal(read(unhex("1f"), 0, f), -FRAME_ENCODING_ERROR)  # not a v1 type
    assert_equal(read(unhex("30"), 0, f), -FRAME_ENCODING_ERROR)  # DATAGRAM: not offered


def test_frames_by_packet_type() raises:
    assert_true(frame_allowed(CRYPTO, INITIAL) and frame_allowed(CRYPTO, HANDSHAKE))
    assert_true(frame_allowed(ACK, HANDSHAKE) and frame_allowed(PADDING, INITIAL))
    assert_false(frame_allowed(STREAM, INITIAL))
    assert_false(frame_allowed(CONNECTION_CLOSE_APP, HANDSHAKE))
    assert_true(frame_allowed(STREAM, ZERO_RTT))
    assert_false(frame_allowed(ACK, ZERO_RTT) or frame_allowed(CRYPTO, ZERO_RTT))
    assert_true(frame_allowed(STREAM, ONE_RTT) and frame_allowed(ACK, ONE_RTT))
    assert_false(frame_allowed(HANDSHAKE_DONE, ONE_RTT) or frame_allowed(NEW_TOKEN, ONE_RTT))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
