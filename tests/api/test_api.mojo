# The FastAPI-shaped layer without a network: JSON by reflection (encoding,
# Pydantic's lax decoding, error locations and order, malformed input), the
# text inputs (percent-decoding, numbers, booleans), paths, and the OpenAPI
# document. tests/api/api_check.py compares the HTTP behaviour with FastAPI.

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from std.collections import Dict
from std.memory.alloc import unsafe_alloc

from mojo_http.api import Api, Body, Field, Header, IntEnum, IntOneOf, Map, OneOf, Path, Query, Request, Response, Route
from mojo_http.api import HTTPException
from mojo_http.api.api import _exception_parts, document_path, router_pattern, unquote
from mojo_http.api.json import MAX_DETAIL, MAX_ECHO, MAX_LOC_KEY, JsonReader, decode, detail_json, error_json, from_json, parse_bool, parse_int, to_json
from mojo_http.api.schema import Schemas, component, snake, title, words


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
        '{"name":"café ☕","price":1.5,"tags":[{"label":"q\\"b\\\\s\\n\\t\\u0001","weight":3}],"note":null,"ok":true}',
    )
    var some = Optional[String]("x")
    assert_equal(to_json(some), '"x"')
    var empty = List[Int]()
    assert_equal(to_json(empty), "[]")


def test_encode_floats() raises:
    # Integral values take a short path (the integer and ".0"): its edges,
    # against Python's repr of each.
    for pair in [
        ("3.0", "3.0"), ("-2.0", "-2.0"), ("0.0", "0.0"), ("-0.0", "-0.0"),
        ("1e14", "100000000000000.0"), ("999999999999999.0", "999999999999999.0"),
        ("1e15", "1000000000000000.0"), ("-999999999999999.0", "-999999999999999.0"),
        ("-1e15", "-1000000000000000.0"), ("123456789012345.0", "123456789012345.0"),
    ]:
        assert_equal(to_json(atof(pair[0])), pair[1])
    assert_equal(to_json(Float64(1)), "1.0")
    assert_equal(to_json(Float64(0.1)), "0.1")
    assert_equal(to_json(Float64(1e16)), "1e+16")
    assert_equal(to_json(Float64(2.5e-7)), "2.5e-07")
    # Python's repr of each (json.dumps writes a float so), where Mojo 1.2
    # writes a neighbour's digits (the first five) or a tie's odd digit (the
    # next four); then the layouts at their edges.
    for text in [
        "1.0020000000000001e+22",
        "-1.0059999999999999e+22",
        "1.8889465931530242e+22",
        "1.2945809220076821e+17",
        "9.223720368547781e+16",
        "1743746592103460.2",
        "2.9802322387695312e-08",
        "239905980008.20312",
        "100000000000.01562",
        "1e+23",
        "9007199254740992.0",
        "0.0001",
        "1e-05",
        "5e-324",
        "1.7976931348623157e+308",
    ]:
        assert_equal(to_json(atof(text)), text)
    var inf = Float64(1e308) * 10
    assert_equal(to_json(inf), "null")
    assert_equal(to_json(inf - inf), "null")


# ---------------------------------------------------------------- decoding


def test_decode_round_trip() raises:
    var it = from_json[Item]('{"name":"pen","price":2,"tags":[{"label":"a","weight":7}],"ok":true,"note":"n"}')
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
    var e = _errors('{"ok":2,"price":"x","name":5,"tags":[{"label":"a"},{"weight":1.5,"label":"b"}]}')
    assert_equal(
        e,
        '{"detail":[{"type":"string_type","loc":["name"],"msg":"Input should be a valid string","input":5},'
        '{"type":"float_parsing","loc":["price"],"msg":"Input should be a valid number, unable to parse string as a number","input":"x"},'
        '{"type":"missing","loc":["tags",0,"weight"],"msg":"Field required","input":{"label":"a"}},'
        '{"type":"int_from_float","loc":["tags",1,"weight"],"msg":"Input should be a valid integer, got a number with a fractional part","input":1.5},'
        '{"type":"bool_parsing","loc":["ok"],"msg":"Input should be a valid boolean, unable to interpret input","input":2}]}',
    )


def test_decode_missing_and_optional() raises:
    var e = _errors("{}")
    assert_true('"loc":["name"]' in e and '"loc":["price"]' in e and '"loc":["tags"]' in e and '"loc":["ok"]' in e)
    assert_false('"loc":["note"]' in e)  # Optional: None when absent
    var it = from_json[Item]('{"name":"a","price":1,"tags":[],"ok":true,"note":null}')
    assert_false(it.note)


def test_decode_repeated_field_last_wins() raises:
    var it = from_json[Item]('{"name":5,"name":"last","price":1,"tags":[],"ok":false}')
    assert_equal(it.name, "last")  # and the first one's error is gone


def test_decode_unknown_fields_skipped() raises:
    var it = from_json[Item]('{"x":{"y":[1,2,{"z":"\\u00e9"}],"w":null},"name":"a","price":1,"tags":[],"ok":true,"v":[]}')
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
    var it = from_json[Item]('{"name":"\\"\\\\\\/\\b\\f\\n\\r\\t\\u00e9\\ud83d\\ude00","price":1,"tags":[],"ok":true}')
    assert_equal(it.name, '"\\/\x08\x0c\n\r\té\U0001F600')
    # A lone surrogate becomes U+FFFD.
    it = from_json[Item]('{"name":"a\\ud800b\\udc00","price":1,"tags":[],"ok":true}')
    assert_equal(it.name, "a�b�")


