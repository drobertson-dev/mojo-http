# The FastAPI-shaped layer without a network: JSON by reflection (encoding,
# Pydantic's lax decoding, error locations and order, malformed input), the
# text inputs (percent-decoding, numbers, booleans), paths, and the OpenAPI
# document. tests/api/api_check.py compares the HTTP behaviour with FastAPI.

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from http_app.api import (
    Api,
    Body,
    Header,
    Path,
    Query,
    Request,
    Response,
    Route,
)
from http_app.api.api import document_path, router_pattern, unquote
from http_app.api.json import (
    JsonReader,
    from_json,
    parse_bool,
    parse_int,
    to_json,
)
from http_app.api.schema import snake, title, words, swagger_page


@fieldwise_init
struct Tag(Copyable):
    var label: String
    var weight: Int


@fieldwise_init
struct Item(Copyable):
    var name: String
    var price: Float64
    var tags: List[Tag]
    var note: Optional[String]
    var ok: Bool


@fieldwise_init
struct Flags(Copyable):
    var a: Bool
    var n: Int
    var f: Float64


def _errors(text: StringSpan) -> String:
    """The 422 body from_json raises for `text` as an Item ("" if none)."""
    try:
        _ = from_json[Item](text)
        return ""
    except e:
        return String(e)


def _flags(text: StringSpan) raises -> Flags:
    return from_json[Flags](text)


def _valid_json(text: StringSpan) -> Bool:
    var r = JsonReader(text)
    r.skip()
    r.finish()
    return not r.fatal


# ---------------------------------------------------------------- encoding


def test_encode_models() raises:
    var tags = List[Tag]()
    tags.append(Tag('q"b\\s\n\t\x01', 3))
    var it = Item("café ☕", 1.5, tags^, None, True)
    assert_equal(
        to_json(it),
        (
            '{"name":"café'
            ' ☕","price":1.5,"tags":[{"label":"q\\"b\\\\s\\n\\t\\u0001","weight":3}],"note":null,"ok":true}'
        ),
    )
    var some = Optional[String]("x")
    assert_equal(to_json(some), '"x"')
    var empty = List[Int]()
    assert_equal(to_json(empty), "[]")


def test_encode_floats() raises:
    assert_equal(to_json(Float64(1)), "1.0")
    assert_equal(to_json(Float64(0.1)), "0.1")
    assert_equal(to_json(Float64(1e16)), "1e+16")
    assert_equal(to_json(Float64(2.5e-7)), "2.5e-07")
    var inf = Float64(1e308) * 10
    assert_equal(to_json(inf), "null")
    assert_equal(to_json(inf - inf), "null")


# ---------------------------------------------------------------- decoding


def test_decode_round_trip() raises:
    var it = from_json[Item](
        '{"name":"pen","price":2,"tags":[{"label":"a","weight":7}],"ok":true,"note":"n"}'
    )
    assert_equal(it.name, "pen")
    assert_equal(it.price, 2.0)
    assert_equal(it.tags[0].weight, 7)
    assert_equal(it.note.value(), "n")
    var back = from_json[Item](to_json(it))
    assert_equal(to_json(back), to_json(it))


def test_decode_lax_like_pydantic() raises:
    var f = _flags('{"a":"yes","n":"12","f":"2.5"}')
    assert_true(f.a)
    assert_equal(f.n, 12)
    assert_equal(f.f, 2.5)
    f = _flags('{"a":0,"n":7.0,"f":true}')
    assert_false(f.a)
    assert_equal(f.n, 7)
    assert_equal(f.f, 1.0)
    f = _flags('{"a":"OFF","n":false,"f":-3}')
    assert_false(f.a)
    assert_equal(f.n, 0)
    assert_equal(f.f, -3.0)


