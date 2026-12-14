from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.api import JsonDocument, to_json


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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