def test_decode_malformed() raises:
    # Python 3.14's json module, which FastAPI reports: its messages, and
    # positions in characters.
    assert_true('"ctx":{"error":"Illegal trailing comma before end of object"}' in _errors('{"name":"a",}'))
    assert_true('"loc":[11]' in _errors('{"name":"a",}'))
    assert_true('"Illegal trailing comma before end of array"' in _errors('{"tags":[1,]}'))
    assert_true('"loc":[11]' in _errors('{"name":"é",}'))  # characters (byte 12)
    assert_true('"Extra data"' in _errors('{"name":"a","price":1,"tags":[],"ok":true} x'))
    assert_true('"Expecting value"' in _errors(""))
    # A number takes a fraction or an exponent only when whole: "01" is 0, "1." and "1e" are 1.
    assert_true('"Expecting \',\' delimiter"' in _errors('{"price":01}') and '"loc":[10]' in _errors('{"price":01}'))
    assert_true('"Expecting \',\' delimiter"' in _errors('{"price":1.}'))
    assert_true('"Expecting value"' in _errors('{"price":-}'))
    assert_true('"Expecting \',\' delimiter"' in _errors('{"price":1e}'))
    assert_true('"Expecting value"' in _errors('{"ok":tru}'))
    assert_true('"Unterminated string starting at"' in _errors('{"name":"abc'))
    assert_true('"Invalid control character at"' in _errors('{"name":"a\nb"}'))
    assert_true('"Invalid \\\\escape"' in _errors('{"name":"\\q"}'))
    assert_true('"Expecting \':\' delimiter"' in _errors('{"name" "a"}'))
    assert_true("\"Expecting ',' delimiter\"" in _errors('{"tags":[1 2]}'))
    # Malformed JSON is reported alone, as FastAPI does.
    assert_equal(_errors('{"name":5,').count('"type"'), 1)


def test_decode_wrong_shapes() raises:
    assert_true('"type":"model_attributes_type","loc":[]' in _errors("[1,2]"))
    assert_true('"type":"list_type","loc":["tags"]' in _errors('{"tags":"no"}'))
    assert_true('"type":"model_attributes_type","loc":["tags",0]' in _errors('{"tags":[3]}'))
    assert_true('"type":"int_parsing_size"' in _errors('{"tags":[{"label":"a","weight":99999999999999999999}]}'))


def test_valid_json_checker() raises:
    assert_true(_valid_json('{"a":[1,2.5e-3,-0,true,false,null,"x\\u0041"],"b":{}}'))
    assert_false(_valid_json('{"a":[1,]}'))
    assert_false(_valid_json("[1] [2]"))


# ------------------------------------------------------------- text inputs


def test_parse_int() raises:
    assert_equal(parse_int("9223372036854775807").value(), 9223372036854775807)
    assert_equal(parse_int("-9223372036854775808").value(), -9223372036854775807 - 1)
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
    api.get[ReadItem]("/items/{item_id}", summary="Read one", tags="items, read")
    api.post[CreateTags]("/tags")
    api.put[Everything]("/all/{p}")
    var doc = api.openapi()
    assert_true('{"name":"p","in":"path","required":true,"schema":{"type":"boolean","title":"P"}}' in doc)
    assert_true('{"name":"many","in":"query","required":false,"schema":{"anyOf":[{"items":{"type":"integer"},"type":"array"},{"type":"null"}],"title":"Many"}}' in doc)
    # As FastAPI documents a body alone: titled, and no "required" when
    # it isn't.
    assert_true('"requestBody":{"content":{"application/json":{"schema":{"anyOf":[{"$ref":"#/components/schemas/Tag"},{"type":"null"}],"title":"Body"}}}}' in doc)
    assert_true('"204":{"description":"Successful Response"}' in doc)
    assert_true(_valid_json(doc))
    assert_true(doc.startswith('{"openapi":"3.1.0","info":{"title":"The \\"Items\\" API","version":"0.1.0"}'))
    assert_true('"tags":["items","read"],"summary":"Read one","operationId":"read_item_items__item_id__get"' in doc)
    assert_true('{"name":"item_id","in":"path","required":true,"schema":{"type":"integer","title":"Item Id"}}' in doc)
    assert_true('{"name":"q","in":"query","required":false,"schema":{"anyOf":[{"type":"string"},{"type":"null"}],"title":"Q"}}' in doc)
    assert_true('{"name":"tags","in":"query","required":true,"schema":{"items":{"type":"string"},"type":"array","title":"Tags"}}' in doc)
    assert_true('{"name":"agent","in":"header","required":false' in doc)
    assert_true('"requestBody":{"content":{"application/json":{"schema":{"items":{"$ref":"#/components/schemas/Tag"},"type":"array","title":"Tags"}}},"required":true}' in doc)
    assert_true('"201":{"description":"Successful Response"' in doc)
    assert_true('"title":"Response Create Tags Tags Post"' in doc)
    # Components sorted by name; Item's Optional field not required.
    var comps = doc[byte = doc.find('"components"').or_else(-1) :]
    assert_true(comps.find('"HTTPValidationError"').or_else(-1) < comps.find('"Item"').or_else(-1))
    assert_true(comps.find('"Item"').or_else(-1) < comps.find('"Tag"').or_else(-1))
    assert_true(comps.find('"Tag"').or_else(-1) < comps.find('"ValidationError"').or_else(-1))
    assert_true('"required":["name","price","tags","ok"],"title":"Item"' in doc)


comptime Priority = IntEnum["Priority", 1, 2, 3]


@fieldwise_init
struct Scored(Copyable):
    var priority: Priority
    var level: IntOneOf[1, 2]
    var scores: Map[Int]


@fieldwise_init
struct Ledger(Copyable):
    """`Dict[String, V]` itself, wherever a `Map[V]` could be."""

    var scores: Dict[String, Int]
    var tags: Dict[String, List[String]]
    var extra: Optional[Dict[String, Int]]
    var history: List[Dict[String, Int]]
    var limits: Field[Dict[String, Int], default="{}"]


