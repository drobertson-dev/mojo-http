# HTTP/3 framing (`mojo_http/h3/frames.mojo`): frame headers, this server's
# SETTINGS read back, and the settings HTTP/3 refuses.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.h3.frames import (
    H3_FRAME_ERROR,
    H3_HEADERS,
    H3_SETTINGS,
    H3_SETTINGS_ERROR,
    H3Settings,
    frame_header,
    is_http2_frame,
    put_frame_header,
    put_settings,
    read_settings,
)
from mojo_http.http.buffer import ByteBuf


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


def settings_of(b: List[UInt8], mut s: H3Settings) -> Int:
    return read_settings(Int(b.unsafe_ptr()), len(b), s)


def test_frame_headers() raises:
    var out = ByteBuf(64)
    put_frame_header(out, H3_HEADERS, 300)
    var t = 0
    var n = 0
    assert_equal(frame_header(out.read_ptr(), out.readable(), t, n), 3)  # 01, then 300 in two bytes
    assert_true(t == H3_HEADERS and n == 300)
    assert_equal(frame_header(out.read_ptr(), 2, t, n), 0)  # cut short
    assert_true(is_http2_frame(0x09) and not is_http2_frame(H3_SETTINGS))
    _ = out^  # alive through the reads of its address (runtime finding R3)


def test_settings() raises:
    var out = ByteBuf(64)
    put_settings(out, 65536)
    var t = 0
    var n = 0
    var k = frame_header(out.read_ptr(), out.readable(), t, n)
    assert_equal(t, H3_SETTINGS)
    var s = H3Settings()
    assert_equal(read_settings(out.read_ptr() + k, n, s), 0)
    _ = out^  # alive through the reads of its address (runtime finding R3)
    assert_equal(s.max_field_section_size, 65536)
    assert_equal(s.qpack_max_table_capacity, 0)
    assert_equal(s.enable_connect_protocol, 1)  # RFC 9220: WebSockets
    # A client's: table capacity 4096, 16 blocked streams, and a grease
    # setting (0x1f * 1 + 0x21 = 0x40, two bytes).
    assert_equal(settings_of(unhex("0150000710404000"), s), 0)
    assert_equal(s.qpack_max_table_capacity, 4096)
    assert_equal(s.qpack_blocked_streams, 16)
    assert_equal(settings_of(unhex("0201"), s), H3_SETTINGS_ERROR)  # HTTP/2's ENABLE_PUSH
    assert_equal(settings_of(unhex("06100610"), s), H3_SETTINGS_ERROR)  # repeated
    assert_equal(settings_of(unhex("0640"), s), H3_FRAME_ERROR)  # cut short
    assert_equal(settings_of(unhex("0801"), s), 0)
    assert_equal(s.enable_connect_protocol, 1)
    assert_equal(settings_of(unhex("0802"), s), H3_SETTINGS_ERROR)  # ENABLE_CONNECT_PROTOCOL is 0 or 1


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
