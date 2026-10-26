# HPACK (mojo_http/h2/hpack.mojo): RFC 7541 Appendix C's 16 examples,
# extracted from the RFC by scripts/gen-hpack-tables.py and checked against
# python-hpack; Huffman coding of every byte value both ways; malformed
# blocks and strings; the header-list limits; and the response encoder,
# read back by the decoder.

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.http.buffer import ByteBuf
from mojo_http.h2.hpack import (
    COMPRESSION_ERROR,
    HPACK_OK,
    LIST_ABUSIVE,
    LIST_TOO_LARGE,
    HpackDecoder,
    HpackTables,
    encode_field,
    encode_status,
)


def unhex(s: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        out.append(UInt8(_nibble(b[i]) * 16 + _nibble(b[i + 1])))
        i += 2
    return out^


def _nibble(c: UInt8) -> Int:
    var v = Int(c)
    return v - 87 if v >= 97 else v - 48


def text(buf: ByteBuf, off: Int, n: Int) -> String:
    var out = String()
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf.ptr() + off)
    for i in range(n):
        out += chr(Int(p[unsafe_offset=i]))
    return out^


def tohex(buf: ByteBuf) -> String:
    var out = String()
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf.read_ptr())
    for i in range(buf.readable()):
        var v = Int(p[unsafe_offset=i])
        out += _hexdigit(v >> 4)
        out += _hexdigit(v & 15)
    return out^


def _hexdigit(v: Int) -> String:
    return chr(v + 48 if v < 10 else v + 87)


def listing(buf: ByteBuf, fields: List[Int]) -> String:
    """`name: value` lines, as the RFC prints a decoded list."""
    var out = String()
    for i in range(len(fields) // 4):
        out += text(buf, fields[4 * i], fields[4 * i + 1])
        out += ": "
        out += text(buf, fields[4 * i + 2], fields[4 * i + 3])
        out += "\n"
    return out^


def decode_hex(mut d: HpackDecoder, t: HpackTables, hex: StringSpan, mut out: ByteBuf, mut fields: List[Int]) -> Int:
    var block = unhex(hex)
    var code = d.decode(t, Int(block.unsafe_ptr()), len(block), out, fields, 16384)
    _ = block^
    return code


def test_rfc7541_examples() raises:
    var t = HpackTables()
    var d = HpackDecoder()
    var data = String()
    with open("tests/h2/data/hpack-vectors.txt", "r") as f:
        data = f.read()
    var expected = String()
    var block = String()
    var examples = 0
    var lines = data.split("\n")
    for raw in lines:
        var line = String(raw)
        if line.startswith("example "):
            var parts = line.split(" ")
            if String(parts[2]) == "fresh":
                d = HpackDecoder(Int(String(parts[3])))
            expected = String()
        elif line.startswith("block "):
            block = String(line[byte=6:])
        elif line.startswith("field "):
            var rest = String(line[byte=6:])
            var tab = rest.find("\t")
            expected += String(rest[byte=:tab]) + ": " + String(rest[byte = tab + 1 :]) + "\n"
        elif line.startswith("size "):
            var out = ByteBuf(256)
            var fields = List[Int]()
            assert_equal(decode_hex(d, t, block, out, fields), HPACK_OK)
            assert_equal(listing(out, fields), expected)
            assert_equal(d.used, Int(String(line[byte=5:])))
            examples += 1
            _ = out^
    assert_equal(examples, 16)


def test_huffman_every_byte() raises:
    var t = HpackTables()
    var all = List[UInt8]()
    for i in range(256):
        all.append(UInt8(i))
    var coded = ByteBuf(512)
    t.huffman_encode(Int(all.unsafe_ptr()), 256, False, coded)
    assert_equal(coded.readable(), t.huffman_length(Int(all.unsafe_ptr()), 256, False))
    var back = ByteBuf(512)
    assert_true(t.huffman_decode(coded.read_ptr(), coded.readable(), back))
    assert_equal(back.readable(), 256)
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=back.read_ptr())
    for i in range(256):
        assert_equal(Int(p[unsafe_offset=i]), i)
    # One symbol at a time, every padding length.
    for i in range(256):
        var one = ByteBuf(8)
        var s = List[UInt8]()
        s.append(UInt8(i))
        t.huffman_encode(Int(s.unsafe_ptr()), 1, False, one)
        var dec = ByteBuf(8)
        assert_true(t.huffman_decode(one.read_ptr(), one.readable(), dec))
        assert_equal(dec.readable(), 1)
        assert_equal(Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=dec.read_ptr())[]), i)
        _ = s^
        _ = one^
        _ = dec^
    _ = all^
    _ = coded^
    _ = back^


def test_huffman_rfc_strings() raises:
    # RFC 7541 C.4.1: "www.example.com" -> f1e3c2e5f23a6ba0ab90f4ff.
    var t = HpackTables()
    var s = String("www.example.com")
    var coded = ByteBuf(32)
    t.huffman_encode(Int(s.unsafe_ptr()), s.byte_length(), False, coded)
    assert_equal(tohex(coded), "f1e3c2e5f23a6ba0ab90f4ff")
    var back = ByteBuf(32)
    assert_true(t.huffman_decode(coded.read_ptr(), coded.readable(), back))
    assert_equal(text(back, 0, back.readable()), s)
    _ = s^
    _ = coded^
    _ = back^