def test_decode_errors_in_field_order() raises:
    var e = _errors(
        '{"ok":2,"price":"x","name":5,"tags":[{"label":"a"},{"weight":1.5,"label":"b"}]}'
    )
    assert_equal(
        e,
        (
            '{"detail":[{"type":"string_type","loc":["name"],"msg":"Input'
            " should be a valid"
            ' string","input":5},{"type":"float_parsing","loc":["price"],"msg":"Input'
            " should be a valid number, unable to parse string as a"
            ' number","input":"x"},{"type":"missing","loc":["tags",0,"weight"],"msg":"Field'
            ' required","input":{"label":"a"}},{"type":"int_from_float","loc":["tags",1,"weight"],"msg":"Input'
            " should be a valid integer, got a number with a fractional"
            ' part","input":1.5},{"type":"bool_parsing","loc":["ok"],"msg":"Input'
            " should be a valid boolean, unable to interpret"
            ' input","input":2}]}'
        ),
    )


def test_decode_missing_and_optional() raises:
    var e = _errors("{}")
    assert_true(
        '"loc":["name"]' in e
        and '"loc":["price"]' in e
        and '"loc":["tags"]' in e
        and '"loc":["ok"]' in e
    )
    assert_false('"loc":["note"]' in e)  # Optional: None when absent
    var it = from_json[Item](
        '{"name":"a","price":1,"tags":[],"ok":true,"note":null}'
    )
    assert_false(it.note)


def test_decode_repeated_field_last_wins() raises:
    var it = from_json[Item](
        '{"name":5,"name":"last","price":1,"tags":[],"ok":false}'
    )
    assert_equal(it.name, "last")  # and the first one's error is gone


def test_decode_unknown_fields_skipped() raises:
    var it = from_json[Item](
        '{"x":{"y":[1,2,{"z":"\\u00e9"}],"w":null},"name":"a","price":1,"tags":[],"ok":true,"v":[]}'
    )
    assert_equal(it.name, "a")
    # Deep nesting in a skipped value: iterative, so no stack overflow.
    var deep = String('{"x":')
    for _ in range(100_000):
        deep += "["
    for _ in range(100_000):
        deep += "]"
    deep += ',"name":"d","price":1,"tags":[],"ok":true}'
    assert_equal(from_json[Item](deep).name, "d")


def test_decode_strings() raises:
    var it = from_json[Item](
        '{"name":"\\"\\\\\\/\\b\\f\\n\\r\\t\\u00e9\\ud83d\\ude00","price":1,"tags":[],"ok":true}'
    )
    assert_equal(it.name, '"\\/\x08\x0c\n\r\té\U0001F600')
    # A lone surrogate becomes U+FFFD.
    it = from_json[Item](
        '{"name":"a\\ud800b\\udc00","price":1,"tags":[],"ok":true}'
    )
    assert_equal(it.name, "a�b�")


def test_decode_malformed() raises:
    # Python 3.14's json module, which FastAPI reports: its messages, and
    # positions in characters.
    assert_true(
        '"ctx":{"error":"Illegal trailing comma before end of object"}'
        in _errors('{"name":"a",}')
    )
    assert_true('"loc":[11]' in _errors('{"name":"a",}'))
    assert_true(
        '"Illegal trailing comma before end of array"'
        in _errors('{"tags":[1,]}')
    )
    assert_true(
        '"loc":[11]' in _errors('{"name":"é",}')
    )  # characters (byte 12)
    assert_true(
        '"Extra data"'
        in _errors('{"name":"a","price":1,"tags":[],"ok":true} x')
    )
    assert_true('"Expecting value"' in _errors(""))
    # A number takes a fraction or an exponent only when whole: "01" is 0, "1." and "1e" are 1.
    assert_true(
        "\"Expecting ',' delimiter\"" in _errors('{"price":01}')
        and '"loc":[10]' in _errors('{"price":01}')
    )
    assert_true("\"Expecting ',' delimiter\"" in _errors('{"price":1.}'))
    assert_true('"Expecting value"' in _errors('{"price":-}'))
    assert_true("\"Expecting ',' delimiter\"" in _errors('{"price":1e}'))
    assert_true('"Expecting value"' in _errors('{"ok":tru}'))
    assert_true('"Unterminated string starting at"' in _errors('{"name":"abc'))
    assert_true('"Invalid control character at"' in _errors('{"name":"a\nb"}'))
    assert_true('"Invalid \\\\escape"' in _errors('{"name":"\\q"}'))
    assert_true("\"Expecting ':' delimiter\"" in _errors('{"name" "a"}'))
    assert_true("\"Expecting ',' delimiter\"" in _errors('{"tags":[1 2]}'))
    # Malformed JSON is reported alone, as FastAPI does.
    assert_equal(_errors('{"name":5,').count('"type"'), 1)