@fieldwise_init
struct MapLedger(Copyable):
    var scores: Map[Int]
    var tags: Map[List[String]]
    var extra: Optional[Map[Int]]
    var history: List[Map[Int]]
    var limits: Field[Map[Int], default="{}"]


def test_a_dict_is_read_and_written_as_a_map_is() raises:
    var text = String(
        '{"scores":{"b":2,"a":1},"tags":{"x":["p","q"],"y":[]},"extra":{"k":7},'
        '"history":[{"n":1},{},{"n":2,"m":3}],"limits":{"max":9}}'
    )
    var d = from_json[Ledger](text)
    assert_equal(len(d.scores), 2)
    assert_equal(d.scores["b"], 2)
    assert_equal(len(d.tags["x"]), 2)
    assert_equal(d.tags["x"][1], "q")
    assert_equal(len(d.tags["y"]), 0)
    assert_equal(d.extra.value()["k"], 7)
    assert_equal(len(d.history), 3)
    assert_equal(d.history[2]["m"], 3)
    assert_equal(len(d.history[1]), 0)
    assert_equal(to_json(d), text)  # insertion order, as a Map's
    # The same document through the Map types: the same text both ways.
    assert_equal(to_json(from_json[MapLedger](text)), text)
    # Built by hand, written, read back.
    var scores = Dict[String, Int]()
    scores["z"] = 26
    var made = Ledger(scores^, Dict[String, List[String]](), None, List[Dict[String, Int]](), Dict[String, Int]())
    assert_equal(to_json(made), '{"scores":{"z":26},"tags":{},"extra":null,"history":[],"limits":{}}')
    # A field left out takes its default; a null where one is allowed is one.
    var short = from_json[Ledger]('{"scores":{},"tags":{},"extra":null,"history":[]}')
    assert_equal(len(short.limits.value), 0)
    assert_true(not short.extra)
    # A repeated key keeps its last value, in its first place.
    assert_equal(to_json(from_json[Dict[String, Int]]('{"a":1,"b":2,"a":3}')), '{"a":3,"b":2}')
    assert_equal(to_json(from_json[Dict[String, Int]](" { } ")), "{}")


def _refusal[T: Deinitable & Movable](text: StringSpan) -> String:
    try:
        _ = from_json[T](text)
    except e:
        return String(e)
    return String("accepted")


def test_a_dict_refuses_what_a_map_refuses() raises:
    # The same errors, word for word and place for place.
    for text in [
        '{"scores":{"a":"x"},"tags":{},"extra":null,"history":[]}',
        '{"scores":[1],"tags":{},"extra":null,"history":[]}',
        '{"scores":{},"tags":{"t":[1]},"extra":null,"history":[]}',
        '{"scores":{},"tags":{},"extra":{"k":1.5},"history":[]}',
        '{"scores":{},"tags":{},"extra":null,"history":[{"n":true},{"n":null}]}',
        '{"scores":{},"tags":{},"extra":null,"history":[],"limits":"no"}',
        '{"scores":{"a":1,},"tags":{},"extra":null,"history":[]}',
        '{"tags":{},"extra":null,"history":[]}',
    ]:
        var got = _refusal[Ledger](text)
        assert_true(got != "accepted", String("accepted: ", text))
        assert_equal(got, _refusal[MapLedger](text))
    assert_true('"dict_type"' in _refusal[Dict[String, Int]]("[]"))


def test_a_dict_has_a_maps_schema() raises:
    var a = Schemas()
    _ = component[Ledger](a)
    var b = Schemas()
    _ = component[MapLedger](b)
    var doc = a._bodies[0].copy()
    assert_true('"scores":{"additionalProperties":{"type":"integer"},"type":"object"' in doc, doc)
    assert_true('"additionalProperties":{"items":{"type":"string"},"type":"array"' in doc, doc)
    assert_equal(doc.replace("Ledger", "L"), b._bodies[0].replace("MapLedger", "L"))


def test_map_and_int_choices() raises:
    # What docs/API.md promises of them, by hand.
    var d = Dict[String, Int]()
    d["b"] = 2
    var m: Map[Int] = d^  # from a Dict
    m["a"] = 1
    assert_equal(len(m), 2)
    assert_true("a" in m and "z" not in m)
    assert_equal(m["b"], 2)
    m["b"] += 40  # the value in place, as Dict's
    assert_equal(m["b"], 42)
    m["b"] = 2
    var tags = Map[List[String]]()
    tags["x"] = ["a"]
    tags["x"].append("b")  # a nested value, changed in place
    assert_equal(len(tags["x"]), 2)
    var s = Scored(2, 1, m^)
    assert_true(s.priority == 2 and s.level != 2)
    assert_equal(to_json(s), '{"priority":2,"level":1,"scores":{"b":2,"a":1}}')  # insertion order
    var back = from_json[Scored]('{"priority":"3","level":2,"scores":{"x":5}}')
    assert_true(back.priority == 3 and back.level == 2 and back.scores["x"] == 5)
    var raised = False
    try:
        _ = from_json[Scored]('{"priority":4,"level":2,"scores":{}}')
    except e:
        raised = '"type":"enum"' in String(e) and "Input should be 1, 2 or 3" in String(e)
    assert_true(raised)


@fieldwise_init
struct Defaults(Copyable):
    var name: Field[String, default="pen"]
    var nick: Field[Optional[String], default='"ink"']
    var size: Field[OneOf["s", "m"], default='"s"']
    var gone: Field[Optional[Int], default="null"]


