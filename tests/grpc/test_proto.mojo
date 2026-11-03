# Protocol Buffers' wire format (mojo_http/grpc/proto.mojo): each type
# written and read back, proto3's zero values left out, negative int32s
# as ten bytes, zigzag, fixed widths, floats, nested messages, unknown
# fields skipped, malformed input refused; and grpc-message's encoding.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.grpc import ProtoReader, ProtoWriter, grpc_message_text


def _hex(b: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var s = String()
    for i in range(len(b)):
        s += digits[byte = Int(b[i] >> 4) : Int(b[i] >> 4) + 1]
        s += digits[byte = Int(b[i] & 15) : Int(b[i] & 15) + 1]
    return s^


def test_sum_messages() raises:
    var w = ProtoWriter()
    w.int32(1, 123)
    w.int32(2, 456)
    assert_equal(_hex(w.buf), "087b10c803")
    var r = ProtoReader(Span(w.buf))
    var a = 0
    var b = 0
    while r.next():
        if r.field == 1:
            a = r.int32()
        elif r.field == 2:
            b = r.int32()
    assert_false(r.bad)
    assert_equal(a, 123)
    assert_equal(b, 456)


def test_zero_left_out_and_negatives() raises:
    var w = ProtoWriter()
    w.int32(1, 0)
    w.bool(2, False)
    w.string(3, "")
    assert_equal(len(w), 0)
    w.int32(1, -3)
    assert_equal(_hex(w.buf), "08fdffffffffffffffff01")
    var r = ProtoReader(Span(w.buf))
    assert_true(r.next())
    assert_equal(r.int32(), -3)
    assert_false(r.next())
    assert_false(r.bad)


def test_every_type() raises:
    var w = ProtoWriter()
    w.uint64(1, 1 << 40)
    w.sint32(2, -64)
    w.sint64(3, -(1 << 40))
    w.fixed32(4, 0xDEADBEEF)
    w.fixed64(5, 1 << 50)
    w.double(6, 2.5)
    w.float(7, -0.75)
    w.string(8, "héllo")
    w.bool(9, True)
    var inner = ProtoWriter()
    inner.int32(1, 7)
    w.message(10, inner)
    w.put_varint(11, 0)  # explicit presence: written
    var r = ProtoReader(Span(w.buf))
    var seen = 0
    while r.next():
        seen += 1
        if r.field == 1:
            assert_equal(r.uint64(), 1 << 40)
        elif r.field == 2:
            assert_equal(r.sint32(), -64)
        elif r.field == 3:
            assert_equal(r.sint64(), -(1 << 40))
        elif r.field == 4:
            assert_equal(r.fixed32(), 0xDEADBEEF)
        elif r.field == 5:
            assert_equal(r.fixed64(), 1 << 50)
        elif r.field == 6:
            assert_equal(r.double(), 2.5)
        elif r.field == 7:
            assert_equal(r.float(), -0.75)
        elif r.field == 8:
            assert_equal(r.text(), "héllo")
        elif r.field == 9:
            assert_true(r.bool())
        elif r.field == 10:
            var sub = ProtoReader(r.bytes())
            assert_true(sub.next())
            assert_equal(sub.int32(), 7)
        elif r.field == 11:
            assert_equal(r.uint64(), 0)
    assert_false(r.bad)
    assert_equal(seen, 11)
    _ = inner^


def test_unknown_fields_and_malformed() raises:
    # Field 5 (a string) and field 6 (fixed32) unknown to the reader, then field 1.
    var data: List[UInt8] = [0x2A, 0x02, 0x68, 0x69, 0x35, 1, 2, 3, 4, 0x08, 0x2A]
    var r = ProtoReader(Span(data))
    var a = 0
    while r.next():
        if r.field == 1:
            a = r.int32()
    assert_false(r.bad)
    assert_equal(a, 42)
    var cut: List[UInt8] = [0x0A, 0x05, 0x61]  # a length past the end
    var r2 = ProtoReader(Span(cut))
    assert_false(r2.next())
    assert_true(r2.bad)
    var group: List[UInt8] = [0x0B, 0x0C]  # wire type 3: a group
    var r3 = ProtoReader(Span(group))
    assert_false(r3.next())
    assert_true(r3.bad)
    var zero: List[UInt8] = [0x00, 0x01]  # field number 0
    var r4 = ProtoReader(Span(zero))
    assert_false(r4.next())
    assert_true(r4.bad)
    var long: List[UInt8] = [0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]
    var r5 = ProtoReader(Span(long))
    assert_false(r5.next())
    assert_true(r5.bad)


def test_grpc_message_text() raises:
    assert_equal(grpc_message_text("plain words"), "plain words")
    assert_equal(grpc_message_text("100% ü"), "100%25 %C3%BC")
    assert_equal(grpc_message_text("a\nb"), "a%0Ab")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
