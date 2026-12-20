# QUIC's variable-length integers and packet headers
# (`mojo_http/quic/packet.mojo`): RFC 9000 A.1's integers, and the headers
# of RFC 9001 Appendix A's packets (client and server Initial, Retry), a
# coalesced datagram, a short header, Version Negotiation, and malformed
# headers.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.quic.packet import (
    HANDSHAKE,
    HEADER_INVALID,
    HEADER_OK,
    HEADER_SHORT,
    INITIAL,
    ONE_RTT,
    RETRY,
    VERSION_NEGOTIATION,
    Header,
    get_varint,
    parse_header,
    put_varint,
    varint_size,
)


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


def read(b: List[UInt8], mut v: Int) -> Int:
    """By reference, so `b` lives through the call (runtime finding R3)."""
    return get_varint(Int(b.unsafe_ptr()), len(b), v)


def written(v: Int, size: Int = 0) -> List[UInt8]:
    var b = List[UInt8](length=8, fill=0)
    var n = put_varint(Int(b.unsafe_ptr()), v, size)
    b.resize(n, 0)
    return b^


def parse(b: List[UInt8], at: Int, short_dcid_len: Int, mut h: Header) -> Int:
    return parse_header(Int(b.unsafe_ptr()) + at, len(b) - at, short_dcid_len, h)


def test_varints() raises:
    # RFC 9000 A.1.
    var v = 0
    assert_equal(read(unhex("c2197c5eff14e88c"), v), 8)
    assert_equal(v, 151288809941952652)
    assert_equal(read(unhex("9d7f3e7d"), v), 4)
    assert_equal(v, 494878333)
    assert_equal(read(unhex("7bbd"), v), 2)
    assert_equal(v, 15293)
    assert_equal(read(unhex("25"), v), 1)
    assert_equal(v, 37)
    assert_equal(read(unhex("4025"), v), 2)
    assert_equal(v, 37)
    assert_equal(read(unhex("9d7f3e"), v), 0)  # cut short
    assert_equal(len(written(151288809941952652)), 8)
    assert_equal(read(written(151288809941952652), v), 8)
    assert_equal(v, 151288809941952652)
    assert_equal(len(written(37)), 1)
    assert_equal(len(written(37, 2)), 2)  # a longer encoding, as allowed
    assert_equal(read(written(37, 2), v), 2)
    assert_equal(v, 37)
    assert_equal(len(written(16384, 2)), 0)  # doesn't fit
    assert_equal(varint_size(63), 1)
    assert_equal(varint_size(64), 2)
    assert_equal(varint_size((1 << 62) - 1), 8)
    assert_equal(varint_size(1 << 62), 0)


def test_varint_widths_and_truncation() raises:
    var values: List[Int] = [0, 63, 64, 16383, 16384, (1 << 30) - 1, 1 << 30, (1 << 62) - 1]
    for v in values:
        for width in range(1, 10):
            var buf = List[UInt8](length=11, fill=0xA5)
            var p = Int(buf.unsafe_ptr()) + 1
            var n = put_varint(p, v, width)
            if width < varint_size(v) or (width != 1 and width != 2 and width != 4 and width != 8):
                assert_equal(n, 0)
            else:
                assert_equal(n, width)
                var value = -1
                for short in range(n):
                    assert_equal(get_varint(p, short, value), 0)
                    assert_equal(value, -1)
                assert_equal(get_varint(p, n, value), n)
                assert_equal(value, v)
            assert_equal(buf[0], UInt8(0xA5))
            assert_equal(buf[n + 1], UInt8(0xA5))
    assert_equal(len(written(-1, 8)), 0)
    assert_equal(len(written(1 << 62, 8)), 0)


def test_initial_headers() raises:
    var client = unhex("c300000001088394c8f03e5157080000449e00000002")
    client.resize(1200, 0)
    var h = Header.empty()
    assert_equal(parse(client, 0, 8, h), HEADER_OK)
    assert_equal(h.type, INITIAL)
    assert_equal(h.version, 1)
    assert_true(h.dcid == 6 and h.dcid_len == 8 and h.scid_len == 0 and h.token_len == 0)
    assert_equal(h.pn_offset, 18)
    assert_equal(h.end, 1200)
    var server = unhex("c1000000010008f067a5502a4262b50040750001")
    server.resize(135, 0)
    assert_equal(parse(server, 0, 8, h), HEADER_OK)
    assert_true(h.dcid_len == 0 and h.scid == 7 and h.scid_len == 8)
    assert_equal(h.pn_offset, 18)
    assert_equal(h.end, 135)


def test_coalesced_datagram() raises:
    """A server Initial, then a Handshake packet, then a short-header one
    in one datagram: each starts where the last ended."""
    var d = unhex("c1000000010008f067a5502a4262b50040750001")
    d.resize(135, 0)
    var hs = unhex("e1000000010008f067a5502a4262b5401400010203")
    for b in hs:
        d.append(b)
    d.resize(135 + 17 + 20, 0)  # no token field: 17 bytes of header
    for b in unhex("41f067a5502a4262b5aabbccdd"):
        d.append(b)
    var h = Header.empty()
    assert_equal(parse(d, 0, 8, h), HEADER_OK)
    var next = h.end
    assert_equal(parse(d, next, 8, h), HEADER_OK)
    assert_equal(h.type, HANDSHAKE)
    assert_equal(h.pn_offset, 17)
    assert_equal(h.end, 17 + 20)
    next += h.end
    assert_equal(parse(d, next, 8, h), HEADER_OK)
    assert_equal(h.type, ONE_RTT)
    assert_true(h.dcid == 1 and h.dcid_len == 8 and h.pn_offset == 9)
    assert_equal(next + h.end, len(d))


def test_retry_and_version_negotiation() raises:
    var retry = unhex("ff000000010008f067a5502a4262b5746f6b656e04a265ba2eff4d829058fb3f0f2496ba")
    var h = Header.empty()
    assert_equal(parse(retry, 0, 8, h), HEADER_OK)
    assert_equal(h.type, RETRY)
    assert_true(h.scid_len == 8 and h.token == 15 and h.token_len == 5)
    var vn = unhex("80000000000811223344556677880400000001aabbccdd")
    assert_equal(parse(vn, 0, 8, h), HEADER_OK)
    assert_equal(h.type, VERSION_NEGOTIATION)
    assert_equal(h.version, 0)


def test_malformed_headers() raises:
    var h = Header.empty()
    # The fixed bit clear, long and short.
    assert_equal(parse(unhex("8300000001088394c8f03e5157080000449e00000002"), 0, 8, h), HEADER_INVALID)
    assert_equal(parse(unhex("01aabbccddeeff0011"), 0, 8, h), HEADER_INVALID)
    # A 21-byte connection ID.
    var long_cid = unhex("c30000000115")
    long_cid.resize(64, 0)
    assert_equal(parse(long_cid, 0, 8, h), HEADER_INVALID)
    # A Length past the datagram.
    assert_equal(parse(unhex("c300000001088394c8f03e5157080000449e00000002"), 0, 8, h), HEADER_INVALID)
    # Cut short: in the connection ID, in the token's length.
    assert_equal(parse(unhex("c3000000010883"), 0, 8, h), HEADER_SHORT)
    assert_equal(parse(unhex("c300000001088394c8f03e51570800"), 0, 8, h), HEADER_SHORT)
    assert_equal(parse(unhex("41aabb"), 0, 8, h), HEADER_SHORT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
