"""JsonDocument against the implementation it replaced (kept below as
OldDocument, as it was at 0.0.10): the same text written back, after the
same reversals and rotations, for random documents; and the same failures
for broken ones."""
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import JsonDocument, to_json
from mojo_http.api.document import _json_float
from mojo_http.api.json import JsonReader, JsonWritable, encode_bytes, parse_float, parse_int, write_string_bytes
from mojo_http.http.buffer import ByteBuf


comptime _NULL = 0
comptime _BOOL = 1
comptime _INT = 2
comptime _FLOAT = 3
comptime _STRING = 4
comptime _ARRAY = 5
comptime _OBJECT = 6


@fieldwise_init
struct _OldValue(ImplicitlyCopyable, TrivialRegisterPassable):
    """A scalar or an index in the document. Reordering children moves
    neither their strings nor their subtrees."""

    var kind: Int
    var data: Int


@fieldwise_init
struct _OldField(Movable):
    var name: String
    var value: _OldValue


def _old_reverse(mut items: List[_OldValue], start: Int, end: Int):
    var i = start
    var j = end - 1
    while i < j:
        var tmp = items[i]
        items[i] = items[j]
        items[j] = tmp
        i += 1
        j -= 1


struct OldDocument(Movable, JsonWritable):
    """A JSON tree with owned, decoded strings, Int and finite Float64
    numbers. Objects preserve member order and repeated names. Parse up to
    64 levels of containers. Send with `send_json` or encode with `to_json`.

    Arrays are numbered in the order their closing brackets were read.
    Their numbers stay valid when an array is rearranged, including when
    the array moves inside a parent.
    """

    var _root: _OldValue
    var _strings: List[String]
    var _floats: List[Float64]
    var _arrays: List[List[_OldValue]]
    var _objects: List[List[_OldField]]

    def __init__(out self, text: StringSpan, max_depth: Int = 64) raises:
        self._root = _OldValue(_NULL, 0)
        self._strings = List[String]()
        self._floats = List[Float64]()
        self._arrays = List[List[_OldValue]]()
        self._objects = List[List[_OldField]]()
        var r = JsonReader(text)
        var root = self._read(r, min(64, max_depth))
        r.finish()
        if r.fatal:
            raise Error(r.reason)
        self._root = root

    def is_array(self) -> Bool:
        return self._root.kind == _ARRAY

    def is_object(self) -> Bool:
        return self._root.kind == _OBJECT

    def array_count(self) -> Int:
        return len(self._arrays)

    def reverse_array(mut self, i: Int) raises:
        """Reverse the elements of array `i` in place."""
        if i < 0 or i >= self.array_count():
            raise Error("Array index out of range")
        var n = len(self._arrays[i])
        _old_reverse(self._arrays[i], 0, n)

    def rotate_array(mut self, i: Int, by: Int) raises:
        """Rotate array `i` right by `by` places. Negative values rotate left."""
        if i < 0 or i >= self.array_count():
            raise Error("Array index out of range")
        ref items = self._arrays[i]
        var n = len(items)
        if n < 2:
            return
        var k = by % n
        if k < 0:
            k += n
        if k != 0:
            _old_reverse(items, 0, n - k)
            _old_reverse(items, n - k, n)
            _old_reverse(items, 0, n)

    def _read(mut self, mut r: JsonReader, depth: Int) raises -> _OldValue:
        r.ws()
        var c = r.peek()
        if c == ord("[") or c == ord("{"):
            if depth <= 0:
                raise Error("Too many levels in JSON")
            r.i += 1
            r.ws()
            if c == ord("["):
                var items = List[_OldValue]()
                if r.peek() != ord("]"):
                    while True:
                        items.append(self._read(r, depth - 1))
                        r.ws()
                        if r.peek() != ord(","):
                            break
                        r.i += 1
                    if r.peek() != ord("]"):
                        raise Error("Expected ]")
                r.i += 1
                self._arrays.append(items^)
                return _OldValue(_ARRAY, len(self._arrays) - 1)
            var fields = List[_OldField]()
            if r.peek() != ord("}"):
                while True:
                    if r.peek() != ord('"'):
                        raise Error("Expected object key")
                    var name = r.string()
                    r.ws()
                    if r.fatal or r.peek() != ord(":"):
                        raise Error("Invalid object key or missing colon")
                    r.i += 1
                    fields.append(_OldField(name^, self._read(r, depth - 1)))
                    r.ws()
                    if r.peek() != ord(","):
                        break
                    r.i += 1
                    r.ws()
                if r.peek() != ord("}"):
                    raise Error("Expected }")
            r.i += 1
            self._objects.append(fields^)
            return _OldValue(_OBJECT, len(self._objects) - 1)
        if c == ord('"'):
            self._strings.append(r.string())
            if r.fatal:
                raise Error(r.reason)
            return _OldValue(_STRING, len(self._strings) - 1)
        if r.word("true"):
            return _OldValue(_BOOL, 1)
        if r.word("false"):
            return _OldValue(_BOOL, 0)
        if r.word("null"):
            return _OldValue(_NULL, 0)
        var start = r.i
        var form = r.number()
        if form == 1:
            var v = parse_int(r.raw(start))
            if v:
                return _OldValue(_INT, v.value())
        elif form == 2:
            var f = parse_float(r.raw(start))
            if f and f.value() - f.value() == 0:
                self._floats.append(f.value())
                return _OldValue(_FLOAT, len(self._floats) - 1)
        raise Error("Invalid JSON value or number out of range")

    def write_json(self, mut out: ByteBuf):
        self._write(self._root, out)

    def _write(self, v: _OldValue, mut out: ByteBuf):
        var a = v.data
        if v.kind == _ARRAY:
            ref items = self._arrays[a]
            out.append_byte(UInt8(ord("[")))
            for i in range(len(items)):
                if i:
                    out.append_byte(UInt8(ord(",")))
                self._write(items[i], out)
            out.append_byte(UInt8(ord("]")))
        elif v.kind == _OBJECT:
            ref fields = self._objects[a]
            out.append_byte(UInt8(ord("{")))
            for i in range(len(fields)):
                if i:
                    out.append_byte(UInt8(ord(",")))
                write_string_bytes(fields[i].name, out)
                out.append_byte(UInt8(ord(":")))
                self._write(fields[i].value, out)
            out.append_byte(UInt8(ord("}")))
        elif v.kind == _STRING:
            write_string_bytes(self._strings[a], out)
        elif v.kind == _INT:
            out.append_int(a)
        elif v.kind == _FLOAT:
            encode_bytes(self._floats[a], out)
        elif v.kind == _BOOL:
            out.append_str("true" if a else "false")
        else:
            out.append_str("null")


