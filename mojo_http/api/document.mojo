"""Owned JSON for documents whose shape isn't known at compile time."""

from std.bit import count_trailing_zeros, pop_count
from std.memory import bitcast, pack_bits

from mojo_http.http.buffer import ByteBuf, copy_bytes
from .json import JsonReader, JsonWritable, _b, encode_bytes, parse_float, parse_int, span, write_string_bytes


comptime _NULL = 0
comptime _BOOL = 1
comptime _INT = 2
comptime _FLOAT = 3
comptime _TEXT = 4
"""A decoded string stored in the document that needs no JSON escapes."""
comptime _ESCAPED = 5
"""A decoded string that needs escaping when written."""
comptime _ARRAY = 6
comptime _OBJECT = 7


@fieldwise_init
struct _Value(ImplicitlyCopyable, TrivialRegisterPassable):
    """A scalar, a decoded string or a range of children.
    Reordering children moves neither their strings nor their subtrees."""

    var kind: Int
    var data: Int


@always_inline
def _span(offset: Int, length: Int) -> Int:
    return (offset << 32) | length


@always_inline
def _offset(data: Int) -> Int:
    return Int(UInt64(data) >> 32)


@always_inline
def _length(data: Int) -> Int:
    return data & 0xFFFFFFFF


def _append_utf8(mut out: ByteBuf, cp: Int):
    if cp < 0x80:
        out.append_byte(UInt8(cp))
    elif cp < 0x800:
        out.append_byte(UInt8(0xC0 | (cp >> 6)))
        out.append_byte(UInt8(0x80 | (cp & 0x3F)))
    elif cp < 0x10000:
        out.append_byte(UInt8(0xE0 | (cp >> 12)))
        out.append_byte(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append_byte(UInt8(0x80 | (cp & 0x3F)))
    else:
        out.append_byte(UInt8(0xF0 | (cp >> 18)))
        out.append_byte(UInt8(0x80 | ((cp >> 12) & 0x3F)))
        out.append_byte(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append_byte(UInt8(0x80 | (cp & 0x3F)))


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


def _estimate(text: StringSpan) -> Tuple[Int, Int]:
    """Estimate space for values and arrays from separators and opening
    brackets. Empty containers and punctuation inside strings can inflate
    the estimate, so bound the initial reservation."""
    var n = text.byte_length()
    var p = text.unsafe_ptr()
    var slots = 1
    var arrays = 0
    var i = 0
    while n - i >= 32:
        var v = p.unsafe_load[width=32](i)
        var a = v.eq(91)
        var sep = v.eq(44) | v.eq(58) | a | v.eq(123)
        slots += Int(pop_count(pack_bits(sep)))
        arrays += Int(pop_count(pack_bits(a)))
        i += 32
    return min(4096, min(n // 3, slots + n - i)), min(256, arrays + Int(i < n))


struct JsonDocument(Movable, JsonWritable):
    """A JSON tree with decoded strings, Int and finite Float64 numbers.
    Objects preserve member order and repeated names. Parse up to 64 levels
    of containers. Send with `send_json` or encode with `to_json`.

    Arrays are numbered in the order their closing brackets were read.
    Their numbers stay valid when an array is rearranged, including when
    the array moves inside a parent.

    Written back, a document is its canonical form: strings with their
    escapes decoded and only what must be escaped escaped again, numbers as
    `to_json` writes an Int or a Float64. The document owns all decoded
    strings and object keys. It retains no view of the caller's text.
    """

    var _root: _Value
    var _arena: ByteBuf
    """The decoded strings."""
    var _items: List[_Value]
    """The children of each container together. For an object these are
    alternating names and values, in their original order."""
    var _arrays: List[Int]
    """Each array's start and length, in closing bracket order."""

    def __init__(out self, text: StringSpan, max_depth: Int = 64) raises:
        if text.byte_length() >= 1 << 32:
            raise Error("JSON document too large")  # (a string's place is held in 32 bits)
        self._root = _Value(_NULL, 0)
        self._arena = ByteBuf(text.byte_length())
        var slots, arrays = _estimate(text)
        self._items = List[_Value](capacity=slots)
        self._arrays = List[Int](capacity=arrays)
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
        var start = _offset(self._arrays[i])
        _reverse(self._items, start, start + _length(self._arrays[i]))

    def rotate_array(mut self, i: Int, by: Int) raises:
        """Rotate array `i` right by `by` places. Negative values rotate left."""
        if i < 0 or i >= self.array_count():
            raise Error("Array index out of range")
        var start = _offset(self._arrays[i])
        var n = _length(self._arrays[i])
        if n < 2:
            return
        var k = by % n
        if k < 0:
            k += n
        if k != 0:
            _reverse(self._items, start, start + n - k)
            _reverse(self._items, start + n - k, start + n)
            _reverse(self._items, start, start + n)

    @always_inline
    def _string(mut self, mut r: JsonReader) -> _Value:
        """Decode one string into the document's own storage. Only a decoded
        quote, backslash or control needs an escape when written back."""
        var start = r.i
        var run = start + 1
        var at = self._arena.end
        var kind = _TEXT
        var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=r._p)
        while run < r._n:
            # We reserve one byte per input byte, and decoding only shrinks.
            # Write complete vectors, committing only bytes before a special.
            var dst = self._arena.unsafe_tail()
            var i = run
            while r._n - i >= 32:
                var part = p.unsafe_load[width=32](i)
                dst.unsafe_store(i - run, part)
                var hits = Int(pack_bits(part.lt(32) | part.eq(34) | part.eq(92)))
                if hits != 0:
                    i += Int(count_trailing_zeros(hits))
                    break
                i += 32
            while i < r._n:
                var x = p[unsafe_offset=i]
                if x == 34 or x == 92 or x < 32:
                    break
                dst[unsafe_offset=i - run] = x
                i += 1
            if i == r._n:
                break
            self._arena.end += i - run
            var c = p[unsafe_offset=i]
            if c == 34:
                r.i = i + 1
                return _Value(kind, _span(at, self._arena.end - at))
            if c != 92:
                r.i = i
                r.fail("Invalid control character at")
                return _Value(_NULL, 0)
            if i + 1 == r._n:
                break
            r.i = i
            var cp = r.escape()
            if cp < 0:
                return _Value(_NULL, 0)
            if cp < 32 or cp == 34 or cp == 92:
                kind = _ESCAPED
            _append_utf8(self._arena, cp)
            run = r.i
        r.i = start
        r.fail("Unterminated string starting at")
        return _Value(_NULL, 0)

    @always_inline
    def _floating(mut self, value: Float64) -> _Value:
        return _Value(_FLOAT, Int(bitcast[DType.int64, 1](value)))

    @always_inline
    def _scalar(mut self, mut r: JsonReader, c: Int) raises -> _Value:
        """A value that isn't a container, at `c`, the byte at the cursor."""
        if c == ord('"'):
            var v = self._string(r)
            if r.fatal:
                raise Error(r.reason)
            return v
        if c == ord("t") and r.word("true"):
            return _Value(_BOOL, 1)
        if c == ord("f") and r.word("false"):
            return _Value(_BOOL, 0)
        if c == ord("n") and r.word("null"):
            return _Value(_NULL, 0)
        return self._number(r)

    @always_inline
    def _number(mut self, mut r: JsonReader) raises -> _Value:
        """Read short integers or fractions in one pass. For a fraction
        both the significand and divisor must be exactly representable.
        The full numeric reader handles exponents and longer numbers."""
        var p = r._p
        var n = r._n
        var start = r.i
        var i = start
        var negative = i < n and _b(p, i) == 45
        if negative:
            i += 1
        var first = i
        if i == n or _b(p, i) < 48 or _b(p, i) > 57:
            raise Error("Invalid JSON value or number out of range")
        var w = _b(p, i) - 48
        i += 1
        if w != 0:
            while i < n and i - first < 18:
                var d = _b(p, i) - 48
                if d < 0 or d > 9:
                    break
                w = w * 10 + d
                i += 1
        var c = _b(p, i) if i < n else -1
        if c == 46:
            i += 1
            var frac = i
            while i < n and i - first <= 18:
                var d = _b(p, i) - 48
                if d < 0 or d > 9:
                    break
                w = w * 10 + d
                i += 1
            c = _b(p, i) if i < n else -1
            if i > frac and w < 1 << 53 and c != 101 and c != 69 and (c < 48 or c > 57):
                var f = Float64(w) / _POW10[i - frac]
                r.i = i
                return self._floating(-f if negative else f)
        elif c != 101 and c != 69 and (c < 48 or c > 57):
            r.i = i
            return _Value(_INT, -w if negative else w)
        return self._slow_number(r)

    def _slow_number(mut self, mut r: JsonReader) raises -> _Value:
        var start = r.i
        var form = r.number()
        if form == 1:
            var v = parse_int(r.raw(start))
            if v:
                return _Value(_INT, v.value())
        elif form == 2:
            var f = _json_float(r.raw(start))
            if f and f.value() - f.value() == 0:
                return self._floating(f.value())
        raise Error("Invalid JSON value or number out of range")

    @always_inline
    def _key(mut self, mut r: JsonReader, mut stack: List[_Value]) raises:
        """An object's member name and its colon, onto the stack."""
        if r.peek() != ord('"'):
            raise Error("Expected object key")
        var name = self._string(r)
        r.ws()
        if r.fatal or r.peek() != ord(":"):
            raise Error("Invalid object key or missing colon")
        r.i += 1
        stack.append(name)

    def _read(mut self, mut r: JsonReader, max_depth: Int) raises -> _Value:
        """Read one value iteratively. Each open container records its
        base on the stack of pending children and one bit for its type.
        Only the first `depth` entries of `open` have been initialized."""
        var open = Array[Int, 64](uninitialized=True)
        var depth = 0
        var stack = List[_Value](capacity=min(64, r._n // 8))
        while True:
            # A value starts here: a container opens, or a scalar is read.
            r.ws()
            var c = r.peek()
            var v: _Value
            if c == ord("[") or c == ord("{"):
                if depth >= max_depth:
                    raise Error("Too many levels in JSON")
                r.i += 1
                r.ws()
                var base = len(stack)
                if c == ord("["):
                    if r.peek() != ord("]"):
                        open[depth] = 2 * base
                        depth += 1
                        continue  # to its first element
                    r.i += 1
                    v = self._close_array(stack, base)
                else:
                    if r.peek() != ord("}"):
                        open[depth] = 2 * base + 1
                        depth += 1
                        self._key(r, stack)
                        continue  # to its first value
                    r.i += 1
                    v = self._close_object(stack, base)
            else:
                v = self._scalar(r, c)
            # A value is complete: it goes into the container it is in,
            # and each container that ends with it closes in turn.
            while True:
                if depth == 0:
                    return v
                stack.append(v)
                var top = open[depth - 1]
                r.ws()
                if top & 1 == 0:
                    if r.peek() == ord(","):
                        r.i += 1
                        break  # to the next element
                    if r.peek() != ord("]"):
                        raise Error("Expected ]")
                    r.i += 1
                    v = self._close_array(stack, top >> 1)
                else:
                    if r.peek() == ord(","):
                        r.i += 1
                        r.ws()
                        self._key(r, stack)
                        break  # to the next value
                    if r.peek() != ord("}"):
                        raise Error("Expected }")
                    r.i += 1
                    v = self._close_object(stack, top >> 1)
                depth -= 1

    @always_inline
    def _children(mut self, mut stack: List[_Value], base: Int) -> Int:
        var index = _span(len(self._items), len(stack) - base)
        self._items.extend(Span(stack)[base:])
        stack.shrink(base)
        return index

    @always_inline
    def _close_array(mut self, mut stack: List[_Value], base: Int) -> _Value:
        var index = self._children(stack, base)
        self._arrays.append(index)
        return _Value(_ARRAY, index)

    @always_inline
    def _close_object(mut self, mut stack: List[_Value], base: Int) -> _Value:
        return _Value(_OBJECT, self._children(stack, base))

    def write_json(self, mut out: ByteBuf):
        self._write(self._root, out)

    @always_inline
    def _write_string(self, v: _Value, mut out: ByteBuf):
        var at = _offset(v.data)
        var n = _length(v.data)
        if v.kind == _TEXT:
            # A short string can share a full vector with the next one.
            # Read only initialized bytes and commit just this string.
            out.reserve(max(n + 2, 17))
            var dst = out.unsafe_tail()
            dst[] = 34
            if n <= 16 and self._arena.end - at >= 16:
                var src = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=self._arena.ptr() + at)
                dst.unsafe_store(1, src.unsafe_load[width=16]())
            else:
                copy_bytes(Int(dst) + 1, self._arena.ptr() + at, n)
            dst[unsafe_offset=n + 1] = 34
            out.end += n + 2
        else:
            write_string_bytes(span(self._arena.ptr() + at, n), out)

    @always_inline
    def _write_scalar(self, v: _Value, mut out: ByteBuf):
        var a = v.data
        if v.kind == _TEXT or v.kind == _ESCAPED:
            self._write_string(v, out)
        elif v.kind == _INT:
            out.append_int(a)
        elif v.kind == _FLOAT:
            encode_bytes(bitcast[DType.float64, 1](Int64(a)), out)
        elif v.kind == _BOOL:
            out.append_str("true" if a else "false")
        else:
            out.append_str("null")

    def _write(self, v: _Value, mut out: ByteBuf):
        """A value; a call only for each container in it."""
        var a = v.data
        if v.kind == _ARRAY:
            var start = _offset(a)
            var n = _length(a)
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
            var start = _offset(a)
            var n = _length(a) // 2
            out.append_byte(UInt8(ord("{")))
            for i in range(n):
                if i:
                    out.append_byte(UInt8(ord(",")))
                self._write_string(self._items[start + 2 * i], out)
                out.append_byte(UInt8(ord(":")))
                var x = self._items[start + 2 * i + 1]
                if x.kind >= _ARRAY:
                    self._write(x, out)
                else:
                    self._write_scalar(x, out)
            out.append_byte(UInt8(ord("}")))
        else:
            self._write_scalar(v, out)
