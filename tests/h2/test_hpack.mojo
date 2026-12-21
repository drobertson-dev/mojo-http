# HPACK (mojo_http/h2/hpack.mojo): RFC 7541 Appendix C's 16 examples,
# extracted from the RFC by scripts/gen-hpack-tables.py and checked against
# python-hpack; Huffman coding of every byte value both ways; malformed
# blocks and strings; the header-list limits; and the response encoder,
# read back by the decoder.

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.http.buffer import ByteBuf, bytes_equal
from mojo_http.h2.hpack import (
    COMPRESSION_ERROR,
    HPACK_OK,
    HpackDecoder,
    HpackEncoder,
    HpackTables,
    LIST_ABUSIVE,
    LIST_TOO_LARGE,
    append_prefixed_int,
    append_string_literal,
    encode_field,
    encode_status,
)
from mojo_http.h2.tables import HUFFMAN_SYMBOLS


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
            var tab = rest.find("\t").or_else(-1)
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


def test_huffman_symbol_pairs() raises:
    # A byte transition can emit zero, one or two symbols. Check their
    # order across code boundaries and append to a nonempty buffer.
    var t = HpackTables()
    var pair = List[UInt8](length=2, fill=0)
    var coded = ByteBuf(0)
    var decoded = ByteBuf(1)
    decoded.append_byte(17)
    assert_true(t.huffman_decode(0, 0, decoded))
    assert_equal(decoded.readable(), 1)
    for a in range(256):
        pair[0] = UInt8(a)
        for b in range(256):
            pair[1] = UInt8(b)
            coded.clear()
            t.huffman_encode(Int(pair.unsafe_ptr()), 2, False, coded)
            decoded.clear()
            decoded.append_byte(17)
            assert_true(t.huffman_decode(coded.read_ptr(), coded.readable(), decoded))
            assert_equal(decoded.readable(), 3)
            var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=decoded.read_ptr())
            assert_equal(Int(p[]), 17)
            assert_equal(Int(p[unsafe_offset=1]), a)
            assert_equal(Int(p[unsafe_offset=2]), b)
    _ = decoded^
    _ = coded^
    _ = pair^


def test_huffman_rfc_strings() raises:
    # RFC 7541 C.4.1: "www.example.com" -> f1e3c2e5f23a6ba0ab90f4ff.
    var t = HpackTables()
    var s = String("www.example.com")
    var coded = ByteBuf(32)
    t.huffman_encode(Int(s.unsafe_ptr()), s.byte_length(), False, coded)
    assert_equal(tohex(coded), "f1e3c2e5f23a6ba0ab90f4ff")
    # A pool can be torn down while another user of the same code is live.
    var reader = HpackTables()
    assert_true(t._huff == reader._huff)
    _ = t^
    var back = ByteBuf(32)
    assert_true(reader.huffman_decode(coded.read_ptr(), coded.readable(), back))
    assert_equal(text(back, 0, back.readable()), s)
    _ = s^
    _ = coded^
    _ = back^