struct Rng:
    var s: UInt64

    def __init__(out self, seed: UInt64):
        self.s = seed

    def next(mut self) -> Int:
        self.s ^= self.s << 13
        self.s ^= self.s >> 7
        self.s ^= self.s << 17
        return Int(self.s & 0x7FFFFFFF)

    def below(mut self, n: Int) -> Int:
        return self.next() % n


def ws(mut rng: Rng) -> String:
    var r = rng.below(10)
    return " " if r == 0 else ("\n\t " if r == 1 else "")


def a_string(mut rng: Rng) -> String:
    var out = String('"')
    var n = rng.below(40)  # its first escape at every place in a word
    for _ in range(n):
        var r = rng.below(44)
        if r == 0:
            out += "\\n"
        elif r == 1:
            out += "\\u00e9"
        elif r == 2:
            out += "\\uD83D\\uDE00"
        elif r == 3:
            out += "\\ud800"  # a lone surrogate
        elif r == 4:
            out += '\\"'
        elif r == 5:
            out += "\\\\"
        elif r == 6:
            out += "é"
        elif r == 7:
            out += "😀"
        elif r == 8:
            out += "\\/"
        elif r == 40:
            out += "\\u0000"
        elif r == 41:
            out += "\\ud800\\u0041"  # a high surrogate, then not a low one
        elif r == 42:
            out += "\\uDBFF\\uDFFF"
        else:
            out += chr(97 + rng.below(26))
    return out + '"'


