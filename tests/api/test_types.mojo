# Date, DateTime, Time, TimeDelta and UUID (mojo_http/api/types.mojo)
# against Pydantic's own answers: tests/api/datetime_vectors.json and
# tests/api/time_vectors.json, recorded by datetime_vectors.py and
# time_vectors.py from Pydantic 2.14. Text as a query parameter is read, and
# JSON values through the codec: the value as written, or the error's type,
# message and context.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import Date, DateTime, Field, Time, TimeDelta, UUID, from_json, to_json
from mojo_http.api.json import quote
from mojo_http.api.types import Invalid, date_from_text, datetime_from_text, time_from_text, timedelta_from_text, uuid_from_text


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


@fieldwise_init
struct OnTime(Copyable):
    var v: Time


@fieldwise_init
struct OnTimeDelta(Copyable):
    var v: TimeDelta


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
    elif v.kind == "time":
        var t = Time(0, 0)
        if time_from_text(v.input, t, why):
            ok = String(t)
            return True
    elif v.kind == "timedelta":
        var td = TimeDelta()
        if timedelta_from_text(v.input, td, why):
            ok = String(td)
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
        elif v.kind == "time":
            out = to_json(from_json[OnTime](doc))
        elif v.kind == "timedelta":
            out = to_json(from_json[OnTimeDelta](doc))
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


def against_pydantic(path: StringSpan) raises:
    var text: String
    with open(String(path), "r") as f:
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
        if v.type[] and v.type[].value() == "crash":
            # Pydantic lets Python's own error out here (a 500 from FastAPI):
            # this layer must refuse the value, in its own words.
            if passed:
                failures.append(String(describe(v), ": accepted as ", ok, " where Pydantic raises"))
            continue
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


def test_against_pydantic() raises:
    against_pydantic("tests/api/datetime_vectors.json")


def test_times_against_pydantic() raises:
    against_pydantic("tests/api/time_vectors.json")


def test_timedeltas_made_and_written() raises:
    assert_equal(String(Time(9, 30)), "09:30:00")
    assert_equal(String(Time(9, 30, 15, 250000, 7200, True)), "09:30:15.250000+02:00")
    assert_equal(String(TimeDelta()), "PT0S")
    assert_equal(String(TimeDelta(days=1, seconds=7384)), "P1DT2H3M4S")
    assert_equal(String(TimeDelta(seconds=90)), "PT1M30S")
    assert_equal(String(TimeDelta(seconds=-300)), "-PT5M")
    assert_equal(String(TimeDelta(days=-1, seconds=86100)), "-PT5M")
    assert_equal(String(TimeDelta(microseconds=1_500_000)), "PT1.5S")
    assert_equal(String(TimeDelta(days=400)), "P1Y35D")
    assert_true(TimeDelta(seconds=-90).negative and TimeDelta(seconds=-90).seconds == 90)
    assert_equal(TimeDelta(seconds=-90).total_seconds(), -90.0)


def _duration(text: String) raises -> String:
    """`text` as a TimeDelta, written; its parts within their bounds."""
    var d = TimeDelta()
    var why = Invalid()
    assert_true(timedelta_from_text(text, d, why), String(text.byte_length(), " bytes: ", why.message()))
    assert_true(d.days >= 0 and d.days <= 999_999_999, String(d.days))
    assert_true(d.seconds >= 0 and d.seconds < 86_400, String(d.seconds))
    assert_true(d.microseconds >= 0 and d.microseconds < 1_000_000, String(d.microseconds))
    return String(d)


def test_a_timedeltas_long_fraction() raises:
    # A fraction is two doubles, digit by digit: past 308 digits both were
    # infinite and their quotient not a number, which a month's or a day's
    # arithmetic took for about -9.2e18 days, accepted. The digits past
    # what a microsecond can show are read and change nothing.
    assert_equal(_duration("P1.5M"), "P45D")
    assert_equal(_duration("PT0.000001S"), "PT0.000001S")
    for digits in [17, 18, 19, 100, 307, 308, 309, 400, 5000]:
        var twos = String("2") * digits
        assert_equal(_duration(String("P1.", twos, "5M")), "P36DT16H", String(digits))
        assert_equal(_duration(String("P0.", twos, "D")), "PT5H20M", String(digits))
        assert_equal(_duration(String("P1.", twos, "W")), "P8DT13H20M", String(digits))
        assert_equal(_duration(String("PT1.", twos, "H")), "PT1H13M20S", String(digits))
        assert_equal(_duration(String("-PT0.", String("9") * digits, "S")), "-PT1S", String(digits))
        assert_equal(_duration(String("PT0,", String("0") * digits, "9S")), "PT0S", String(digits))


def test_constructing_and_writing() raises:
    assert_equal(String(Date(2024, 1, 5)), "2024-01-05")
    assert_equal(String(DateTime(2024, 1, 5, 9, 8, 7)), "2024-01-05T09:08:07")
    assert_equal(String(DateTime(2024, 1, 5, 9, 8, 7, 120, utc_offset=-19800, aware=True)), "2024-01-05T09:08:07.000120-05:30")
    assert_equal(String(DateTime(1, 1, 1, utc_offset=0, aware=True)), "0001-01-01T00:00:00Z")
    assert_equal(String(UUID(0x123E4567E89B12D3, 0xA456426614174000)), "123e4567-e89b-12d3-a456-426614174000")
    assert_true(Date(2024, 1, 5) == Date(2024, 1, 5) and Date(2024, 1, 5) != Date(2024, 1, 6))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
