"""Owned JSON for documents whose shape isn't known at compile time."""

from mojo_http.http.buffer import ByteBuf
from .json import JsonReader, JsonWritable, encode_bytes, parse_float, parse_int, write_string_bytes


comptime _NULL = 0
comptime _BOOL = 1
comptime _INT = 2
comptime _FLOAT = 3
comptime _STRING = 4
comptime _ARRAY = 5
comptime _OBJECT = 6


@fieldwise_init
struct _Value(ImplicitlyCopyable, TrivialRegisterPassable):
    """A scalar or an index in the document. Reordering children moves
    neither their strings nor their subtrees."""

    var kind: Int
    var data: Int


@fieldwise_init
struct _Field(Movable):
    var name: String
    var value: _Value


def _reverse(mut items: List[_Value], start: Int, end: Int):
    var i = start
    var j = end - 1
    while i < j:
        var tmp = items[i]
        items[i] = items[j]
        items[j] = tmp
        i += 1
        j -= 1


struct JsonDocument(Movable, JsonWritable):
    """A JSON tree with owned, decoded strings, Int and finite Float64
    numbers. Objects preserve member order and repeated names. Parse up to
    64 levels of containers. Send with `send_json` or encode with `to_json`.

    Arrays are numbered in the order their closing brackets were read.
    Their numbers stay valid when an array is rearranged, including when
    the array moves inside a parent.
    """

    var _root: _Value
    var _strings: List[String]
    var _floats: List[Float64]
    var _arrays: List[List[_Value]]
    var _objects: List[List[_Field]]

    def __init__(out self, text: StringSpan, max_depth: Int = 64) raises:
        self._root = _Value(_NULL, 0)
        self._strings = List[String]()
        self._floats = List[Float64]()
        self._arrays = List[List[_Value]]()
        self._objects = List[List[_Field]]()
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
        _reverse(self._arrays[i], 0, n)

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
            _reverse(items, 0, n - k)
            _reverse(items, n - k, n)
            _reverse(items, 0, n)

    def _read(mut self, mut r: JsonReader, depth: Int) raises -> _Value:
        r.ws()
        var c = r.peek()
        if c == ord("[") or c == ord("{"):
            if depth <= 0:
                raise Error("Too many levels in JSON")
            r.i += 1
            r.ws()
            if c == ord("["):
                var items = List[_Value]()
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
                return _Value(_ARRAY, len(self._arrays) - 1)
            var fields = List[_Field]()
            if r.peek() != ord("}"):
                while True:
                    if r.peek() != ord('"'):
                        raise Error("Expected object key")
                    var name = r.string()
                    r.ws()
                    if r.fatal or r.peek() != ord(":"):
                        raise Error("Invalid object key or missing colon")
                    r.i += 1
                    fields.append(_Field(name^, self._read(r, depth - 1)))
                    r.ws()
                    if r.peek() != ord(","):
                        break
                    r.i += 1
                    r.ws()
                if r.peek() != ord("}"):
                    raise Error("Expected }")
            r.i += 1
            self._objects.append(fields^)
            return _Value(_OBJECT, len(self._objects) - 1)
        if c == ord('"'):
            self._strings.append(r.string())
            if r.fatal:
                raise Error(r.reason)
            return _Value(_STRING, len(self._strings) - 1)
        if r.word("true"):
            return _Value(_BOOL, 1)
        if r.word("false"):
            return _Value(_BOOL, 0)
        if r.word("null"):
            return _Value(_NULL, 0)
        var start = r.i
        var form = r.number()
        if form == 1:
            var v = parse_int(r.raw(start))
            if v:
                return _Value(_INT, v.value())
        elif form == 2:
            var f = parse_float(r.raw(start))
            if f and f.value() - f.value() == 0:
                self._floats.append(f.value())
                return _Value(_FLOAT, len(self._floats) - 1)
        raise Error("Invalid JSON value or number out of range")

    def write_json(self, mut out: ByteBuf):
        self._write(self._root, out)

    def _write(self, v: _Value, mut out: ByteBuf):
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
