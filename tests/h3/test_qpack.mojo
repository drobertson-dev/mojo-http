# QPACK without a dynamic table (`mojo_http/h3/qpack.mojo`): RFC 9204 B.1's
# field section, a Huffman-coded value (RFC 7541 C.4.1's), a response's
# fields encoded and decoded back, and what a table capacity of 0 refuses.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.h3.qpack import (
    qpack_static_field,
    STATIC_ENTRIES,
    QPACK_DECODER_STREAM_ERROR,
    QPACK_DECOMPRESSION_FAILED,
    QPACK_ENCODER_STREAM_ERROR,
    QPACK_OK,
    QPACK_TOO_LARGE,
    QpackTables,
    qpack_begin,
    qpack_decode,
    qpack_field,
    qpack_instructions,
    qpack_status,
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


def text(b: ByteBuf, off: Int, n: Int) -> String:
    var s = String()
    for i in range(n):
        s += chr(Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.ptr() + off + i)[]))
    return s^


def decoded(mut t: QpackTables, wire: List[UInt8], max_list: Int = 16384) -> String:
    """`name: value` lines, or "ERR <code>"."""
    var out = ByteBuf(256)
    var fields = List[Int]()
    var code = qpack_decode(t, Int(wire.unsafe_ptr()), len(wire), out, fields, max_list)
    if code != QPACK_OK:
        return String("ERR ", code)
    var s = String()
    for k in range(len(fields) // 4):
        s += text(out, fields[4 * k], fields[4 * k + 1]) + ": " + text(out, fields[4 * k + 2], fields[4 * k + 3]) + "\n"
    return s^


def as_list(b: ByteBuf) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(b.readable()):
        out.append(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr() + i)[])
    return out^


def field(mut out: ByteBuf, t: QpackTables, name: StringSpan, value: StringSpan):
    qpack_field(out, t, Int(name.unsafe_ptr()), name.byte_length(), Int(value.unsafe_ptr()), value.byte_length())


def test_rfc_examples() raises:
    var t = QpackTables()
    # RFC 9204 B.1: a literal with the static name :path.
    assert_equal(decoded(t, unhex("0000510b2f696e6465782e68746d6c")), ":path: /index.html\n")
    # A Huffman-coded value (RFC 7541 C.4.1's "www.example.com").
    assert_equal(decoded(t, unhex("0000508cf1e3c2e5f23a6ba0ab90f4ff")), ":authority: www.example.com\n")
    # Indexed static entries: GET (17), https (23), :status 200 (25).
    assert_equal(decoded(t, unhex("0000d1d7d9")), ":method: GET\n:scheme: https\n:status: 200\n")


def test_response_round_trip() raises:
    var t = QpackTables()
    var out = ByteBuf(256)
    qpack_begin(out)
    qpack_status(out, t, 200)
    field(out, t, "Content-Type", "text/html; charset=utf-8")  # an exact static entry
    field(out, t, "content-length", "1234")  # a static name
    field(out, t, "X-Custom-Header", "Hello, QPACK")  # all literal
    qpack_status(out, t, 418)  # not in the table
    var back = decoded(t, as_list(out))
    assert_equal(
        back,
        ":status: 200\ncontent-type: text/html; charset=utf-8\ncontent-length: 1234\n"
        + "x-custom-header: Hello, QPACK\n:status: 418\n",
    )
    assert_true(out.readable() < 60, String(out.readable(), " bytes"))