def test_field_defaults_in_the_document() raises:
    # A model field's default is JSON, but a String's, which is its text:
    # the document shows each as its JSON (it once quoted the JSON again).
    var s = Schemas()
    _ = component[Defaults](s)
    var doc = s._bodies[0].copy()
    assert_true('"default":"pen"' in doc, doc)
    assert_true('"default":"ink"' in doc, doc)
    assert_true('"default":"s"' in doc, doc)
    assert_true('"default":null' in doc, doc)
    var d = from_json[Defaults]("{}")
    assert_true(d.name[] == "pen" and d.nick[].value() == "ink" and d.size[] == "s" and not d.gone[])


@fieldwise_init
struct Smallest(Copyable):
    var n: Int
    var least: IntOneOf[-9223372036854775807 - 1, 0]


def test_integer_text_past_64_bits() raises:
    # A review found that "-9223372036854775809" became -9223372036854775808
    # through the float fallback (its float rounds into range).
    var raised = String()
    try:
        _ = from_json[Smallest]('{"n":"-9223372036854775809","least":"-9223372036854775809"}')
    except e:
        raised = String(e)
    assert_true(raised.count('"type":"int_parsing_size"') == 2, raised)
    var ok = from_json[Smallest]('{"n":"-9223372036854775808","least":"-9223372036854775808"}')
    assert_true(ok.n == -9223372036854775807 - 1 and ok.least == -9223372036854775807 - 1)
    assert_equal(from_json[Smallest]('{"n":"2.0","least":"0"}').n, 2)  # a float's text still


def test_map_repeated_keys_like_fastapi() raises:
    # FastAPI validates what json.loads makes: the last value, in its key's
    # first place. A review found the overwritten value's error stayed.
    var m = from_json[Scored]('{"priority":1,"level":1,"scores":{"a":"bad","b":2,"a":1}}')
    assert_equal(to_json(m), '{"priority":1,"level":1,"scores":{"a":1,"b":2}}')
    var raised = String()
    try:
        _ = from_json[Scored]('{"priority":1,"level":1,"scores":{"a":1,"b":"y","a":"z","c":"w"}}')
    except e:
        raised = String(e)
    var za = raised.find('"input":"z"').or_else(-1)
    var yb = raised.find('"input":"y"').or_else(-1)
    var wc = raised.find('"input":"w"').or_else(-1)
    assert_true(za >= 0 and yb > za and wc > yb, raised)  # a's place, then b, c


@fieldwise_init
struct Lists(Copyable):
    var tags: List[Int]
    var notes: List[Int]


def _lists_body(n: Int, third: StringSpan) -> String:
    """`{"tags":[n bad items],"notes":[n bad items],third:[n bad items]}`."""
    var items = String("[[]")
    for _ in range(n - 1):
        items += ",[]"
    items += "]"
    return String('{"tags":', items, ',"notes":', items, ',"', third, '":', items, "}")


def _lists_steps(body: StringSpan, errors: Int) raises -> Int:
    """What forgetting and ordering errors cost while `body` was decoded as
    a Lists (`JsonReader.steps`); it must leave `errors`."""
    var slot = unsafe_alloc[Lists](1)
    var r = JsonReader(body)
    r.room = 1 << 60  # every error held: this is about what forgetting them costs
    decode[Lists](r, Int(slot))
    r.finish()
    _ = slot.unsafe_take_pointee()
    assert_false(r.fatal)
    assert_equal(len(r.errors), errors)
    # With the room an answer has, the cost is within the same bound.
    var usual = JsonReader(body)
    decode[Lists](usual, Int(slot))
    usual.finish()
    _ = slot.unsafe_take_pointee()
    slot.unsafe_free()
    assert_true(usual.steps <= 4 * body.byte_length(), String(usual.steps))
    assert_equal(len(usual.errors) > 0, errors > 0)
    return r.steps


def _repeats_body(m: Int, k: Int, again: StringSpan) -> String:
    """`{"tags":[],"notes":[m bad items],again,again,...}`, `again` k times."""
    var out = String('{"tags":[],"notes":[[]')
    for _ in range(m - 1):
        out += ",[]"
    out += "]"
    for _ in range(k):
        out += String(",", again)
    out += "}"
    return out^


