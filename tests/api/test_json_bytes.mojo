# The JSON byte writers (mojo_http/api/json.mojo: write_string_bytes,
# encode_bytes, encode_fields_bytes, which the arena's /json and the API
# layer's responses use) against the String writers: strings with each
# character that needs escaping at each position, of lengths around the
# vector scan's edges, and a model's fields with their keys.

from std.testing import assert_equal, TestSuite

from mojo_http.api.json import Flatten, RawJson, encode, encode_bytes, encode_fields_bytes, write_string, write_string_bytes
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


@fieldwise_init
struct Scalars(Copyable):
    var first: Int
    var text: String
    var flag: Bool
    var second_string_in_the_same_object: String
    var last: Int


def test_escaped_strings_and_growth_mid_object() raises:
    # A long name, every control byte, quotes and multi-byte UTF-8. Each
    # string can move the buffer before the next field writes into it.
    var escaped = String()
    for _ in range(4):
        for c in range(32):
            escaped += chr(c)
        escaped += "é😀\\\""
    var strings: List[String] = ["", "a", "1234567890123456", "\t", escaped^]
    for a in strings:
        for b in strings:
            var v = Scalars(Int.min, a.copy(), False, b.copy(), Int.max)
            var want = String("live", '{"first":', Int.min, ',"text":')
            write_string(a, want)
            want += ',"flag":false,"second_string_in_the_same_object":'
            write_string(b, want)
            want += String(',"last":', Int.max, "}")
            for capacity in [0, 12, 64, 128, 192, 512, 4096]:
                var out = ByteBuf(capacity)
                out.append_str("consumedlive")
                out.consume(8)
                encode_bytes(v, out)
                assert_equal(out.to_string(), want)


@fieldwise_init
struct Group(Copyable):
    var group_name: String
    var items: List[String]
    var selected: Bool


def test_string_lists_with_a_following_field() raises:
    var text: List[String] = ["", "a", "é", "😀", "a\tb", "abc", "a\\b", "1234567890123456", "abcdefghijklmnopq"]
    for count in [0, 1, 2, 7, 31, 32, 33, 64, 95]:
        var want = String('live{"group_name":"a","items":[')
        var items = List[String]()
        for i in range(count):
            if i > 0:
                want += ","
            items.append(text[i % len(text)].copy())
            write_string(items[i], want)
        var selected = count % 2 == 0
        want += '],"selected":true}' if selected else '],"selected":false}'
        var g = Group("a", items^, selected)
        for capacity in [0, 12, 33, 128, 1024]:
            var out = ByteBuf(capacity)
            out.append_str("consumedlive")
            out.consume(8)
            encode_bytes(g, out)
            assert_equal(out.to_string(), want)


def test_string_list_at_the_end_of_the_buffer() raises:
    # A list on its own has no model reservation. Leave exactly enough
    # room for each length, one byte too little, or just the separator.
    for n in range(35):
        var plain = String("a") * n
        for extra in ["", "\n", "\"", "\\", "é"]:
            var sample = plain + extra
            var cases: List[List[String]] = [[], [sample.copy()], ["", sample.copy(), "tail"], [sample.copy(), ""]]
            for items in cases:
                var want = String("live")
                encode(items, want)
                for room in [0, 1, n + 3, n + 4, n + 5, want.byte_length() - 4]:
                    var out = ByteBuf(32 + room)
                    out.append_str(String("x") * (out.cap - 4 - room))
                    out.append_str("live")
                    out.consume(out.readable() - 4)
                    encode_bytes(items, out)
                    assert_equal(out.to_string(), want)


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


def test_a_model_as_it_should_read() raises:
    # encode and encode_bytes share their code, so neither checks the other.
    var tags = List[String]()
    tags.append("x")
    tags.append('y"z')
    var got = ByteBuf(4)
    encode_bytes(Row(7, "na\\me", tags^, True, Inner(2.5, 12)), got)
    assert_equal(_bytes(got), '{"id":7,"name":"na\\\\me","tags":["x","y\\"z"],"active":true,"inner":{"score":2.5,"count":12}}')


@fieldwise_init
struct Priced(Copyable):
    var item: Flatten[Inner]
    var total: Int