def test_a_value_sent_plain_reads_back_the_same() raises:
    # A response's date goes as it is (`plain`), not Huffman-coded: seven bytes
    # more, and no code for the client to undo on every response. The field is
    # the same literal otherwise: the static name `date` (index 6), no Huffman
    # flag, the length, the value's own bytes; and it decodes to the same.
    var t = QpackTables()
    var date = "Tue, 08 Dec 2026 21:30:00 GMT"
    var coded = ByteBuf(64)
    qpack_begin(coded)
    var prefix = coded.readable()
    field(coded, t, "date", date)
    var plain = ByteBuf(64)
    qpack_begin(plain)
    qpack_field(plain, t, Int("date".unsafe_ptr()), 4, Int(date.unsafe_ptr()), date.byte_length(), plain=True)
    assert_equal(decoded(t, as_list(coded)), "date: Tue, 08 Dec 2026 21:30:00 GMT\n")
    assert_equal(decoded(t, as_list(plain)), "date: Tue, 08 Dec 2026 21:30:00 GMT\n")
    assert_equal(coded.readable() - prefix, 2 + 22)
    assert_equal(plain.readable() - prefix, 2 + 29)
    var wire = as_list(plain)
    assert_equal(Int(wire[prefix]), 0x56)  # a literal, its name static entry 6
    assert_equal(Int(wire[prefix + 1]), 29)  # no Huffman flag, 29 bytes
    assert_equal(text(plain, prefix + 2, 29), date)
    # A value the code doesn't shorten is plain either way.
    var same = ByteBuf(64)
    qpack_begin(same)
    field(same, t, "content-length", "7")
    var also = ByteBuf(64)
    qpack_begin(also)
    qpack_field(also, t, Int("content-length".unsafe_ptr()), 14, Int("7".unsafe_ptr()), 1, plain=True)
    assert_equal(text(same, 0, same.readable()), text(also, 0, also.readable()))


def _instructions(text: StringSpan, encoder: Bool) -> Int:
    var b = unhex(text)
    var consumed = qpack_instructions(Int(b.unsafe_ptr()), len(b), encoder)
    _ = b^
    return consumed


def test_instruction_boundaries() raises:
    assert_equal(_instructions("20 20", True), 2)
    assert_equal(_instructions("3f", True), -QPACK_ENCODER_STREAM_ERROR)
    assert_equal(_instructions("20 00", True), -QPACK_ENCODER_STREAM_ERROR)  # duplicate
    assert_equal(_instructions("41 61 01 62", True), -QPACK_ENCODER_STREAM_ERROR)  # insert
    assert_equal(_instructions("40 7f 80", False), 1)  # partial cancellation
    assert_equal(_instructions("7f 80 80 80 80 80 80 80 80 3f", False), 10)
    assert_equal(_instructions("7f 80 80 80 80 80 80 80 80 40", False), -QPACK_DECODER_STREAM_ERROR)
    assert_equal(_instructions("7f 80 80 80 80 80 80 80 80 80", False), -QPACK_DECODER_STREAM_ERROR)
    assert_equal(_instructions("01", False), -QPACK_DECODER_STREAM_ERROR)
    assert_equal(_instructions("80", False), -QPACK_DECODER_STREAM_ERROR)


def test_refused() raises:
    var t = QpackTables()
    var failed = String("ERR ", QPACK_DECOMPRESSION_FAILED)
    assert_equal(decoded(t, unhex("0100d1")), failed)  # Required Insert Count 1
    assert_equal(decoded(t, unhex("000081")), failed)  # an indexed dynamic entry
    assert_equal(decoded(t, unhex("000010")), failed)  # post-base indexed
    assert_equal(decoded(t, unhex("0000410161")), failed)  # a dynamic name reference
    assert_equal(decoded(t, unhex("0000ff3f")), failed)  # static index 127: past the table
    # A static index whose continuation bytes sum past 2^63: it used to wrap
    # negative, pass the table's bound and index before it (found by
    # tests/fuzz/proto.mojo).
    assert_equal(decoded(t, unhex("0000ff80808080808080807f")), failed)
    assert_equal(decoded(t, unhex("0000ffffffffffffffffff7f")), failed)
    assert_equal(decoded(t, unhex("00005f80808080808080807f")), failed)  # a name reference
    assert_equal(decoded(t, unhex("0000510b2f696e")), failed)  # cut short
    assert_equal(decoded(t, unhex("00")), failed)  # no Base
    assert_equal(decoded(t, unhex("0000510b2f696e6465782e68746d6c"), 40), String("ERR ", QPACK_TOO_LARGE))


