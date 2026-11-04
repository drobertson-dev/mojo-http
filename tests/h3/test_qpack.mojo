# QPACK without a dynamic table (`mojo_http/h3/qpack.mojo`): RFC 9204 B.1's
# field section, a Huffman-coded value (RFC 7541 C.4.1's), a response's
# fields encoded and decoded back, and what a table capacity of 0 refuses.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.h3.qpack import (
    QPACK_DECOMPRESSION_FAILED,
    QPACK_OK,
    QPACK_TOO_LARGE,
    QpackTables,
    qpack_begin,
    qpack_decode,
    qpack_field,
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


def decoded(t: QpackTables, wire: List[UInt8], max_list: Int = 16384) -> String:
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