def test_a_repeated_key_costs_what_it_forgets() raises:
    # A key that comes again drops the errors of its earlier value. What
    # that costs is counted, not timed: it follows the errors dropped,
    # never the errors held times the keys repeated. (Dropping them one at
    # a time from under the other field's cost the square of the errors;
    # one pass over all the errors per repeated key, the errors times the
    # repeats: seconds for one body, either way.)
    comptime N = 100_000
    # Two fields' errors, then the first field again with as many.
    var body = _lists_body(N, "tags")
    var steps = _lists_steps(body, 2 * N)
    assert_true(steps <= 4 * body.byte_length(), String("one repeat over ", 2 * N, " errors: ", steps, " steps for ", body.byte_length(), " bytes"))
    # A field's errors, then the other key again and again: with no errors
    # of its own, with one each time, and with one under the other's.
    body = _repeats_body(N, 30_000, '"tags":[]')
    steps = _lists_steps(body, N)
    assert_true(steps <= 4 * body.byte_length(), String("30000 repeats over ", N, " errors: ", steps, " steps for ", body.byte_length(), " bytes"))
    body = _repeats_body(N, 30_000, '"tags":[[]]')
    steps = _lists_steps(body, N + 1)
    assert_true(steps <= 4 * body.byte_length(), String("30000 repeats with an error each over ", N, " errors: ", steps, " steps for ", body.byte_length(), " bytes"))
    body = _repeats_body(N, 15_000, '"tags":[[]],"notes":[[]]')
    steps = _lists_steps(body, 2)
    assert_true(steps <= 4 * body.byte_length(), String("15000 repeats of both keys: ", steps, " steps for ", body.byte_length(), " bytes"))
    # A model inside a list, each with a key repeated under another's errors.
    body = String('{"tags":[[],[]],"notes":[{}],"tags":[{}]}')
    assert_true(_lists_steps(body, 2) <= 4 * body.byte_length())
    # What is kept is the other field's errors and the last value's, in
    # field order.
    var r = JsonReader('{"tags":[[],[]],"notes":[{},1,{}],"tags":[2,"x"]}')
    var slot = unsafe_alloc[Lists](1)
    decode[Lists](r, Int(slot))
    r.finish()
    _ = slot.unsafe_take_pointee()
    slot.unsafe_free()
    assert_equal(len(r.errors), 3)
    assert_true('"loc":["tags",1]' in r.errors[0], r.errors[0])
    assert_true('"loc":["notes",0]' in r.errors[1], r.errors[1])
    assert_true('"loc":["notes",2]' in r.errors[2], r.errors[2])
    # The same whichever way the earlier errors lie: last, under another
    # field's, forgotten twice, and with a field missing.
    assert_equal(_raised[Lists]('{"notes":[[]],"tags":[[]],"tags":[1,{}]}').count('"loc":'), 2)
    var both = _raised[Lists]('{"notes":[[]],"tags":[[]],"notes":[1,{},{}],"tags":[1,1,1,"x"],"notes":[2,{}]}')
    assert_equal(both.count('"loc":'), 2)
    assert_true('"loc":["tags",3]' in both and both.find('"loc":["notes",1]').or_else(-1) > both.find('"loc":["tags",3]').or_else(-1), both)
    var gone = _raised[Lists]('{"notes":[[]],"notes":[[],[]],"notes":3}')
    assert_equal(gone.count('"loc":'), 2)
    assert_true('"type":"missing","loc":["tags"]' in gone and gone.find('"loc":["notes"]').or_else(-1) > gone.find('"loc":["tags"]').or_else(-1), gone)
    assert_equal(_raised[Lists]('{"notes":[[]],"tags":[[]],"notes":[],"tags":[]}'), "")


def _raised[T: Movable & Deinitable](text: StringSpan) -> String:
    """The 422 body from_json raises for `text` as a T ("" if none)."""
    try:
        _ = from_json[T](text)
        return ""
    except e:
        return String(e)


def test_an_error_leaves_out_a_long_input() raises:
    # A missing field's input is the whole object, once per field: an
    # object of 100 kB lacking four of an Item's fields was answered with
    # 400 kB. Past MAX_ECHO an error says everything but the input.
    var raised = _raised[Item](String('{"name":"', String("A") * 100_000, '"}'))
    assert_equal(raised.count('"type":"missing"'), 3)  # price, tags, ok
    assert_equal(raised.count('"input"'), 0)
    assert_true(raised.byte_length() < 1000, String(raised.byte_length()))
    assert_true(raised.startswith('{"detail":[{"type":"missing","loc":["price"],"msg":"Field required"},{'), raised)
    # A wrong type's too, and an error with a context keeps the context.
    raised = _raised[Item](String('{"name":"a","price":"', String("9") * 5000, 'x","tags":[],"ok":true}'))
    assert_equal(raised, '{"detail":[{"type":"float_parsing","loc":["price"],"msg":"Input should be a valid number, unable to parse string as a number"}]}')
    raised = _raised[Scored](String('{"priority":1,"level":"', String("q") * 5000, '","scores":{}}'))
    assert_equal(raised.count('"input"'), 0)
    assert_true(raised.find('"ctx":{').or_else(-1) > 0 and raised.byte_length() < 1000, String(raised.byte_length()))
    # MAX_ECHO bytes are still repeated; one more are not.
    var most = String('"', String("b") * (MAX_ECHO - 2), '"')
    assert_equal(error_json("int_type", '"n"', "m", most), String('{"type":"int_type","loc":["n"],"msg":"m","input":', most, "}"))
    assert_equal(error_json("int_type", '"n"', "m", String(most, " ")), '{"type":"int_type","loc":["n"],"msg":"m"}')


def test_a_422_holds_the_errors_that_fit() raises:
    # Three bytes of body made 135 of answer: 40,000 bad items, 120 kB, were
    # answered with 3.7 MB. The body stops at MAX_DETAIL, at a whole error.
    var raised = _raised[Lists](_lists_body(20_000, "tagz"))
    assert_true(raised.byte_length() <= MAX_DETAIL, String(raised.byte_length()))
    assert_true(raised.byte_length() > MAX_DETAIL - 200, String(raised.byte_length()))
    var item = '{"type":"int_type","loc":["tags",0],"msg":"Input should be a valid integer","input":[]}'
    assert_true(raised.startswith(String('{"detail":[', item, ",")), String(raised[byte=0:200]))
    assert_true(raised.endswith(',"msg":"Input should be a valid integer","input":[]}]}'), String(raised[byte = raised.byte_length() - 100 :]))
    var shown = raised.count('"type":"int_type"')
    assert_true(shown > 1000 and shown < 40_000, String(shown))
    assert_equal(raised.count(String('"loc":["tags",', shown - 1, "]")), 1)  # in order, none skipped
    # Errors that fit are all there.
    var few = List[String]()
    for _ in range(100):
        few.append(item)
    assert_equal(detail_json(few).byte_length(), 100 * (item.byte_length() + 1) + 12)


@fieldwise_init
struct Wide(Copyable):
    var a: Int
    var b: Int
    var c: Int
    var d: Int
    var e: Int
    var f: Int
    var g: Int
    var h: Int
    var i: Int
    var j: Int
    var k: Int
    var l: Int
    var m: Int
    var n: Int
    var o: Int
    var p: Int


