# The JSON byte writers (mojo_http/api/json.mojo: write_string_bytes,
# encode_bytes, encode_fields_bytes, which the arena's /json and the API
# layer's responses use) against the String writers: strings with each
# character that needs escaping at each position, of lengths around the
# eight-byte scan's edges, and a model's fields with their keys.

from std.testing import assert_equal, TestSuite

from mojo_http.api.json import encode, encode_bytes, encode_fields_bytes, write_string, write_string_bytes
from mojo_http.http.buffer import ByteBuf


@fieldwise_init
struct Inner(Copyable):
    var score: Float64
    var count: Int


@fieldwise_init
struct Row(Copyable):
    var id: Int
    var name: String
    var tags: List[String]
    var active: Bool
    var inner: Inner


def _bytes(b: ByteBuf) -> String:
    return String(unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr()), length=b.readable()
    ))


def test_strings_every_position() raises:
    var specials = ["\"", "\\", "\n", "\x01", "\x1f", "é"]
    for n in range(34):
        var clean = String()
        for _ in range(n):
            clean += "a"
        var want = String()
        write_string(clean, want)
        var got = ByteBuf(8)
        write_string_bytes(clean, got)
        assert_equal(_bytes(got), want)
        for at in range(n):
            for sp in specials:
                var s = String()
                for i in range(n):
                    s += sp if i == at else "b"
                var w = String()
                write_string(s, w)
                var g = ByteBuf(8)
                write_string_bytes(s, g)
                assert_equal(_bytes(g), w, String("n ", n, " at ", at))


def test_model_fields() raises:
    var tags = List[String]()
    tags.append("x")
    tags.append("y\"z")
    var r = Row(7, "na\\me", tags^, True, Inner(2.5, 12))
    var want = String()
    encode(r, want)
    var got = ByteBuf(4)
    encode_bytes(r, got)
    assert_equal(_bytes(got), want)
    var fields = ByteBuf(4)
    fields.append_byte(0x7B)
    encode_fields_bytes(r, fields)
    fields.append_byte(0x7D)
    assert_equal(_bytes(fields), want)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