def a_number(mut rng: Rng) -> String:
    var r = rng.below(14)
    if r == 0:
        return "-0"
    if r == 1:
        return "9007199254740991"
    if r == 2:
        return "-9223372036854775808"
    if r == 3:
        return "1.5"
    if r == 4:
        return "-0.0"
    if r == 5:
        return "1e2"
    if r == 6:
        return "1.25E-1"
    if r == 7:
        return "123456789012345678901234567890"  # out of range for an Int
    if r == 8:
        return "0.1"
    return String(rng.below(1000000) - 500000)


def a_value(mut rng: Rng, depth: Int) -> String:
    var r = rng.below(10 if depth > 0 else 6)
    if r == 0:
        return a_string(rng)
    if r == 1:
        return a_number(rng)
    if r == 2:
        return "true"
    if r == 3:
        return "false"
    if r == 4:
        return "null"
    if r == 5:
        return a_string(rng)
    if r < 8:
        var out = String("[") + ws(rng)
        var n = rng.below(7)
        for i in range(n):
            if i:
                out += "," + ws(rng)
            out += a_value(rng, depth - 1) + ws(rng)
        return out + "]"
    var out = String("{") + ws(rng)
    var n = rng.below(6)
    for i in range(n):
        if i:
            out += "," + ws(rng)
        out += a_string(rng) + ws(rng) + ":" + ws(rng) + a_value(rng, depth - 1)
    return out + "}"


def test_documents_write_back_as_before() raises:
    var rng = Rng(0xC0FFEE)
    for trial in range(4000):
        var text = ws(rng) + a_value(rng, 3 + rng.below(8)) + ws(rng)
        var depth = 64 if rng.below(3) != 0 else 1 + rng.below(10)
        var old_err = String()
        var new_err = String()
        var old_out = String()
        var new_out = String()
        var k = rng.below(21) - 10
        try:
            var d = OldDocument(text, depth)
            for i in range(d.array_count()):
                d.reverse_array(i)
                d.rotate_array(i, k + i)
            old_out = to_json(d)
        except e:
            old_err = String(e)
        try:
            var d = JsonDocument(text, depth)
            for i in range(d.array_count()):
                d.reverse_array(i)
                d.rotate_array(i, k + i)
            new_out = to_json(d)
        except e:
            new_err = String(e)
        assert_equal(new_err, old_err, String("trial ", trial, ": ", text))
        assert_equal(new_out, old_out, String("trial ", trial, ": ", text))


def test_broken_documents_fail_as_before() raises:
    var rng = Rng(77)
    for trial in range(3000):
        var good = a_value(rng, 4)
        var b = List[UInt8]()
        for c in good.as_bytes():
            b.append(c)
        var r = rng.below(4)
        if r == 0 and len(b) > 0:
            b.resize(rng.below(len(b)), 0)  # cut short
        elif r == 1 and len(b) > 0:
            b[rng.below(len(b))] = UInt8(rng.below(128))  # one byte changed (ASCII)
        elif r == 2:
            b.insert(rng.below(len(b) + 1), UInt8(rng.below(32)))  # a control byte
        else:
            b.append(UInt8(ord("]")))  # extra data
        var text = String(unsafe_from_utf8=Span(b))
        var old_err = String()
        var new_err = String()
        var old_out = String()
        var new_out = String()
        try:
            old_out = to_json(OldDocument(text))
        except e:
            old_err = String(e)
        try:
            new_out = to_json(JsonDocument(text))
        except e:
            new_err = String(e)
        assert_equal(new_err, old_err, String("trial ", trial))
        assert_equal(new_out, old_out, String("trial ", trial))