def test_decode_wrong_shapes() raises:
    assert_true('"type":"model_attributes_type","loc":[]' in _errors("[1,2]"))
    assert_true('"type":"list_type","loc":["tags"]' in _errors('{"tags":"no"}'))
    assert_true(
        '"type":"model_attributes_type","loc":["tags",0]'
        in _errors('{"tags":[3]}')
    )
    assert_true(
        '"type":"int_parsing_size"'
        in _errors('{"tags":[{"label":"a","weight":99999999999999999999}]}')
    )


def test_valid_json_checker() raises:
    assert_true(
        _valid_json('{"a":[1,2.5e-3,-0,true,false,null,"x\\u0041"],"b":{}}')
    )
    assert_false(_valid_json('{"a":[1,]}'))
    assert_false(_valid_json("[1] [2]"))


# ------------------------------------------------------------- text inputs


def test_parse_int() raises:
    assert_equal(parse_int("9223372036854775807").value(), 9223372036854775807)
    assert_equal(
        parse_int("-9223372036854775808").value(), -9223372036854775807 - 1
    )
    assert_false(parse_int("9223372036854775808"))
    assert_false(parse_int("-9223372036854775809"))
    assert_equal(parse_int("+5").value(), 5)
    assert_false(parse_int(""))
    assert_false(parse_int("-"))
    assert_false(parse_int("1.5"))
    assert_false(parse_int(" 1"))


def test_parse_bool() raises:
    assert_true(parse_bool("Yes").value())
    assert_true(parse_bool("on").value())
    assert_false(parse_bool("0").value())
    assert_false(parse_bool("F").value())
    assert_false(parse_bool("maybe"))


def test_unquote() raises:
    assert_equal(unquote("%32", False), "2")
    assert_equal(unquote("kitchen%20ware", True), "kitchen ware")
    assert_equal(unquote("a+b", True), "a b")
    assert_equal(unquote("a+b", False), "a+b")
    assert_equal(unquote("%zz%4", True), "%zz%4")  # malformed escapes stay
    assert_equal(unquote("caf%C3%A9", False), "café")
    assert_equal(unquote("bad%FFbyte%C3", False), "bad�byte�")


# ------------------------------------------------------- paths and naming


def test_paths() raises:
    assert_equal(router_pattern("/items/{item_id}"), "/items/:item_id")
    assert_equal(router_pattern("/files/{rest:path}"), "/files/*rest")
    assert_equal(router_pattern("/u/{id:int}/p/{p}"), "/u/:id/p/:p")
    assert_equal(document_path("/files/{rest:path}"), "/files/{rest}")
    assert_equal(document_path("/u/{id:int}/p/{p}"), "/u/{id}/p/{p}")


def test_names() raises:
    assert_equal(title("item_id"), "Item Id")
    assert_equal(title("user-agent"), "User-Agent")
    assert_equal(title("x2y"), "X2Y")
    assert_equal(words("GetItem"), "Get Item")
    assert_equal(words("HTTPStatus"), "HTTP Status")
    assert_equal(words("WhoAmI"), "Who Am I")
    assert_equal(snake("ReadItem"), "read_item")


# --------------------------------------------------------------- document