@fieldwise_init
struct Rows(Copyable):
    var rows: List[Wide]
    var named: Map[Wide]


def _held[T: Movable & Deinitable](body: StringSpan, room: Int) -> Tuple[Int, Int, String]:
    """Decoding `body` as a T: the most errors held at once, how many are
    left, and the 422."""
    var slot = unsafe_alloc[T](1)
    var r = JsonReader(body)
    if room > 0:
        r.room = room
    decode[T](r, Int(slot))
    r.finish()
    _ = slot.unsafe_take_pointee()
    slot.unsafe_free()
    return (r.most, len(r.errors), r.detail())


def _empty_rows(n: Int) -> String:
    """`{"rows":[{},{},...]}`: three bytes an item, sixteen errors each."""
    var out = String('{"rows":[{}')
    for _ in range(n - 1):
        out += ",{}"
    out += '],"named":{}}'
    return out^


def _empty_named(n: Int) -> String:
    var out = String('{"rows":[],"named":{"k0":{}')
    for k in range(1, n):
        out += String(',"k', k, '":{}')
    out += "}}"
    return out^


def test_the_errors_held_while_decoding_dont_follow_the_body() raises:
    # An item `{}` of a model with sixteen required fields is sixteen
    # errors for three bytes, and every one was held until the answer was
    # cut to its 256 KiB: 320,000 errors for a body of 60 kB. What is held
    # now is what an answer has room for, the same for a body ten times
    # the size; the answers are the ones every error held gives.
    var small = _held[Rows](_empty_rows(2_000), 0)
    var large = _held[Rows](_empty_rows(20_000), 0)
    var all = _held[Rows](_empty_rows(20_000), 1 << 60)
    assert_equal(all[0], 320_000)  # every error held: what it was
    assert_equal(all[1], 320_000)
    assert_true(large[0] < 4_000, String("errors held at the most: ", large[0]))
    assert_equal(large[0], small[0])
    assert_equal(large[1], small[1])
    assert_true(large[2] == all[2], "the answer is the one every error gives")
    assert_true(large[2].byte_length() > MAX_DETAIL - 200 and large[2].byte_length() <= MAX_DETAIL, String(large[2].byte_length()))
    # A Map's values the same.
    small = _held[Rows](_empty_named(2_000), 0)
    large = _held[Rows](_empty_named(20_000), 0)
    all = _held[Rows](_empty_named(20_000), 1 << 60)
    assert_equal(all[0], 320_000)
    assert_true(large[0] < 4_000, String("errors held at the most: ", large[0]))
    assert_equal(large[0], small[0])
    assert_true(large[2] == all[2], "the answer is the one every error gives")
    # A key repeated under another's errors for as long as the body lasts
    # leaves no emptied places behind.
    var again = String('{"tags":[[]],"notes":[[]]')
    for _ in range(30_000):
        again += ',"tags":[[]],"notes":[[]]'
    again += "}"
    var kept = _held[Lists](again, 0)
    assert_true(kept[0] < 4_000, String(kept[0]))
    assert_equal(kept[1], 2)
    # Within what an answer has room for nothing is let go.
    var few = _held[Rows](_empty_rows(100), 0)
    assert_equal(few[0], 1600)
    assert_equal(few[1], 1600)
    # The items read after that are counted, not kept: a list past its
    # `max_length` still says how long it is.
    var long = String('{"codes":[[]')
    for _ in range(9_999):
        long += ",[]"
    long += "]}"
    var capped = _held[Capped](long, 0)
    assert_equal(capped[2], String('{"detail":[{"type":"too_long","loc":["codes"],"msg":"List should have at most 5000 items after validation, not 10000","ctx":{"field_type":"List","max_length":5000,"actual_length":10000}}]}'))
    assert_true(capped[0] < 4_000, String(capped[0]))


@fieldwise_init
struct Capped(Copyable):
    var codes: Field[List[Int], max_length=5000]


@fieldwise_init
struct Leaf(Copyable):
    var a: Int
    var b: List[Int]
    var c: Map[Int]


@fieldwise_init
struct Tree(Copyable):
    var x: List[Leaf]
    var y: Map[List[Int]]
    var z: Leaf
    var w: Int


struct Dice(Movable):
    var state: Int

    def __init__(out self, seed: Int):
        self.state = seed

    def roll(mut self, n: Int) -> Int:
        self.state = (self.state * 6364136223846793005 + 1442695040888963407) & 0x7FFFFFFFFFFFFFFF
        return (self.state >> 33) % n


def _an_int(mut d: Dice) -> String:
    var k = d.roll(6)
    if k < 3:
        return String(d.roll(100))
    if k == 3:
        return "[]"
    if k == 4:
        return String('"', "s" * d.roll(40), '"')
    return "{}"


def _ints(mut d: Dice, most: Int) -> String:
    if d.roll(12) == 0:
        return "7"  # not a list
    var out = String("[")
    for k in range(d.roll(most)):
        out += String("," if k > 0 else "", _an_int(d))
    out += "]"
    return out^


def _int_map(mut d: Dice, most: Int, repeats: Bool) -> String:
    if d.roll(12) == 0:
        return "[]"  # not an object
    var out = String("{")
    var n = d.roll(most)
    for k in range(n):
        var key = d.roll(n) if repeats and d.roll(4) == 0 else k
        out += String("," if k > 0 else "", '"k', key, '":', _an_int(d))
    out += "}"
    return out^


