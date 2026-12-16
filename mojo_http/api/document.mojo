"""Owned JSON for documents whose shape isn't known at compile time."""

from std.bit import count_trailing_zeros

from mojo_http.http.buffer import ByteBuf
from .json import JsonReader, JsonWritable, _b, _load64, _specials, encode_bytes, parse_float, parse_int, span, write_string_bytes


comptime _NULL = 0
comptime _BOOL = 1
comptime _INT = 2
comptime _FLOAT = 3
comptime _TEXT = 4
"""A string as it was written (no escape in it): a span of the document's
copy of its input, written back as it is."""
comptime _DECODED = 5
"""A string that had an escape: its decoded bytes, in `_arena`."""
comptime _ARRAY = 6
comptime _OBJECT = 7


@fieldwise_init
struct _Value(ImplicitlyCopyable, TrivialRegisterPassable):
    """A scalar, a string's span, or a container's index in the document.
    Reordering children moves neither their strings nor their subtrees."""

    var kind: Int
    var data: Int


@always_inline
def _span(offset: Int, length: Int) -> Int:
    return (offset << 32) | length


@always_inline
def _offset(data: Int) -> Int:
    return data >> 32


@always_inline
def _length(data: Int) -> Int:
    return data & 0xFFFFFFFF


def _append_utf8(mut out: List[UInt8], cp: Int):
    if cp < 0x80:
        out.append(UInt8(cp))
    elif cp < 0x800:
        out.append(UInt8(0xC0 | (cp >> 6)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    elif cp < 0x10000:
        out.append(UInt8(0xE0 | (cp >> 12)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    else:
        out.append(UInt8(0xF0 | (cp >> 18)))
        out.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))


comptime _POW10 = SIMD[DType.float64, 32](
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22, 0, 0, 0, 0, 0, 0, 0, 0, 0,
)
"""10^0 to 10^22: every one a double exactly."""


def _json_float(s: StringSpan) -> Optional[Float64]:
    """A JSON number with a fraction or an exponent (its grammar checked):
    exactly, at once, when its digits make an integer below 2^53 and the
    power of ten to apply is at most 22 either way (one product or quotient
    of two exact doubles, rounded once: Clinger's fast path); else
    `parse_float`."""
    var p = Int(s.unsafe_ptr())
    var n = s.byte_length()
    var i = 0
    var negative = _b(p, 0) == 0x2D
    if negative:
        i = 1
    var w = 0
    var digits = 0  # significant digits in w
    var scale = 0  # the power of ten of w's last digit, before the exponent
    var in_fraction = False
    while i < n:
        var c = _b(p, i)
        if c == 0x2E:
            in_fraction = True
        elif c >= 0x30 and c <= 0x39:
            if w != 0 or c != 0x30:
                digits += 1
                if digits > 16:
                    return parse_float(s)
                w = w * 10 + (c - 0x30)
            if in_fraction:
                scale -= 1
        else:
            break  # e or E
        i += 1
    if i < n:
        i += 1
        var minus = _b(p, i) == 0x2D
        if minus or _b(p, i) == 0x2B:
            i += 1
        var e = 0
        while i < n:
            e = e * 10 + (_b(p, i) - 0x30)
            if e > 1000:
                return parse_float(s)
            i += 1
        scale += -e if minus else e
    if w >= 1 << 53 or scale > 22 or scale < -22:
        return parse_float(s)
    var f = Float64(w)
    if scale >= 0:
        f *= _POW10[scale]
    else:
        f /= _POW10[-scale]
    return -f if negative else f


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
    """A JSON tree with decoded strings, Int and finite Float64 numbers.
    Objects preserve member order and repeated names. Parse up to 64 levels
    of containers. Send with `send_json` or encode with `to_json`.

    Arrays are numbered in the order their closing brackets were read.
    Their numbers stay valid when an array is rearranged, including when
    the array moves inside a parent.

    Written back, a document is its canonical form: strings with their
    escapes decoded and only what must be escaped escaped again, numbers as
    `to_json` writes an Int or a Float64. The document keeps a copy of its
    text and refers to it: a string with no escape in it is already in that
    form and is copied out as it came in; a string with escapes is decoded
    once, into an arena. Every array's elements, and every object's members,
    sit together in one list each, so a document of thousands of values is
    a handful of allocations.
    """

    var _root: _Value
    var _text: List[UInt8]
    """The input, which `_TEXT` strings refer to."""
    var _arena: List[UInt8]
    """The decoded strings."""
    var _floats: List[Float64]
    var _items: List[_Value]
    """Every array's elements, each array's together."""
    var _arrays: List[Int]
    """Two a array: where its elements start in `_items`, how many."""
    var _names: List[_Value]
    """Every object's member names (strings), each object's together."""
    var _values: List[_Value]
    """Their values, beside the names."""
    var _objects: List[Int]
    """Two an object: where its members start in `_names`, how many."""
    var _stack: List[_Value]
    """While parsing: the elements (or names and values) of the open
    containers, moved to `_items` or `_names`/`_values` as each closes."""

    def __init__(out self, text: StringSpan, max_depth: Int = 64) raises:
        if text.byte_length() >= 1 << 32:
            raise Error("JSON document too large")  # (a string's place is held in 32 bits)
        self._root = _Value(_NULL, 0)
        self._text = List[UInt8](capacity=text.byte_length())
        self._text.extend(text.as_bytes())
        self._arena = List[UInt8]()
        self._floats = List[Float64]()
        self._items = List[_Value]()
        self._arrays = List[Int]()
        self._names = List[_Value]()
        self._values = List[_Value]()
        self._objects = List[Int]()
        self._stack = List[_Value]()
        var r = JsonReader(span(Int(self._text.unsafe_ptr()), len(self._text)))
        var root = self._read(r, min(64, max_depth))
        r.finish()
        if r.fatal:
            raise Error(r.reason)
        self._root = root
        self._stack = List[_Value]()

    def is_array(self) -> Bool:
        return self._root.kind == _ARRAY

    def is_object(self) -> Bool:
        return self._root.kind == _OBJECT

    def array_count(self) -> Int:
        return len(self._arrays) // 2

    def reverse_array(mut self, i: Int) raises:
        """Reverse the elements of array `i` in place."""
        if i < 0 or i >= self.array_count():
            raise Error("Array index out of range")
        var start = self._arrays[2 * i]
        _reverse(self._items, start, start + self._arrays[2 * i + 1])

    def rotate_array(mut self, i: Int, by: Int) raises:
        """Rotate array `i` right by `by` places. Negative values rotate left."""
        if i < 0 or i >= self.array_count():
            raise Error("Array index out of range")
        var start = self._arrays[2 * i]
        var n = self._arrays[2 * i + 1]
        if n < 2:
            return
        var k = by % n
        if k < 0:
            k += n
        if k != 0:
            _reverse(self._items, start, start + n - k)
            _reverse(self._items, start + n - k, start + n)
            _reverse(self._items, start, start + n)

    def _string(mut self, mut r: JsonReader) -> _Value:
        """At a quote: the string, as a span of the input when it has no
        escape (eight bytes at a time to the first quote, backslash or
        control byte), else decoded by the reader into the arena. Anything
        malformed goes to the reader too, which fails."""
        var base = Int(self._text.unsafe_ptr())
        var n = len(self._text)
        var start = r.i
        var i = start + 1
        while i + 8 <= n:
            var hit = _specials(_load64(base + i))
            if hit != 0:
                i += Int(count_trailing_zeros(hit)) >> 3  # to the first
                break
            i += 8
        while i < n:
            var c = _b(base, i)
            if c == 0x22:
                r.i = i + 1
                return _Value(_TEXT, _span(start + 1, i - start - 1))
            if c == 0x5C or c < 0x20:
                break
            i += 1
        # An escape, a control byte or no closing quote: decoded into the
        # arena, the runs between escapes copied whole.
        var at = len(self._arena)
        var run = start + 1
        i = run
        while i < n:
            var c = _b(base, i)
            if c == 0x22:
                self._arena.extend(Span(self._text)[run:i])
                r.i = i + 1
                return _Value(_DECODED, _span(at, len(self._arena) - at))
            if c == 0x5C:
                self._arena.extend(Span(self._text)[run:i])
                if i + 1 >= n:
                    break  # a backslash last: unterminated, as Python says
                r.i = i
                var cp = r.escape()
                if cp < 0:
                    return _Value(_NULL, 0)  # failed: the caller reports it
                _append_utf8(self._arena, cp)
                i = r.i
                run = i
                continue
            if c < 0x20:
                r.i = i
                r.fail("Invalid control character at")
                return _Value(_NULL, 0)
            i += 1
        r.i = start
        r.fail("Unterminated string starting at")
        return _Value(_NULL, 0)

    def _scalar(mut self, mut r: JsonReader, c: Int) raises -> _Value:
        """A value that isn't a container, at `c`, the byte at the cursor."""
        if c == ord('"'):
            var v = self._string(r)
            if r.fatal:
                raise Error(r.reason)
            return v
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
            var f = _json_float(r.raw(start))
            if f and f.value() - f.value() == 0:
                self._floats.append(f.value())
                return _Value(_FLOAT, len(self._floats) - 1)
        raise Error("Invalid JSON value or number out of range")

    def _key(mut self, mut r: JsonReader) raises:
        """An object's member name and its colon, onto the stack."""
        if r.peek() != ord('"'):
            raise Error("Expected object key")
        var name = self._string(r)
        r.ws()
        if r.fatal or r.peek() != ord(":"):
            raise Error("Invalid object key or missing colon")
        r.i += 1
        self._stack.append(name)

    def _read(mut self, mut r: JsonReader, max_depth: Int) raises -> _Value:
        """The value at the cursor. One loop, not a call a value: the open
        containers are a list of where each one's elements (or names and
        values) start on the stack, times two, plus one for an object."""
        var open = List[Int]()
        while True:
            # A value starts here: a container opens, or a scalar is read.
            r.ws()
            var c = r.peek()
            var v: _Value
            if c == ord("[") or c == ord("{"):
                if len(open) >= max_depth:
                    raise Error("Too many levels in JSON")
                r.i += 1
                r.ws()
                var base = len(self._stack)
                if c == ord("["):
                    if r.peek() != ord("]"):
                        open.append(2 * base)
                        continue  # to its first element
                    r.i += 1
                    v = self._close_array(base)
                else:
                    if r.peek() != ord("}"):
                        open.append(2 * base + 1)
                        self._key(r)
                        continue  # to its first value
                    r.i += 1
                    v = self._close_object(base)
            else:
                v = self._scalar(r, c)
            # A value is complete: it goes into the container it is in,
            # and each container that ends with it closes in turn.
            while True:
                if len(open) == 0:
                    return v
                self._stack.append(v)
                var top = open[len(open) - 1]
                r.ws()
                if top & 1 == 0:
                    if r.peek() == ord(","):
                        r.i += 1
                        break  # to the next element
                    if r.peek() != ord("]"):
                        raise Error("Expected ]")
                    r.i += 1
                    v = self._close_array(top >> 1)
                else:
                    if r.peek() == ord(","):
                        r.i += 1
                        r.ws()
                        self._key(r)
                        break  # to the next value
                    if r.peek() != ord("}"):
                        raise Error("Expected }")
                    r.i += 1
                    v = self._close_object(top >> 1)
                _ = open.pop()

    def _close_array(mut self, base: Int) -> _Value:
        """The elements on the stack from `base` become an array."""
        var count = len(self._stack) - base
        self._arrays.append(len(self._items))
        self._arrays.append(count)
        self._items.extend(Span(self._stack)[base:])
        self._stack.shrink(base)
        return _Value(_ARRAY, len(self._arrays) // 2 - 1)

    def _close_object(mut self, base: Int) -> _Value:
        """The names and values on the stack from `base` become an object."""
        var members = (len(self._stack) - base) // 2
        self._objects.append(len(self._names))
        self._objects.append(members)
        for k in range(members):
            self._names.append(self._stack[base + 2 * k])
            self._values.append(self._stack[base + 2 * k + 1])
        self._stack.shrink(base)
        return _Value(_OBJECT, len(self._objects) // 2 - 1)

    def write_json(self, mut out: ByteBuf):
        self._write(self._root, out)

    def _write_string(self, v: _Value, mut out: ByteBuf):
        var at = _offset(v.data)
        var n = _length(v.data)
        if v.kind == _TEXT:
            # As it came in: nothing in it needs an escape.
            out.reserve(n + 2)
            out.append_byte(UInt8(ord('"')))
            out.append(Int(self._text.unsafe_ptr()) + at, n)
            out.append_byte(UInt8(ord('"')))
        else:
            write_string_bytes(span(Int(self._arena.unsafe_ptr()) + at, n), out)

    @always_inline
    def _write_scalar(self, v: _Value, mut out: ByteBuf):
        var a = v.data
        if v.kind == _TEXT or v.kind == _DECODED:
            self._write_string(v, out)
        elif v.kind == _INT:
            out.append_int(a)
        elif v.kind == _FLOAT:
            encode_bytes(self._floats[a], out)
        elif v.kind == _BOOL:
            out.append_str("true" if a else "false")
        else:
            out.append_str("null")

    def _write(self, v: _Value, mut out: ByteBuf):
        """A value; a call only for each container in it."""
        var a = v.data
        if v.kind == _ARRAY:
            var start = self._arrays[2 * a]
            var n = self._arrays[2 * a + 1]
            out.append_byte(UInt8(ord("[")))
            for i in range(n):
                if i:
                    out.append_byte(UInt8(ord(",")))
                var x = self._items[start + i]
                if x.kind >= _ARRAY:
                    self._write(x, out)
                else:
                    self._write_scalar(x, out)
            out.append_byte(UInt8(ord("]")))
        elif v.kind == _OBJECT:
            var start = self._objects[2 * a]
            var n = self._objects[2 * a + 1]
            out.append_byte(UInt8(ord("{")))
            for i in range(n):
                if i:
                    out.append_byte(UInt8(ord(",")))
                self._write_string(self._names[start + i], out)
                out.append_byte(UInt8(ord(":")))
                var x = self._values[start + i]
                if x.kind >= _ARRAY:
                    self._write(x, out)
                else:
                    self._write_scalar(x, out)
            out.append_byte(UInt8(ord("}")))
        else:
            self._write_scalar(v, out)