def test_string_literal_lengths_and_fallback() raises:
    # A short literal can try the coded form over its final destination.
    # Compare to the two-pass result even when part of the coded form
    # fits, then the remainder makes it no shorter than the original.
    var t = HpackTables()
    for n in [0, 1, 2, 3, 4, 5, 6, 7, 8, 13, 16, 30, 31, 32, 63, 126, 127, 128, 255, 256]:
        for mixed in [False, True]:
            var bytes = List[UInt8](length=n, fill=65)
            for i in range(n):
                bytes[i] = UInt8(255 if mixed and i >= n // 2 else 65 + i % 26)
            var p = Int(bytes.unsafe_ptr()) if n > 0 else 0
            for lower in [False, True]:
                var coded = ByteBuf(0)
                t.huffman_encode(p, n, lower, coded)
                assert_equal(coded.readable(), t.huffman_length(p, n, lower))
                for prefix in [3, 5, 7]:
                    var flags = 0x20 if prefix == 3 else (0x40 if prefix == 5 else 0)
                    for plain in [False, True]:
                        var want = ByteBuf(0)
                        if not plain and coded.readable() < n:
                            append_prefixed_int(want, coded.readable(), prefix, flags | (1 << prefix))
                            want.append(coded.read_ptr(), coded.readable())
                        else:
                            append_prefixed_int(want, n, prefix, flags)
                            for c in bytes:
                                want.append_byte(c + 32 if lower and 65 <= c <= 90 else c)
                        var got = ByteBuf(n + 4)
                        got.append_str("old.")
                        got.consume(3)
                        append_string_literal(got, t, p, n, prefix, flags, lower, plain)
                        assert_equal(got.readable(), 1 + want.readable())
                        assert_true(bytes_equal(got.read_ptr() + 1, want.read_ptr(), want.readable()))
                        _ = got^
                        _ = want^
                _ = coded^
            _ = bytes^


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


def _decode_by_the_bit(codes: Dict[Int, Int], data: List[UInt8], mut out: List[UInt8]) -> Bool:
    """RFC 7541, 5.2, a bit at a time: False for EOS, for more than seven bits of
    padding, and for padding that is not the beginning of EOS (all ones)."""
    out.clear()
    var code = 0
    var bits = 0
    for b in data:
        for k in range(7, -1, -1):
            code = code * 2 + ((Int(b) >> k) & 1)
            bits += 1
            var symbol = codes.get(bits << 32 | code)
            if symbol:
                if symbol.value() == 256:
                    return False
                out.append(UInt8(symbol.value()))
                code = 0
                bits = 0
    return bits <= 7 and code == (1 << bits) - 1


def test_huffman_decodes_as_the_bits_say() raises:
    # Random strings coded, then as they are, with a bit turned over, cut short, or
    # with bytes put on the end (ones most often: padding too long, or EOS); and bytes
    # that were never coded at all. Taken or refused alike, and the same text.
    var t = HpackTables()
    var codes = Dict[Int, Int]()
    for s in range(HUFFMAN_SYMBOLS):
        codes[t._huff[].huff_bits[s] << 32 | Int(t._huff[].huff_code[s])] = s
    var x: UInt64 = 7541
    var taken = 0
    var refused = 0
    for round in range(30000):
        x = x * 6364136223846793005 + 1442695040888963407
        var r = Int(x >> 33)
        var plain = List[UInt8]()
        for k in range(r % 24):
            x = x * 6364136223846793005 + 1442695040888963407
            # Mostly letters and digits (short codes), some of any byte (up to 30 bits).
            plain.append(UInt8((x >> 40) & 255) if (x >> 60) == 0 else UInt8(48 + Int((x >> 40) % 75)))
        var data = List[UInt8]()
        if round % 5 == 4:
            data = plain.copy()
        else:
            var coded = ByteBuf(256)
            t.huffman_encode(Int(plain.unsafe_ptr()), len(plain), False, coded)
            var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=coded.ptr())
            for k in range(coded.readable()):
                data.append(p[unsafe_offset=k])
            _ = coded^
        if len(data) > 0:
            if round % 5 == 1:
                data[(r >> 8) % len(data)] ^= UInt8(1 << ((r >> 5) & 7))
            elif round % 5 == 2:
                data.resize((r >> 8) % len(data) + 1, 0)
            elif round % 5 == 3:
                for _ in range(1 + (r >> 8) % 4):
                    data.append(UInt8(255) if (r >> 11) % 8 != 0 else UInt8((r >> 14) & 255))
        var want = List[UInt8]()
        var ok = _decode_by_the_bit(codes, data, want)
        var out = ByteBuf(8)
        assert_equal(t.huffman_decode(Int(data.unsafe_ptr()), len(data), out), ok, String("round ", round))
        if ok:
            assert_equal(out.readable(), len(want))
            assert_true(len(want) == 0 or bytes_equal(out.read_ptr(), Int(want.unsafe_ptr()), len(want)))
        taken += Int(ok)
        refused += Int(not ok)
        _ = data^
        _ = want^
        _ = plain^
        _ = out^
    assert_true(taken > 5000 and refused > 5000, String(taken, " taken, ", refused, " refused"))


