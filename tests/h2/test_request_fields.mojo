"""HPACK and QPACK request field sections use the same validation rules."""

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.h2.hpack import HPACK_OK, LIST_TOO_LARGE, HpackDecoder, HpackTables
from mojo_http.h2.server import build_request_head
from mojo_http.h3.qpack import QPACK_OK, QPACK_TOO_LARGE, QpackTables, qpack_begin, qpack_decode
from mojo_http.http.buffer import ByteBuf, bytes_equal
from mojo_http.http.server import Conn, ConnPtr


def _check(c: ConnPtr, fields: List[Int], h3: Bool, target: StringSpan) raises:
    var expected = -1
    assert_true(build_request_head(c, fields, expected, h3))
    var base = c[].inbuf.ptr()
    ref head = c[].head
    assert_equal(head.method_len, 3)
    assert_true(bytes_equal(base + head.method_off, Int("GET".ptr()), 3))
    assert_equal(head.target_len, target.byte_length())
    assert_true(bytes_equal(base + head.target_off, Int(target.unsafe_ptr()), head.target_len))
    # Only the Host synthesized from :authority reaches ordinary lookups.
    assert_equal(head.header_count(), 1)
    assert_equal(head.headers[1], 4)
    assert_true(bytes_equal(base + head.headers[0], Int("host".ptr()), 4))
    assert_equal(head.headers[3], 1)
    assert_true(bytes_equal(base + head.headers[2], Int("h".ptr()), 1))


def test_indexed_fields_count_towards_the_full_section_size() raises:
    # GET, https, /, authority h. Four fields cost 128 bytes of overhead,
    # 29 bytes of names and ten bytes of values, regardless of compression.
    var hp = HpackTables()
    var decoder = HpackDecoder()
    var qp = QpackTables()
    var conn = Conn(0, 0, 0, 0)
    var c = Pointer(to=conn).unsafe_origin_cast[MutUntrackedOrigin]()
    var fields = List[Int]()
    for h3 in [False, True]:
        var block = ByteBuf(32)
        if h3:
            qpack_begin(block)
        block.append_byte(UInt8(0xD1 if h3 else 0x82))
        block.append_byte(UInt8(0xD7 if h3 else 0x87))
        block.append_byte(UInt8(0xC1 if h3 else 0x84))
        block.append_byte(UInt8(0x50 if h3 else 0x01))
        block.append_byte(1)
        block.append_str("h")
        for limit in [166, 167]:
            fields.clear()
            c[].inbuf.clear()
            var p = block.read_ptr()
            var n = block.readable()
            if h3:
                var result = qpack_decode[True](qp, p, n, c[].inbuf, fields, limit)
                assert_equal(result, QPACK_TOO_LARGE if limit < 167 else QPACK_OK)
            else:
                var result = decoder.decode[True](hp, p, n, c[].inbuf, fields, limit)
                assert_equal(result, LIST_TOO_LARGE if limit < 167 else HPACK_OK)
            if limit == 167:
                _check(c, fields, h3, "/")
        # A literal with a known name still undergoes the duplicate check.
        block.append_byte(UInt8(0x5F if h3 else 0x02))
        if h3:
            block.append_byte(2)  # 15 + 2 = 17, :method
        block.append_byte(3)
        block.append_str("GET")
        fields.clear()
        c[].inbuf.clear()
        if h3:
            assert_equal(qpack_decode[True](qp, block.read_ptr(), block.readable(), c[].inbuf, fields, 256), QPACK_OK)
        else:
            assert_equal(decoder.decode[True](hp, block.read_ptr(), block.readable(), c[].inbuf, fields, 256), HPACK_OK)
        var expected = -1
        assert_false(build_request_head(c, fields, expected, h3))
        _ = block^
    _ = conn^


def test_indexed_name_with_insertion_keeps_both_dynamic_table_strings() raises:
    var hp = HpackTables()
    var decoder = HpackDecoder()
    var conn = Conn(0, 0, 0, 0)
    var c = Pointer(to=conn).unsafe_origin_cast[MutUntrackedOrigin]()
    for first in [True, False]:
        var block = ByteBuf(32)
        block.append_byte(0x82)
        block.append_byte(0x87)
        if first:
            block.append_byte(0x44)  # incremental literal with static name :path
            block.append_byte(8)
            block.append_str("/one?q=x")
        else:
            block.append_byte(0xBE)  # the new dynamic entry, index 62
        block.append_byte(0x01)
        block.append_byte(1)
        block.append_str("h")
        var fields = List[Int]()
        c[].inbuf.clear()
        assert_equal(decoder.decode[True](hp, block.read_ptr(), block.readable(), c[].inbuf, fields, 256), HPACK_OK)
        _check(c, fields, False, "/one?q=x")
        _ = block^
    _ = conn^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