def _a_leaf(mut d: Dice, most: Int, repeats: Bool) -> String:
    if d.roll(15) == 0:
        return "3"
    var out = String("{")
    var n = d.roll(6)
    for k in range(n):
        var which = d.roll(4)
        out += "," if k > 0 else ""
        if which == 0:
            out += String('"a":', _an_int(d))
        elif which == 1:
            out += String('"b":', _ints(d, most))
        elif which == 2:
            out += String('"c":', _int_map(d, most, repeats))
        else:
            out += '"other":1'
    out += "}"
    return out^


def _a_tree(mut d: Dice, most: Int, repeats: Bool) -> String:
    """A body for a Tree: its members in any order, some missing, some
    twice; values of the right shape with bad leaves, or of the wrong one.
    `repeats`: a Map's keys may come again too."""
    var out = String("{")
    var n = 1 + d.roll(7)
    for k in range(n):
        var which = d.roll(4)
        out += "," if k > 0 else ""
        if which == 0:
            out += '"x":['
            for j in range(d.roll(most)):
                out += String("," if j > 0 else "", _a_leaf(d, most, repeats))
            out += "]"
        elif which == 1:
            out += '"y":{'
            var m = d.roll(most)
            for j in range(m):
                var key = d.roll(m) if repeats and d.roll(4) == 0 else j
                out += String("," if j > 0 else "", '"q', key, '":', _ints(d, most))
            out += "}"
        elif which == 2:
            out += String('"z":', _a_leaf(d, most, repeats))
        else:
            out += String('"w":', _an_int(d))
    out += "}"
    return out^


def _answers(body: StringSpan, room: Int) -> Tuple[String, String, Int]:
    """The 422 for `body` as a Tree when an answer has `room` bytes: with
    the errors that fit held, and with every error held; and the most
    errors the first held."""
    var slot = unsafe_alloc[Tree](1)
    var r = JsonReader(body)
    r.room = room
    decode[Tree](r, Int(slot))
    r.finish()
    _ = slot.unsafe_take_pointee()
    var all = JsonReader(body)
    all.room = 1 << 60
    decode[Tree](all, Int(slot))
    all.finish()
    _ = slot.unsafe_take_pointee()
    slot.unsafe_free()
    if r.fatal or all.fatal:
        return (String("fatal" if r.fatal else ""), String("fatal" if all.fatal else ""), 0)
    return (detail_json(r.errors, room), detail_json(all.errors, room), r.most)


def test_holding_the_errors_that_fit_gives_the_same_answer() raises:
    # Three thousand bodies of lists, Maps and models inside one another,
    # members in any order and repeated, with answers either side of what
    # has room (2000 bytes here, so that small bodies are past it): the
    # 422 is the same, byte for byte, as when every error is held.
    var d = Dice(20261129)
    var past = 0
    var within = 0
    var most = 0
    for n in range(3000):
        var body = _a_tree(d, 3 + n % 14, False)
        var got = _answers(body, 2000)
        assert_true(got[0] == got[1], String("body ", n, ": ", body, "\n held: ", got[0], "\n all:  ", got[1]))
        if got[1].byte_length() > 1800:
            past += 1
        elif got[1].byte_length() > 13:
            within += 1
        most = max(most, got[2])
    assert_true(past > 300 and within > 300, String(past, " past, ", within, " within"))
    assert_true(most < 600, String(most))
    # A Map's key that comes again after the Map's errors have passed what
    # has room is not looked at: such a body may be answered with errors
    # its later values withdrew, never with fewer than it has when it has
    # any, and a body within the room is answered as ever.
    var differ = 0
    for n in range(3000):
        var body = _a_tree(d, 3 + n % 14, True)
        var got = _answers(body, 2000)
        if got[0] != got[1]:
            differ += 1
            assert_true(got[1].byte_length() > 1800 or got[0].byte_length() > 1800, String("body ", n, ": ", body, "\n held: ", got[0], "\n all:  ", got[1]))
        if got[1].byte_length() > 13:
            assert_true(got[0].byte_length() > 13, String("body ", n, " has errors and was answered with none: ", body))
    assert_true(differ < 300, String(differ, " of 3000 differ"))


def test_a_long_key_is_cut_in_a_location() raises:
    # A Map's key is in the location of every error under it.
    var key = String("k") * (MAX_LOC_KEY - 1) + "é" + String("z") * 50_000
    var raised = _raised[Scored](String('{"priority":1,"level":1,"scores":{"', key, '":"x","short":"y"}}'))
    var cut = String('"loc":["scores","', String("k") * (MAX_LOC_KEY - 1), '..."]')
    assert_equal(raised.count(cut), 1)
    assert_equal(raised.count('"loc":["scores","short"]'), 1)
    assert_true(raised.byte_length() < 1000, String(raised.byte_length()))
    var whole = String("k") * MAX_LOC_KEY
    raised = _raised[Scored](String('{"priority":1,"level":1,"scores":{"', whole, '":"x"}}'))
    assert_equal(raised.count(String('"loc":["scores","', whole, '"]')), 1)


def _as_exception(text: String) raises -> String:
    """What `text`, an error's, is as an HTTPException: its status, fields
    and detail; "" if it isn't one."""
    var status = 0
    var detail = String()
    var fields = List[String]()
    if not _exception_parts(text, status, detail, fields):
        assert_equal(len(fields), 0)
        return ""
    var out = String(status)
    for f in fields:
        out += String("|", f)
    return String(out, "|", detail)