def test_malformed_blocks() raises:
    var t = HpackTables()
    for hex in [
        "80",  # index 0
        "be",  # index 62: the dynamic table is empty
        "3fe21f",  # size update to 4096 + 1 (over our limit)
        "823f00",  # size update after a field
        "ff",  # truncated integer
        "ffffffffff0f",  # integer past 2^31
        # Continuation bytes that add nothing, until the shift reaches 63:
        # the next one used to wrap into the sign bit and come back
        # negative (found by tests/fuzz/proto.mojo).
        "407f8080808080808080800161",  # a string length
        "ff80808080808080808001",  # an index
        "3f80808080808080808001",  # a size update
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


def enc_block(mut e: HpackEncoder, t: HpackTables, names: List[String], values: List[String]) -> ByteBuf:
    var out = ByteBuf(256)
    e.begin_block(out)
    for i in range(len(names)):
        e.field(
            out, t, Int(names[i].unsafe_ptr()), names[i].byte_length(), Int(values[i].unsafe_ptr()), values[i].byte_length()
        )
    return out^


def dec_block(mut d: HpackDecoder, t: HpackTables, block: ByteBuf) raises -> String:
    var out = ByteBuf(256)
    var fields = List[Int]()
    assert_equal(d.decode(t, block.read_ptr(), block.readable(), out, fields, 1 << 20), HPACK_OK)
    return listing(out, fields)


def test_encoder_dynamic_table() raises:
    # Blocks encoded by one encoder decode with one decoder (the same
    # connection's state), and a field already sent costs one byte.
    var t = HpackTables()
    var e = HpackEncoder()
    var d = HpackDecoder()
    var names: List[String] = ["Content-Type", "date", "X-Request", "Set-Cookie"]
    var values: List[String] = ["text/html", "Mon, 26 Oct 2026 12:00:00 GMT", "one", "id=secret"]
    var first = enc_block(e, t, names, values)
    var expect = "content-type: text/html\ndate: Mon, 26 Oct 2026 12:00:00 GMT\nx-request: one\nset-cookie: id=secret\n"
    assert_equal(dec_block(d, t, first), expect)
    var second = enc_block(e, t, names, values)
    assert_equal(dec_block(d, t, second), expect)
    # Three indexed fields; the cookie is a never-indexed literal again.
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=second.read_ptr())
    for k in range(3):
        assert_true(Int(p[unsafe_offset=k]) >= 0x80, String(k))
    assert_equal(Int(p[unsafe_offset=3]) & 0xF0, 0x10)
    assert_true(second.readable() < first.readable() // 2, String(second.readable(), " vs ", first.readable()))
    # A changed value: a new literal, the name taken from the table.
    values[2] = "two"
    assert_equal(dec_block(d, t, enc_block(e, t, names, values)), expect.replace("x-request: one", "x-request: two"))
    assert_equal(e.used, d.used)
    _ = first^
    _ = second^


def test_encoder_first_probe_collisions_and_eviction() raises:
    var t = HpackTables()
    var e = HpackEncoder()
    var d = HpackDecoder()
    # Equal lengths and the same byte in the middle give one bucket.
    # Distinct values and names must still produce distinct entries.
    var names: List[String] = ["X-Test", "x-test", "x-next", "X-TEST"]
    var values: List[String] = ["abc", "xbc", "abc", "abc"]
    var want = "x-test: abc\nx-test: xbc\nx-next: abc\nx-test: abc\n"
    assert_equal(dec_block(d, t, enc_block(e, t, names, values)), want)
    assert_equal(e.count, 3)
    var again = enc_block(e, t, names, values)
    assert_equal(again.readable(), 4)
    assert_equal(dec_block(d, t, again), want)
    _ = again^

    var secret: List[String] = ["CoOkIe"]
    var text: List[String] = ["abc"]
    for _ in range(2):
        var block = enc_block(e, t, secret, text)
        var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=block.read_ptr())
        assert_equal(Int(p[]) & 0xF0, 0x10)
        assert_equal(dec_block(d, t, block), "cookie: abc\n")
        assert_equal(e.count, 3)
        _ = block^

    e.set_peer_limit(0)
    assert_equal(dec_block(d, t, enc_block(e, t, names, values)), want)
    assert_equal(e.count, 0)
    e.set_peer_limit(4096)
    assert_equal(dec_block(d, t, enc_block(e, t, names, values)), want)
    assert_equal(e.count, 3)
    assert_equal(e.used, d.used)


