from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.api import JsonDocument, to_json
from mojo_http.api.json import span
from mojo_http.http.buffer import ByteBuf


def test_document() raises:
    var d = JsonDocument(' {"a":[1,2,[3,4,5]], "A": [], "":{}, "0":null} ')
    assert_true(d.is_object())
    assert_false(d.is_array())
    assert_equal(d.array_count(), 3)
    for i in range(d.array_count()):
        d.reverse_array(i)
        d.rotate_array(i, 4)
    assert_equal(to_json(d), '{"a":[1,[3,5,4],2],"A":[],"":{},"0":null}')
    d.rotate_array(0, -1)
    assert_equal(to_json(d), '{"a":[1,[5,4,3],2],"A":[],"":{},"0":null}')


def test_owned_values() raises:
    var d = JsonDocument(String('["\\u03b1\\u0000",true,false,9007199254740991,-9007199254740991,0.125,{"x":1,"x":2}]'))
    assert_true(d.is_array())
    assert_equal(to_json(d), '["α\\u0000",true,false,9007199254740991,-9007199254740991,0.125,{"x":1,"x":2}]')
    assert_equal(to_json(JsonDocument('"\\uD83D\\uDE00"')), '"😀"')
    # As for typed inputs, JsonReader replaces an unpaired surrogate.
    assert_equal(to_json(JsonDocument('"\\ud800\\u0031\\uDC00"')), '"�1�"')
    assert_equal(to_json(JsonDocument("null")), "null")
    assert_equal(to_json(JsonDocument("1.25e-1")), "0.125")


def test_rejected() raises:
    for s in ["", "01", "1.", "1e-", "1e999", "-9223372036854775809", "true false", "NaN",
              "[,]", "[0,]", "[1 2]", "[1}", "{", '{"a":1,}', '{"x" 0}', '{"a":[[]]}',
              '"\\q"', '"\\uFF"', '"\\uZ000"', '"a\nb"', '"unfinished']:
        var failed = False
        try:
            _ = JsonDocument(s, max_depth=2)
        except:
            failed = True
        assert_true(failed, String("Accepted ", s))
    var d = JsonDocument("[[]]", max_depth=2)
    assert_equal(to_json(d), "[[]]")
    var refused = False
    try:
        d.reverse_array(2)
    except:
        refused = True
    assert_true(refused)


def test_string_boundaries_and_escapes() raises:
    var s = String()
    for n in range(70):
        # Empty names and values and a delimiter at every position in a
        # vector. The decoded quote and backslash must be escaped again.
        var text = String('{"', s, '":"', s, '","\\u0022":"', s, '\\u005c\\u00e9\\u0000","', s, '":""}')
        var want = String('{"', s, '":"', s, '","\\"":"', s, '\\\\é\\u0000","', s, '":""}')
        var doc = JsonDocument(text)
        text = String("changed")
        assert_equal(to_json(doc), want, String("length ", n))
        var buf = ByteBuf(n + 1)
        buf.append_str("prefix")
        doc.write_json(buf)
        buf.append_str(" end")
        assert_equal(String(span(buf.read_ptr(), buf.readable())), String("prefix", want, " end"))
        _ = buf^
        s += "x"


def test_container_ranges_after_moving_children() raises:
    var doc = JsonDocument('{"k":[{"x":[1,2]},[],{"x":[3,4]}],"k":{},"tail":[true,null]}')
    assert_equal(doc.array_count(), 5)
    doc.reverse_array(3)
    doc.reverse_array(0)
    doc.rotate_array(2, -1)
    doc.rotate_array(1, 999)
    doc.rotate_array(4, 1)
    assert_equal(to_json(doc), '{"k":[{"x":[4,3]},[],{"x":[2,1]}],"k":{},"tail":[null,true]}')
    var text = String("0")
    for _ in range(64):
        text = String("[", text, "]")
    assert_equal(to_json(JsonDocument(text)), text)
    var failed = False
    try:
        _ = JsonDocument(String("[", text, "]"), max_depth=65)
    except:
        failed = True
    assert_true(failed)


def test_number_boundaries_in_a_document() raises:
    var doc = JsonDocument('[-0,-0.0,0.00000000000000001,1.00000000000000001,9007199254740991.0,9007199254740993.0,-9223372036854775808,9223372036854775807,1.25e-7]')
    assert_equal(to_json(doc), '[0,-0.0,1e-17,1.0,9007199254740991.0,9007199254740992.0,-9223372036854775808,9223372036854775807,1.25e-07]')


def test_wide_document_grows_past_the_estimates() raises:
    # Force the lists of children and array ranges to grow, with both an
    # early and a late array still addressable after their parent moves.
    var middle = String()
    for _ in range(5000):
        middle += ",[]"
    var d = JsonDocument(String("[[1,2]", middle, ",[3,4]]"))
    assert_equal(d.array_count(), 5003)
    d.reverse_array(5002)
    d.reverse_array(0)
    d.rotate_array(5001, 1)
    assert_equal(to_json(d), String("[[4,3]", middle, ",[2,1]]"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