def _linear_find(t: QpackTables, name: List[UInt8], value: List[UInt8], mut name_index: Int) -> Int:
    """The lookup `QpackTables.find` replaced: every entry in turn, the name lowercased."""
    name_index = -1
    for i in range(STATIC_ENTRIES):
        var np = 0
        var nn = 0
        var vp = 0
        var vn = 0
        t.entry(i, np, nn, vp, vn)
        if nn != len(name):
            continue
        var same = True
        for k in range(nn):
            var c = Int(name[k])
            if c >= 65 and c <= 90:
                c |= 32
            if Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=np + k)[]) != c:
                same = False
                break
        if not same:
            continue
        if name_index < 0:
            name_index = i
        if vn == len(value):
            var eq = True
            for k in range(vn):
                if Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=vp + k)[] != value[k]:
                    eq = False
                    break
            if eq:
                return i
    return -1


def _bytes_at(p: Int, n: Int, upper: Bool = False) -> List[UInt8]:
    var out = List[UInt8]()
    for k in range(n):
        var c = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + k)[]
        if upper and c >= 97 and c <= 122:
            c -= 32
        out.append(c)
    return out^


def _check_find(t: QpackTables, name: List[UInt8], value: List[UInt8]) raises:
    var want_name = -1
    var want = _linear_find(t, name, value, want_name)
    var got_name = -1
    var got = t.find(Int(name.unsafe_ptr()), len(name), Int(value.unsafe_ptr()), len(value), got_name)
    assert_equal(got, want)
    assert_equal(got_name, want_name)


def test_find_agrees_with_every_entry_in_turn() raises:
    var t = QpackTables()
    var other = List[UInt8]()
    for b in "no-such-value".as_bytes():
        other.append(b)
    for i in range(STATIC_ENTRIES):
        var np = 0
        var nn = 0
        var vp = 0
        var vn = 0
        t.entry(i, np, nn, vp, vn)
        var name = _bytes_at(np, nn)
        var value = _bytes_at(vp, vn)
        _check_find(t, name, value)
        _check_find(t, name, other)
        _check_find(t, _bytes_at(np, nn, upper=True), value)
    for missing in ["x-missing", "content-typf", "", "a-name-longer-than-any-in-the-table"]:
        var name = List[UInt8]()
        for b in missing.as_bytes():
            name.append(b)
        _check_find(t, name, other)
    _ = other^


def test_literals_met_again_decode_the_same() raises:
    # A Huffman-coded literal is decoded once and copied after (`HuffmanMemo`):
    # what comes back must be what decoding gives, for literals that share a
    # slot, for more literals than there are slots, for one too long to be
    # kept, and for one that must not decode at all.
    var t = QpackTables()
    var values = List[String]()
    for i in range(40):
        values.append(String("h2load nghttp2/1.6", i, " localhost:8443 /baseline2?a=1&b=", i * 7))
    values.append(String("x") * 200)  # too long to be kept
    var wires = List[List[UInt8]]()
    for v in values:
        var out = ByteBuf(512)
        qpack_begin(out)
        field(out, t, "user-agent", v)
        wires.append(as_list(out))
    for _ in range(3):
        for i in range(len(values)):
            assert_equal(decoded(t, wires[i]), String("user-agent: ", values[i], "\n"))
    # "www.example.com" Huffman-coded, then the same with a padding byte of
    # zeros: malformed both times, the first decode or not.
    var bad = unhex("0000508cf1e3c2e5f23a6ba0ab90f400")
    assert_true(decoded(t, bad).startswith("ERR"))
    assert_true(decoded(t, bad).startswith("ERR"))
    assert_equal(decoded(t, unhex("0000508cf1e3c2e5f23a6ba0ab90f4ff")), ":authority: www.example.com\n")


def test_a_static_name_writes_as_a_found_one() raises:
    # content-length (static 4, value "0") by its index, as qpack_field
    # finds it by name: the exact entry for "0", a name reference otherwise.
    var t = QpackTables()
    for v in ["0", "1", "42", "123456789", "00"]:
        var a = ByteBuf(64)
        var b = ByteBuf(64)
        var name = String("content-length")
        var value = String(v)
        qpack_field(a, t, Int(name.unsafe_ptr()), name.byte_length(), Int(value.unsafe_ptr()), value.byte_length())
        qpack_static_field(b, t, 4, Int(value.unsafe_ptr()), value.byte_length())
        assert_equal(a.readable(), b.readable(), v)
        for k in range(a.readable()):
            var x = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=a.read_ptr() + k)[]
            var y = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr() + k)[]
            assert_equal(x, y, v)
        _ = name^
        _ = value^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
