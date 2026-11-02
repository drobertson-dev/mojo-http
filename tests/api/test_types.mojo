# Date, DateTime and UUID (mojo_http/api/types.mojo) against Pydantic's own
# answers: tests/api/datetime_vectors.json, recorded by datetime_vectors.py
# from Pydantic 2.14. Text as a query parameter is read, and JSON values
# through the codec: the value as written, or the error's type, message and
# context.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import Date, DateTime, Field, UUID, from_json, to_json
from mojo_http.api.json import quote
from mojo_http.api.types import Invalid, date_from_text, datetime_from_text, uuid_from_text


@fieldwise_init
struct Vector(Copyable):
    var kind: String
    var mode: String
    var input: String
    var ok: Field[Optional[String], default="null"]
    var type: Field[Optional[String], default="null"]
    var msg: Field[Optional[String], default="null"]
    var ctx: Field[Optional[String], default="null"]


@fieldwise_init
struct Vectors(Copyable):
    var pydantic: String
    var vectors: List[Vector]


@fieldwise_init
struct Ctx(Copyable):
    var error: String


@fieldwise_init
struct Item(Copyable):
    var type: String
    var msg: String
    var ctx: Field[Optional[Ctx], default="null"]


@fieldwise_init
struct Detail(Copyable):
    var detail: List[Item]


@fieldwise_init
struct OnDate(Copyable):
    var v: Date


@fieldwise_init
struct OnDateTime(Copyable):
    var v: DateTime


@fieldwise_init
struct OnUUID(Copyable):
    var v: UUID


def text_answer(v: Vector, mut ok: String, mut why: Invalid) -> Bool:
    if v.kind == "date":
        var d = Date(1970, 1, 1)
        if date_from_text(v.input, d, why):
            ok = String(d)
            return True
    elif v.kind == "datetime":
        var dt = DateTime(1970, 1, 1)
        if datetime_from_text(v.input, dt, why):
            ok = String(dt)
            return True
    else:
        var u = UUID(0, 0)
        if uuid_from_text(v.input, u, why):
            ok = String(u)
            return True
    return False


def json_answer(v: Vector, mut ok: String, mut why: Invalid) -> Bool:
    var doc = String('{"v":', v.input, "}")
    try:
        var out: String
        if v.kind == "date":
            out = to_json(from_json[OnDate](doc))
        elif v.kind == "datetime":
            out = to_json(from_json[OnDateTime](doc))
        else:
            out = to_json(from_json[OnUUID](doc))
        ok = String(out[byte = 6 : out.byte_length() - 2])  # {"v":"…"}
        return True
    except e:
        try:
            var d = from_json[Detail](String(e))
            ref item = d.detail[0]
            why.type = "?"
            why.detail = item.ctx[].value().error.copy() if item.ctx[] else String()
            ok = String(item.type, "\t", item.msg)
        except:
            ok = String("unparsed error: ", e)
        return False


def describe(v: Vector) -> String:
    return String(v.kind, " ", v.mode, " ", quote(v.input))


def test_against_pydantic() raises:
    var text: String
    with open("tests/api/datetime_vectors.json", "r") as f:
        text = f.read()
    var all = from_json[Vectors](text)
    var failures = List[String]()
    for k in range(len(all.vectors)):
        ref v = all.vectors[k]
        var ok = String()
        var why = Invalid()
        var passed: Bool
        if v.mode == "text":
            passed = text_answer(v, ok, why)
            if not passed:
                ok = String(why.type, "\t", why.message())
        else:
            passed = json_answer(v, ok, why)
        var want: String
        if v.ok[]:
            want = v.ok[].value().copy()
        else:
            want = String(v.type[].value(), "\t", v.msg[].value())
        var ctx_ok = passed or why.detail == (v.ctx[].value() if v.ctx[] else String())
        if ok != want or not ctx_ok:
            failures.append(String(describe(v), ": ", ok, " (ctx ", quote(why.detail), "), Pydantic: ", want))
    for k in range(min(len(failures), 40)):
        print(failures[k])
    assert_equal(len(failures), 0, String(len(failures), " of ", len(all.vectors), " differ from Pydantic ", all.pydantic))


def test_constructing_and_writing() raises:
    assert_equal(String(Date(2024, 1, 5)), "2024-01-05")
    assert_equal(String(DateTime(2024, 1, 5, 9, 8, 7)), "2024-01-05T09:08:07")
    assert_equal(String(DateTime(2024, 1, 5, 9, 8, 7, 120, utc_offset=-19800, aware=True)), "2024-01-05T09:08:07.000120-05:30")
    assert_equal(String(DateTime(1, 1, 1, utc_offset=0, aware=True)), "0001-01-01T00:00:00Z")
    assert_equal(String(UUID(0x123E4567E89B12D3, 0xA456426614174000)), "123e4567-e89b-12d3-a456-426614174000")
    assert_true(Date(2024, 1, 5) == Date(2024, 1, 5) and Date(2024, 1, 5) != Date(2024, 1, 6))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