def test_bad_huffman_padding() raises:
    var t = HpackTables()
    # "a" is 00011 (5 bits): padded with 111 it is fine; with 000 (not a
    # prefix of EOS) or followed by a whole byte of 1s (8 bits of padding)
    # it is not.
    var good = unhex("1f")
    var out = ByteBuf(8)
    assert_true(t.huffman_decode(Int(good.unsafe_ptr()), 1, out))
    assert_equal(text(out, 0, out.readable()), "a")
    var zeros = unhex("18")
    assert_false(t.huffman_decode(Int(zeros.unsafe_ptr()), 1, out))
    var long_pad = unhex("1fff")
    assert_false(t.huffman_decode(Int(long_pad.unsafe_ptr()), 2, out))
    # EOS itself (30 ones) inside the data.
    var eos = unhex("ffffffff")
    assert_false(t.huffman_decode(Int(eos.unsafe_ptr()), 4, out))
    _ = good^
    _ = zeros^
    _ = long_pad^
    _ = eos^
    _ = out^


def test_malformed_blocks() raises:
    var t = HpackTables()
    for hex in [
        "80",  # index 0
        "be",  # index 62: the dynamic table is empty
        "3fe21f",  # size update to 4096 + 1 (over our limit)
        "823f00",  # size update after a field
        "ff",  # truncated integer
        "ffffffffff0f",  # integer past 2^31
        "4005ab",  # string length past the block
        "0085ffffffffff",  # Huffman string containing EOS
    ]:
        var d = HpackDecoder()
        var out = ByteBuf(64)
        var fields = List[Int]()
        assert_equal(decode_hex(d, t, hex, out, fields), COMPRESSION_ERROR, String("accepted ", hex))
        _ = out^


def test_size_updates() raises:
    var t = HpackTables()
    var d = HpackDecoder()
    var out = ByteBuf(64)
    var fields = List[Int]()
    # Add an entry, then shrink the table to 0 (evicts it), then use index 62.
    assert_equal(decode_hex(d, t, "4001610162", out, fields), HPACK_OK)
    assert_equal(d.used, 34)
    assert_equal(decode_hex(d, t, "20", out, fields), HPACK_OK)
    assert_equal(d.used, 0)
    assert_equal(decode_hex(d, t, "be", out, fields), COMPRESSION_ERROR)
    _ = out^


def test_header_list_limits() raises:
    var t = HpackTables()
    # One 4,000-byte value into the table, then 100 references to it: past
    # the caller's limit the list is refused but decoding finishes; past
    # the hard cap it stops.
    var block = List[UInt8]()
    block.append(0x40)
    block.append(0x01)
    block.append(0x78)  # name "x"
    block.append(0x7F)
    block.append(0xA1)
    block.append(0x1E)  # length 127 + 3873 = 4000
    for _ in range(4000):
        block.append(0x61)
    for _ in range(100):
        block.append(0xBE)  # index 62
    var d = HpackDecoder()
    var out = ByteBuf(256)
    var fields = List[Int]()
    assert_equal(d.decode(t, Int(block.unsafe_ptr()), len(block), out, fields, 16384), LIST_ABUSIVE)
    var d2 = HpackDecoder()
    var out2 = ByteBuf(256)
    var fields2 = List[Int]()
    assert_equal(d2.decode(t, Int(block.unsafe_ptr()), 4006, out2, fields2, 1000), LIST_TOO_LARGE)
    assert_equal(d2.used, 4033)  # the entry was still added
    assert_equal(len(fields2), 0)
    _ = block^
    _ = out^
    _ = out2^


def test_encoder_round_trip() raises:
    var t = HpackTables()
    var out = ByteBuf(256)
    encode_status(out, t, 200)
    encode_status(out, t, 418)
    var names: List[String] = ["Content-Type", "x-Custom-Header", "date"]
    var values: List[String] = ["text/plain", "Some Value", "Mon, 26 Oct 2026 12:00:00 GMT"]
    for i in range(3):
        encode_field(
            out,
            t,
            Int(names[i].unsafe_ptr()),
            names[i].byte_length(),
            Int(values[i].unsafe_ptr()),
            values[i].byte_length(),
        )
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=out.read_ptr())
    assert_equal(Int(p[]), 0x88)  # :status 200 is static entry 8
    var d = HpackDecoder()
    var dec = ByteBuf(256)
    var fields = List[Int]()
    assert_equal(d.decode(t, out.read_ptr(), out.readable(), dec, fields, 16384), HPACK_OK)
    assert_equal(
        listing(dec, fields),
        ":status: 200\n:status: 418\ncontent-type: text/plain\nx-custom-header: Some Value\ndate: Mon, 26"
        " Oct 2026 12:00:00 GMT\n",
    )
    assert_equal(d.used, 0)  # nothing indexed
    _ = out^
    _ = dec^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