def a_decimal(mut rng: Rng) -> String:
    """A JSON number with a fraction or an exponent: up to 20 digits, with
    leading and trailing zeros, exponents near and past the fast path's."""
    var out = String("-") if rng.below(2) == 0 else String()
    var whole = rng.below(6)
    if whole == 0:
        out += "0"
    else:
        out += chr(49 + rng.below(9))
        for _ in range(whole - 1):
            out += chr(48 + rng.below(10))
    var has_fraction = rng.below(4) != 0
    if has_fraction:
        out += "."
        for _ in range(1 + rng.below(18)):
            out += chr(48 + (0 if rng.below(5) == 0 else rng.below(10)))
    if not has_fraction or rng.below(3) == 0:
        out += "e" if rng.below(2) == 0 else "E"
        var r = rng.below(3)
        if r == 0:
            out += "-"
        elif r == 1:
            out += "+"
        out += String(rng.below(40) if rng.below(4) != 0 else rng.below(400))
    return out


def test_fast_floats_are_the_parsers_doubles() raises:
    var rng = Rng(2026)
    for trial in range(200000):
        var t = a_decimal(rng)
        var want = parse_float(t)
        var got = _json_float(t)
        assert_equal(Bool(got), Bool(want), t)
        if want:
            assert_equal(got.value().to_bits(), want.value().to_bits(), String("trial ", trial, ": ", t))


def test_decimal_tokens_in_documents() raises:
    # The document reader can finish a short fraction before _json_float.
    # Compare whole documents to cover that path and the next delimiter.
    var rng = Rng(7341)
    for trial in range(20000):
        var t = a_decimal(rng)
        if trial & 1:
            t = String("[", t, ",-0.0]")
        var want: String
        var got: String
        try:
            want = to_json(OldDocument(t))
        except e:
            want = String("error ", e)
        try:
            got = to_json(JsonDocument(t))
        except e:
            got = String("error ", e)
        assert_equal(got, want, t)


def test_changing_nested_arrays_between_writes() raises:
    # Each edit can move a previously edited inner array or move
    # elements of an array that has itself been moved.
    var rng = Rng(0xAC4509)
    for width in range(37):
        var text = String('[[],[0],["","α","\\u0000"],[true,{"v":[1,2,3]},null],[')
        for i in range(width):
            if i:
                text += ","
            text += String(i)
        text += "]]"
        var old = OldDocument(text)
        var doc = JsonDocument(text)
        assert_equal(doc.array_count(), old.array_count())
        for j in range(256):
            var a = rng.below(old.array_count())
            if j % 4 == 1:
                old.reverse_array(a)
                doc.reverse_array(a)
            else:
                var k = rng.below(2001) - 1000
                if j % 7 == 0:
                    k = Int.min
                if j % 7 == 3:
                    k = Int.max
                old.rotate_array(a, k)
                doc.rotate_array(a, k)
            assert_equal(to_json(doc), to_json(old))


def _append_to_some_output(text: StringSpan) raises:
    var want = to_json(OldDocument(text))
    var doc = JsonDocument(text)
    for slack in range(-2, 74):
        var b = ByteBuf(max(10, 9 + want.byte_length() + slack))
        b.append_str("abcdefghi")
        b.consume(6)
        doc.write_json(b)
        assert_equal(b.to_string(), String("ghi", want))
        doc.write_json(b)
        assert_equal(b.to_string(), String("ghi", want, want))


def test_document_writes_at_capacity_boundaries() raises:
    for middle in ["false", "true", "{}", "[]", "-9223372036854775808", "-0e0",
                   "1e15", "-1e-4", "5e-324", "1.7976931348623157e308", "null",
                   '"\\ud800\\uDC01\\u000f"', '"\\f\\f\\r\\n\\b"', '"z"', '""', '"😀"']:
        _append_to_some_output(middle)
        var text = String(middle)
        for _ in range(62):
            text = String("[", text, "]")
        _append_to_some_output(String("[", text, ",-1e15]"))
        _append_to_some_output(String('{"":[],"name":', text, "}"))
    var padded = String("[")
    for _ in range(512):
        padded += "1e15, -1e-4, -1e15, 1e20, -1e-6, 1e-3, "
    padded += '9.25, {"\\u1234":"\\u0002"}, ["\\u00F9","\\uD800"]] '
    _append_to_some_output(padded)
    _append_to_some_output(String(String(" ") * 32768, "[[],1.0,true]"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