def test_encoder_wrap_and_case_folding() raises:
    # A small dynamic table. Fill, wrap the ring many times, shrink, grow
    # and reindex. The same field with different ASCII case must hit even
    # when its name or value ends in a partial word.
    var t = HpackTables()
    var e = HpackEncoder(1024)
    var d = HpackDecoder()
    e.set_peer_limit(1024)
    for i in range(512):
        if i % 80 == 0:
            e.set_peer_limit(0)
            e.set_peer_limit(1024)
        var n = i % 39 + 1
        var lower = String("x") * n
        var upper = String("X") * n
        var names: List[String] = [upper^]
        var v = String("v") * ((i * 7) % 45)
        var values: List[String] = [v.copy()]
        var want = String(lower, ": ", v, "\n")
        assert_equal(dec_block(d, t, enc_block(e, t, names, values)), want)
        names[0] = lower^
        var again = enc_block(e, t, names, values)
        assert_equal(again.readable(), 1)
        assert_equal(dec_block(d, t, again), want)
        assert_equal(e.used, d.used)
    # Distinct punctuation in names and distinct case in values.
    var names: List[String] = ["x-^", "x-~", "X-^"]
    var values: List[String] = ["abc", "abc", "ABC"]
    var want = "x-^: abc\nx-~: abc\nx-^: ABC\n"
    for _ in range(2):
        assert_equal(dec_block(d, t, enc_block(e, t, names, values)), want)


def test_encoder_live_index_beyond_one_byte() raises:
    # The first field stays in the table as its wire index grows past
    # the seven-bit prefix. Unrelated fields share lengths and collide.
    var t = HpackTables()
    var e = HpackEncoder()
    var d = HpackDecoder()
    var name: List[String] = ["X-Old"]
    var value: List[String] = ["before"]
    var want = "x-old: before\n"
    assert_equal(dec_block(d, t, enc_block(e, t, name, value)), want)
    var other: List[String] = ["X"]
    for i in range(80):
        var v: List[String] = [String(i)]
        assert_equal(dec_block(d, t, enc_block(e, t, other, v)), String("x: ", i, "\n"))
    var repeat = enc_block(e, t, name, value)
    assert_equal(repeat.readable(), 2)
    assert_equal(dec_block(d, t, repeat), want)
    e.set_peer_limit(0)
    e.set_peer_limit(4096)
    # The same bytes have to be inserted again after eviction.
    assert_equal(dec_block(d, t, enc_block(e, t, name, value)), want)
    assert_equal(d.count, 1)
    assert_equal(d.used, e.used)


def test_encoder_eviction_and_size_updates() raises:
    var t = HpackTables()
    var e = HpackEncoder()
    var d = HpackDecoder()
    var names = List[String]()
    var values = List[String]()
    for i in range(60):
        names.append(String("x-field-", i))
        values.append(String("value number ", i))
    # 60 fields of ~60 bytes each through a 4096-byte table: older ones
    # are evicted while the decoder follows.
    var expect = String()
    for i in range(60):
        expect += String("x-field-", i, ": value number ", i, "\n")
    for _ in range(3):
        assert_equal(dec_block(d, t, enc_block(e, t, names, values)), expect)
        assert_equal(e.used, d.used)
    # The peer shrinks the table, then grows it: both updates are owed, the
    # smaller first (RFC 7541 4.2).
    e.set_peer_limit(100)
    e.set_peer_limit(1000)
    var block = enc_block(e, t, names, values)
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=block.read_ptr())
    assert_equal(Int(p[]) & 0xE0, 0x20)
    assert_equal(dec_block(d, t, block), expect)
    assert_true(e.used <= 1000 and e.used == d.used, String(e.used, " ", d.used))
    # A value too large for a quarter of the table isn't added.
    var big = List[String]()
    big.append(String("x-big"))
    var bv = List[String]()
    bv.append(String("v") * 400)
    var before = e.used
    assert_equal(dec_block(d, t, enc_block(e, t, big, bv)), String("x-big: ", String("v") * 400, "\n"))
    assert_equal(e.used, before)
    e.set_peer_limit(0)
    assert_equal(dec_block(d, t, enc_block(e, t, names, values)), expect)
    assert_equal(d.used, 0)
    _ = block^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