@fieldwise_init
struct PricedLast(Copyable):
    var total: Int
    var item: Flatten[Inner]


@fieldwise_init
struct Fragment(Copyable):
    var tags: RawJson
    var n: Int


def test_flatten_writes_a_models_fields_among_the_holders() raises:
    var inner = Inner(2.5, 12)
    var first = ByteBuf(4)
    encode_bytes(Priced(Flatten(inner), 30), first)
    assert_equal(_bytes(first), '{"score":2.5,"count":12,"total":30}')
    var last = ByteBuf(4)
    encode_bytes(PricedLast(30, Flatten(inner)), last)
    assert_equal(_bytes(last), '{"total":30,"score":2.5,"count":12}')
    var alone = ByteBuf(4)
    encode_bytes(Flatten(inner), alone)
    assert_equal(_bytes(alone), '{"score":2.5,"count":12}')
    _ = inner^  # an address keeps nothing alive


@fieldwise_init
struct Nested(Copyable):
    var a: Int
    var priced: Flatten[Priced]
    var b: Int


def test_flatten_within_flatten() raises:
    var inner = Inner(2.5, 12)
    var priced = Priced(Flatten(inner), 30)
    var got = ByteBuf(4)
    encode_bytes(Nested(1, Flatten(priced), 2), got)
    assert_equal(_bytes(got), '{"a":1,"score":2.5,"count":12,"total":30,"b":2}')
    _ = priced^  # an address keeps nothing alive
    _ = inner^


def test_raw_json_is_written_as_it_is() raises:
    var tags = String('["a","b\\"c"]')
    var got = ByteBuf(4)
    encode_bytes(Fragment(RawJson(tags), 2), got)
    assert_equal(_bytes(got), String('{"tags":', tags, ',"n":2}'))
    _ = tags^


@fieldwise_init
struct Card(Copyable):
    var title: String
    var section: Flatten[Group]
    var extra: RawJson
    var rank: Int


@fieldwise_init
struct Catalog(Copyable):
    var card: Card
    var suffix: String
    var done: Bool


def test_nested_reservations_survive_growth_and_compaction() raises:
    var raw = String('{"counts":[2,3],"names":["www","xyz"]}')
    for count in [0, 1, 3, 31, 32, 33, 68]:
        var values = List[String]()
        var want = String('live{"card":{"title":"one","group_name":"a","items":[')
        for i in range(count):
            if i != 0:
                want += ","
            if i % 8 == 0 or i == count - 1:
                values.append(String("a\t", i, '"', "m" * 140))
            else:
                values.append(String(i))
            write_string(values[i], want)
        want += String('],"selected":false,"extra":', raw, ',"rank":-1234567890123456}')
        want += ',"suffix":"the end","done":true}'
        var group = Group("a", values^, False)
        var card = Card("one", Flatten(group), RawJson(raw), -1234567890123456)
        var catalog = Catalog(card^, "the end", True)
        for capacity in [0, 31, 128, 250, 512, 1024, 4096]:
            var out = ByteBuf(capacity)
            for _ in range(2):
                out.clear()
                out.append_str("consumedlive")
                out.consume(8)
                encode_bytes(catalog, out)
                assert_equal(out.to_string(), want)
        _ = group^
    _ = raw^


@fieldwise_init
struct Switch(Copyable):
    var enabled: Bool


@fieldwise_init
struct Payload(Copyable):
    var nested: RawJson


def test_key_stores_fit_the_reservation() raises:
    # The first name takes ten bytes. For fields alone its Boolean leaves
    # just five more. Inside an object the brace gives it a sixth.
    var fields = ByteBuf(15)
    encode_fields_bytes(Switch(False), fields)
    assert_equal(_bytes(fields), '"enabled":false')
    var obj = ByteBuf(17)
    encode_bytes(Switch(True), obj)
    assert_equal(_bytes(obj), '{"enabled":true}')
    # An unbounded field takes care of its own storage. There is only
    # room for the key before the value grows the buffer.
    var value = String("[1,2]")
    var raw = ByteBuf(9)
    encode_fields_bytes(Payload(RawJson(value)), raw)
    assert_equal(_bytes(raw), '"nested":[1,2]')
    _ = value^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
