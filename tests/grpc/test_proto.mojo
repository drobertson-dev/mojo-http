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


def test_a_number_is_not_read_as_a_length() raises:
    # Field 1 as a varint (1,000,000), then as a 64-bit and a 32-bit value,
    # where a handler expects a string, bytes or a packed field. What the
    # sender put there is a number of its choosing, not a place in the
    # message: the accessors for lengths give nothing.
    var data: List[UInt8] = [0x08, 0xC0, 0x84, 0x3D, 0x09, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0x0D, 0xFF, 0xFF, 0xFF, 0x7F]
    var r = ProtoReader(Span(data))
    var fields = 0
    while r.next():
        fields += 1
        assert_equal(r.field, 1)
        assert_equal(len(r.bytes()), 0)
        assert_equal(r.text().byte_length(), 0)
        assert_false(r.text_ok())
        var values = r.packed()
        assert_false(values.more())
    assert_false(r.bad)
    assert_equal(fields, 3)
    # And a length-delimited field is read as before.
    var text: List[UInt8] = [0x0A, 0x02, 0x68, 0x69, 0x12, 0x03, 0x01, 0x02, 0x03]
    var r2 = ProtoReader(Span(text))
    assert_true(r2.next())
    assert_equal(String(r2.text()), "hi")
    assert_true(r2.text_ok())
    assert_true(r2.next())
    assert_equal(len(r2.bytes()), 3)
    var packed = r2.packed()
    assert_true(packed.more())


def test_nothing_is_read_after_a_malformed_field() raises:
    """A string of 8 bytes, a varint of 100,000, then a length past the
    end: once `next` has said no, the accessors have no field. (The length
    accessors took the failed field's wire type and the varint before it
    as an offset.)"""
    var data: List[UInt8] = [0x1A, 0x08, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x08, 0xA0, 0x8D, 0x06, 0x12, 0x7F]
    var r = ProtoReader(Span(data))
    assert_true(r.next())
    assert_equal(len(r.bytes()), 8)
    assert_true(r.next())
    assert_equal(r.uint64(), 100000)
    assert_false(r.next())
    assert_true(r.bad)
    # First the ones that read nothing they shouldn't either way.
    assert_equal(r.wire, 0)
    assert_equal(r.field, 0)
    assert_equal(r.uint64(), 0)
    assert_equal(r.raw(), 0)
    assert_equal(len(r.field_bytes()), 0)
    assert_false(r.text_ok())
    assert_false(r.packed().more())
    assert_equal(len(r.bytes()), 0)
    assert_equal(r.text().byte_length(), 0)
    assert_false(r.next())
    assert_equal(len(r.bytes()), 0)
    # The same after a fixed64 and a fixed32 of that value, and when what
    # fails is a wire type that doesn't exist.
    var wide: List[UInt8] = [0x09, 0xA0, 0x86, 0x01, 0, 0, 0, 0, 0, 0x12, 0x7F]
    var r2 = ProtoReader(Span(wide))
    assert_true(r2.next())
    assert_false(r2.next())
    assert_false(r2.text_ok())
    assert_equal(r2.fixed64(), 0)
    assert_equal(len(r2.bytes()), 0)
    var narrow: List[UInt8] = [0x0D, 0xA0, 0x86, 0x01, 0, 0x12, 0x7F]
    var r3 = ProtoReader(Span(narrow))
    assert_true(r3.next())
    assert_false(r3.next())
    assert_false(r3.text_ok())
    assert_equal(len(r3.bytes()), 0)
    var group: List[UInt8] = [0x0A, 0x02, 0x68, 0x69, 0x13]
    var r4 = ProtoReader(Span(group))
    assert_true(r4.next())
    assert_false(r4.next())
    assert_true(r4.bad)
    assert_equal(len(r4.bytes()), 0)
    assert_false(r4.text_ok())
    # The end of a well-formed message is not a failure: the last field stays.
    var good: List[UInt8] = [0x0A, 0x02, 0x68, 0x69]
    var r5 = ProtoReader(Span(good))
    assert_true(r5.next())
    assert_false(r5.next())
    assert_false(r5.bad)
    assert_equal(String(r5.text()), "hi")


def test_grpc_message_text() raises:
    assert_equal(grpc_message_text("plain words"), "plain words")
    assert_equal(grpc_message_text("100% ü"), "100%25 %C3%BC")
    assert_equal(grpc_message_text("a\nb"), "a%0Ab")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