def test_an_exception_marker_that_isnt_one() raises:
    # An HTTPException travels in its error's text. Text that starts like
    # one and isn't (an application's error that begins with what a client
    # sent) is an ordinary error: a length below zero, or one that wraps
    # past the end, used to end the process in a slice.
    var mark = "\x00mojo_http.api.HTTPException "
    var made = String(HTTPException(404, "Item not found", headers=[("X-A", "b:c"), ("WWW-Authenticate", "Bearer")]))
    assert_true(made.startswith(mark))
    assert_equal(_as_exception(made), "404|X-A|b:c|WWW-Authenticate|Bearer|Item not found")
    assert_equal(_as_exception(String(HTTPException(418, ""))), "418|")
    assert_equal(_as_exception(String(mark, "200 1 1:a3:abcrest")), "200|a|abc|rest")
    assert_equal(_as_exception(String(mark, "200 1 -3:abc")), "")  # a negative length
    assert_equal(_as_exception(String(mark, "200 1 1:a-1:bc")), "")
    assert_equal(_as_exception(String(mark, "200 1 9223372036854775807:abc")), "")  # one that wraps
    assert_equal(_as_exception(String(mark, "200 1 1:a9223372036854775806:bc")), "")
    assert_equal(_as_exception(String(mark, "200 1 4:abc")), "")  # past the end
    assert_equal(_as_exception(String(mark, "200 -1 x")), "")  # a negative count
    assert_equal(_as_exception(String(mark, "200 9223372036854775807 1:a1:b")), "")  # more fields than text
    assert_equal(_as_exception(String(mark, "200 2 1:a1:b")), "")  # fewer fields than said
    assert_equal(_as_exception(String(mark, "200 1 1:a")), "")
    assert_equal(_as_exception(String(mark, "200 1 :a1:b")), "")
    assert_equal(_as_exception(String(mark, "200 1 x:a1:b")), "")
    assert_equal(_as_exception(String(mark, "199 0 x")), "")
    assert_equal(_as_exception(String(mark, "1000 0 x")), "")
    assert_equal(_as_exception(String(mark, "200")), "")
    assert_equal(_as_exception(String(mark, "200 ")), "")
    assert_equal(_as_exception(String(mark, "")), "")
    assert_equal(_as_exception("mojo_http.api.HTTPException 200 0 x"), "")


def _marked(rest: List[UInt8]) -> String:
    """The marker and then `rest`, bytes that needn't be text."""
    var b = List[UInt8]("\x00mojo_http.api.HTTPException ".as_bytes())
    b.extend(Span(rest))
    return String(unsafe_from_utf8=Span(b))


def test_an_exception_marker_before_any_bytes() raises:
    # The lengths are in bytes, and what follows the marker in an
    # application's error may be anything: a length that ended inside a
    # character, or a number that began in one, used to end the process in
    # a slice of text.
    var mark = "\x00mojo_http.api.HTTPException "
    var made = String(HTTPException(404, "pas trouvé 🙂", headers=[("X-Né", "é:1"), ("X-B", "日本")]))
    assert_equal(_as_exception(made), "404|X-Né|é:1|X-B|日本|pas trouvé 🙂")
    assert_equal(_as_exception(String(mark, "200 1 3:aé2:éd")), "200|aé|é|d")
    assert_equal(_as_exception(String(mark, "200 1 1:é1:bd")), "")  # a name that ends inside a character
    assert_equal(_as_exception(String(mark, "200 1 2:aé1:bd")), "")
    assert_equal(_as_exception(String(mark, "200 1 1:a1:éd")), "")  # a value that does
    assert_equal(_as_exception(String(mark, "200 1 1:a2:b🙂")), "")
    assert_equal(_as_exception(String(mark, "200 1 1:a3:🙂")), "")
    assert_equal(_as_exception(String(mark, "200 1 2:éé1:bd")), "")  # one that begins inside the next
    assert_equal(_as_exception(String(mark, "200 1 1:a1:b")), "200|a|b|")
    assert_equal(_as_exception(String(mark, "200 1 1:a1:é")), "")  # and at the text's end
    assert_equal(_as_exception(String(mark, "é200 0 x")), "")
    assert_equal(_as_exception(String(mark, "200 é0 x")), "")
    assert_equal(_as_exception(String(mark, "200 0 é")), "200|é")
    # Bytes that are no character at all.
    assert_equal(_as_exception(_marked([0x32, 0x30, 0x30, 0x20, 0x31, 0x20, 0x31, 0x3A, 0xFF, 0x31, 0x3A, 0xFE, 0x64])), "")  # 200 1 1:<ff>1:<fe>d
    assert_equal(_as_exception(_marked([0x32, 0x30, 0x30, 0x20, 0x31, 0x20, 0x31, 0x3A, 0xC3, 0x31, 0x3A, 0xA9, 0x64])), "")  # an é in halves
    assert_equal(_as_exception(_marked([0x80, 0x32, 0x30, 0x30, 0x20, 0x30, 0x20, 0x78])), "")  # a continuation byte first
    assert_equal(_as_exception(_marked([0x32, 0x30, 0x30, 0x80, 0x20, 0x30, 0x20, 0x78])), "")
    assert_equal(_as_exception(_marked([0x32, 0x30, 0x30, 0x20, 0x31, 0x20, 0x80, 0x31, 0x3A, 0x61, 0x31, 0x3A, 0x62])), "")
    assert_equal(_as_exception(_marked([0x32, 0x30, 0x30, 0x20, 0x31, 0x20, 0x31, 0x3A, 0x61, 0x31, 0x80, 0x3A, 0x62])), "")
    # The detail is what was raised, as it was: its bytes, not read.
    var status = 0
    var detail = String()
    var fields = List[String]()
    assert_true(_exception_parts(_marked([0x34, 0x30, 0x30, 0x20, 0x30, 0x20, 0xA9, 0xFF, 0x61]), status, detail, fields))
    assert_equal(status, 400)
    assert_equal(len(fields), 0)
    assert_equal(detail.byte_length(), 3)
    assert_equal(Int(detail.as_bytes()[0]), 0xA9)
    assert_equal(Int(detail.as_bytes()[1]), 0xFF)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