struct ReadItem(Route):
    comptime Out = Item
    var item_id: Path[Int]
    var q: Query[Optional[String]]
    var tags: Query[List[String]]
    var agent: Header[Optional[String]]

    def handle(self) raises -> Item:
        return Item("x", 1, List[Tag](), None, True)


struct CreateTags(Route):
    comptime Out = List[Tag]
    comptime status = 201
    var tags: Body[List[Tag]]

    def handle(self) raises -> List[Tag]:
        return self.tags.value.copy()


struct Everything(Route):
    """Every kind of input, so that each one's code is compiled."""

    comptime Out = NoneType
    comptime status = 204
    var p: Path[Bool]
    var f: Query[Float64]
    var b: Query[Optional[Bool]]
    var many: Query[Optional[List[Int]]]
    var h: Header[List[String]]
    var body: Body[Optional[Tag]]
    var req: Request
    var res: Response

    def handle(self) raises -> NoneType:
        self.res.header("X-Path", self.req.path())
        return None


def test_openapi() raises:
    var api = Api(title='The "Items" API')
    api.get[ReadItem](
        "/items/{item_id}", summary="Read one", tags="items, read"
    )
    api.post[CreateTags]("/tags")
    api.put[Everything]("/all/{p}")
    var doc = api.openapi()
    assert_true(
        '{"name":"p","in":"path","required":true,"schema":{"type":"boolean","title":"P"}}'
        in doc
    )
    assert_true(
        '{"name":"many","in":"query","required":false,"schema":{"anyOf":[{"items":{"type":"integer"},"type":"array"},{"type":"null"}],"title":"Many"}}'
        in doc
    )
    assert_true(
        '"requestBody":{"content":{"application/json":{"schema":{"anyOf":[{"$ref":"#/components/schemas/Tag"},{"type":"null"}],"title":"Body"}}}}'
        in doc
    )
    assert_true('"204":{"description":"Successful Response"}' in doc)
    assert_true(_valid_json(doc))
    assert_true(
        doc.startswith(
            '{"openapi":"3.1.0","info":{"title":"The \\"Items\\"'
            ' API","version":"0.1.0"}'
        )
    )
    assert_true(
        '"tags":["items","read"],"summary":"Read'
        ' one","operationId":"read_item_items__item_id__get"'
        in doc
    )
    assert_true(
        '{"name":"item_id","in":"path","required":true,"schema":{"type":"integer","title":"Item'
        ' Id"}}'
        in doc
    )
    assert_true(
        '{"name":"q","in":"query","required":false,"schema":{"anyOf":[{"type":"string"},{"type":"null"}],"title":"Q"}}'
        in doc
    )
    assert_true(
        '{"name":"tags","in":"query","required":true,"schema":{"items":{"type":"string"},"type":"array","title":"Tags"}}'
        in doc
    )
    assert_true('{"name":"agent","in":"header","required":false' in doc)
    assert_true(
        '"requestBody":{"content":{"application/json":{"schema":{"items":{"$ref":"#/components/schemas/Tag"},"type":"array","title":"Tags"}}},"required":true}'
        in doc
    )
    assert_true('"201":{"description":"Successful Response"' in doc)
    assert_true('"title":"Response Create Tags Tags Post"' in doc)
    # Components sorted by name; Item's Optional field not required.
    var comps = doc[byte = doc.find('"components"').or_else(-1) :]
    assert_true(comps.find('"HTTPValidationError"').or_else(-1) < comps.find('"Item"').or_else(-1))
    assert_true(comps.find('"Item"').or_else(-1) < comps.find('"Tag"').or_else(-1))
    assert_true(comps.find('"Tag"').or_else(-1) < comps.find('"ValidationError"').or_else(-1))
    assert_true('"required":["name","price","tags","ok"],"title":"Item"' in doc)


def test_swagger_escaping() raises:
    var page = swagger_page("<test>", "</script><script>alert(1)</script>")
    assert_true("&lt;test&gt;" in page)
    assert_false("</script><script>" in page)
    assert_true("\\u003c/script>" in page)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
