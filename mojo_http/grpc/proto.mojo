"""Protocol Buffers' wire format (protobuf.dev, "Encoding"): a message is
fields, each a tag (field number << 3 | wire type) then its value: a
varint (0), 64 bits (1), a length and that many bytes (2), or 32 bits
(5). Groups (3, 4) are refused.

    var r = ProtoReader(message)
    while r.next():
        if r.field == 1:
            a = r.int32()
        elif r.field == 2:
            name = String(r.text())
        else:
            r.skip()
    if r.bad: ...                         # malformed input

    var w = ProtoWriter()
    w.int32(1, a + b)                     # proto3: zero values are left out
    w.string(2, "hi")

No schema: the caller says what each field is, as generated code does
(tools/proto_to_mojo.py writes that code from a `.proto` file). The typed
writers follow proto3's implicit presence, writing nothing for 0, False
and the empty string; `put_varint` and friends always write. A repeated
field of numbers is packed: its values one after another in one
length-delimited field (`ProtoPacked` reads them; `raw_varint`,
`raw_fixed32` and `raw_fixed64` write them into a writer of their own,
which then goes in as `message` does).
"""

from std.memory import bitcast

from mojo_http.http.buffer import copy_bytes
from mojo_http.http.parser import utf8_valid

comptime WIRE_VARINT = 0
comptime WIRE_I64 = 1
comptime WIRE_LEN = 2
comptime WIRE_I32 = 5


@always_inline
def _b(p: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[])


def as_int32(v: Int) -> Int:
    """A raw varint as int32 (or sfixed32): its low 32 bits, signed."""
    var x = v & 0xFFFFFFFF
    return x - 4294967296 if x >= 2147483648 else x


def as_sint32(v: Int) -> Int:
    """A raw zigzag varint as sint32."""
    var x = v & 0xFFFFFFFF
    return (x >> 1) ^ -(x & 1)


def as_sint64(v: Int) -> Int:
    var x = UInt64(v)
    return Int((x >> 1) ^ (UInt64(0) - (x & 1)))


def as_double(v: Int) -> Float64:
    """Eight raw bytes (a fixed64's value) as a double."""
    return bitcast[DType.float64, 1](UInt64(v))


def as_float(v: Int) -> Float32:
    return bitcast[DType.float32, 1](UInt32(v & 0xFFFFFFFF))


def zigzag32(v: Int) -> Int:
    """An sint32's value as the varint it is written as."""
    return ((v << 1) ^ (v >> 31)) & 0xFFFFFFFF


def zigzag64(v: Int) -> Int:
    return (v << 1) ^ (v >> 63)


def double_bits(v: Float64) -> Int:
    return Int(bitcast[DType.uint64, 1](v))


def float_bits(v: Float32) -> Int:
    return Int(bitcast[DType.uint32, 1](v))


struct ProtoPacked(Movable):
    """The values of a packed repeated field, one after another (the bytes
    are the reader's: use it while the reader's input lives)."""

    var p: Int
    var n: Int
    var at: Int
    var bad: Bool
    """A value ran past the field's end."""

    def __init__(out self, p: Int, n: Int):
        self.p = p
        self.n = n
        self.at = 0
        self.bad = False

    def more(self) -> Bool:
        return not self.bad and self.at < self.n

    def varint(mut self) -> Int:
        var v = 0
        var shift = 0
        while self.at < self.n and shift < 64:
            var byte = _b(self.p + self.at)
            self.at += 1
            v |= (byte & 0x7F) << shift
            if byte < 0x80:
                return v
            shift += 7
        self.bad = True
        return 0

    def fixed32(mut self) -> Int:
        if self.n - self.at < 4:
            self.bad = True
            return 0
        var v = 0
        for k in range(4):
            v |= _b(self.p + self.at + k) << (8 * k)
        self.at += 4
        return v

    def fixed64(mut self) -> Int:
        if self.n - self.at < 8:
            self.bad = True
            return 0
        var v = 0
        for k in range(8):
            v |= _b(self.p + self.at + k) << (8 * k)
        self.at += 8
        return v


struct ProtoReader[mut: Bool, //, origin: Origin[mut=mut]](Movable):
    """Fields one at a time from a message's bytes (which it keeps alive:
    `origin` is theirs)."""

    var data: Span[UInt8, Self.origin]
    var p: Int
    var n: Int
    var at: Int
    var field: Int
    """The current field's number."""
    var wire: Int
    """Its wire type."""
    var bad: Bool
    """The input was malformed (`next` then returns False, and the
    accessors give zero or nothing)."""
    var _value: Int
    """Its varint or fixed value, or for a length-delimited one the
    offset of its bytes."""
    var _len: Int
    var _start: Int
    """Where the current field began (its tag)."""

    def __init__(out self, data: Span[UInt8, Self.origin]):
        self._start = 0
        self.data = data
        self.p = Int(data.unsafe_ptr())
        self.n = len(data)
        self.at = 0
        self.field = 0
        self.wire = 0
        self.bad = False
        self._value = 0
        self._len = 0

    def _varint(mut self, mut v: Int) -> Bool:
        var shift = 0
        v = 0
        while self.at < self.n and shift < 64:
            var byte = _b(self.p + self.at)
            self.at += 1
            v |= (byte & 0x7F) << shift
            if byte < 0x80:
                return True
            shift += 7
        return False

    def next(mut self) -> Bool:
        """Read the next field's tag and value; False at the end of the
        message, or if it's malformed (`bad`). After a malformed field
        there is no current field: every accessor gives zero or nothing."""
        if self._next():
            return True
        if self.bad:
            # What was read of the field that failed, and of the one
            # before it, is not a field: a wire type from the one and a
            # value from the other were an offset nobody had checked.
            self.field = 0
            self.wire = 0
            self._value = 0
            self._len = 0
            self._start = self.at
        return False

    def _next(mut self) -> Bool:
        if self.bad or self.at >= self.n:
            return False
        self._start = self.at
        var tag = 0
        if not self._varint(tag):
            self.bad = True
            return False
        self.field = (tag >> 3) & 0x1FFFFFFF
        self.wire = tag & 7
        if self.field == 0:
            self.bad = True
            return False
        if self.wire == WIRE_VARINT:
            var v = 0
            if not self._varint(v):
                self.bad = True
                return False
            self._value = v
        elif self.wire == WIRE_I64 or self.wire == WIRE_I32:
            var size = 8 if self.wire == WIRE_I64 else 4
            if self.n - self.at < size:
                self.bad = True
                return False
            var v = 0
            for k in range(size):
                v |= _b(self.p + self.at + k) << (8 * k)
            self._value = v
            self.at += size
        elif self.wire == WIRE_LEN:
            var length = 0
            if not self._varint(length) or length < 0 or length > self.n - self.at:
                self.bad = True
                return False
            self._value = self.at
            self._len = length
            self.at += length
        else:
            self.bad = True  # groups, or a wire type that doesn't exist
            return False
        return True

    def skip(mut self):
        """Nothing to do: `next` has read the value already."""
        pass

    def uint64(self) -> Int:
        """A varint as is (uint32, uint64, int64: the bits)."""
        return self._value

    def int64(self) -> Int:
        return self._value

    def int32(self) -> Int:
        """A varint as int32: a negative one comes as ten bytes, the low 32
        bits are its value."""
        var v = self._value & 0xFFFFFFFF
        return v - 4294967296 if v >= 2147483648 else v

    def uint32(self) -> Int:
        return self._value & 0xFFFFFFFF

    def bool(self) -> Bool:
        return self._value != 0

    def sint32(self) -> Int:
        """A zigzag varint (sint32)."""
        var v = self._value & 0xFFFFFFFF
        return (v >> 1) ^ -(v & 1)

    def sint64(self) -> Int:
        var v = UInt64(self._value)
        return Int((v >> 1) ^ (UInt64(0) - (v & 1)))

    def fixed32(self) -> Int:
        return self._value & 0xFFFFFFFF

    def sfixed32(self) -> Int:
        var v = self._value & 0xFFFFFFFF
        return v - 4294967296 if v >= 2147483648 else v

    def fixed64(self) -> Int:
        return self._value

    def double(self) -> Float64:
        return bitcast[DType.float64, 1](UInt64(self._value))

    def float(self) -> Float32:
        return bitcast[DType.float32, 1](UInt32(self._value & 0xFFFFFFFF))

    def bytes(self) -> Span[UInt8, Self.origin]:
        """A length-delimited value (bytes, a string, a nested message, a
        packed repeated field): a view of the input. Empty for a field of
        another wire type: `_value` is then a number the sender chose, not
        an offset `next` checked."""
        if self.wire != WIRE_LEN:
            return self.data[0:0]
        return self.data[self._value : self._value + self._len]

    def text(self) -> StringSpan[Self.origin]:
        """A string field (UTF-8, the sender's word: `text_ok` checks)."""
        return StringSpan[Self.origin](unsafe_from_utf8=self.bytes())

    def text_ok(self) -> Bool:
        """Whether a string field's bytes are UTF-8, as proto3 requires."""
        return self.wire == WIRE_LEN and utf8_valid(self.p + self._value, self._len)

    def field_bytes(self) -> Span[UInt8, Self.origin]:
        """The current field as it came, tag and all: what a message keeps
        of a field it doesn't know, to write back (`ProtoWriter.raw`)."""
        return self.data[self._start : self.at]

    def raw(self) -> Int:
        """A varint or fixed field's value as it came (the `as_` functions
        make an int32, an sint64, a double of it)."""
        return self._value

    def packed(self) -> ProtoPacked:
        """A length-delimited field's bytes as a packed repeated field's
        values (none for a field of another wire type)."""
        if self.wire != WIRE_LEN:
            return ProtoPacked(self.p, 0)
        return ProtoPacked(self.p + self._value, self._len)


struct ProtoWriter(Movable, Sized):
    """A message, field by field."""

    var buf: List[UInt8]

    def __init__(out self):
        # Room for a small message at once: growing from nothing was two more
        # allocations for a two-byte one.
        self.buf = List[UInt8](capacity=64)

    def __len__(self) -> Int:
        return len(self.buf)

    def _raw_varint(mut self, v: Int):
        var x = UInt64(v)
        while x >= 0x80:
            self.buf.append(UInt8((x & 0x7F) | 0x80))
            x >>= 7
        self.buf.append(UInt8(x))

    def _tag(mut self, field: Int, wire: Int):
        self._raw_varint((field << 3) | wire)

    def raw(mut self, fields: Span[UInt8, _]):
        """Fields already encoded, as they are (`ProtoReader.field_bytes`)."""
        self.buf.extend(fields)

    def raw_varint(mut self, v: Int):
        """A value with no tag: one of a packed field's (in a writer of
        its own, which goes in as `message` does)."""
        self._raw_varint(v)

    def raw_fixed32(mut self, v: Int):
        for k in range(4):
            self.buf.append(UInt8((v >> (8 * k)) & 0xFF))

    def raw_fixed64(mut self, v: Int):
        var x = UInt64(v)
        for k in range(8):
            self.buf.append(UInt8((x >> UInt64(8 * k)) & 0xFF))

    def put_varint(mut self, field: Int, v: Int):
        """A varint field, written even when 0 (a negative value takes ten
        bytes, as int32 and int64 do)."""
        self._tag(field, WIRE_VARINT)
        self._raw_varint(v)

    def put_fixed32(mut self, field: Int, v: Int):
        self._tag(field, WIRE_I32)
        for k in range(4):
            self.buf.append(UInt8((v >> (8 * k)) & 0xFF))

    def put_fixed64(mut self, field: Int, v: Int):
        self._tag(field, WIRE_I64)
        var x = UInt64(v)
        for k in range(8):
            self.buf.append(UInt8((x >> UInt64(8 * k)) & 0xFF))

    def put_bytes(mut self, field: Int, p: Int, n: Int):
        """A length-delimited field, written even when empty."""
        self._tag(field, WIRE_LEN)
        self._raw_varint(n)
        if n > 0:
            var at = len(self.buf)
            self.buf.resize(at + n, 0)
            copy_bytes(Int(self.buf.unsafe_ptr()) + at, p, n)

    def int32(mut self, field: Int, v: Int):
        if v != 0:
            self.put_varint(field, v)

    def int64(mut self, field: Int, v: Int):
        if v != 0:
            self.put_varint(field, v)

    def uint32(mut self, field: Int, v: Int):
        if v != 0:
            self.put_varint(field, v & 0xFFFFFFFF)

    def uint64(mut self, field: Int, v: Int):
        if v != 0:
            self.put_varint(field, v)

    def bool(mut self, field: Int, v: Bool):
        if v:
            self.put_varint(field, 1)

    def enum(mut self, field: Int, v: Int):
        self.int32(field, v)

    def sint32(mut self, field: Int, v: Int):
        if v != 0:
            self.put_varint(field, ((v << 1) ^ (v >> 31)) & 0xFFFFFFFF)

    def sint64(mut self, field: Int, v: Int):
        if v != 0:
            self.put_varint(field, (v << 1) ^ (v >> 63))

    def fixed32(mut self, field: Int, v: Int):
        if v != 0:
            self.put_fixed32(field, v)

    def fixed64(mut self, field: Int, v: Int):
        if v != 0:
            self.put_fixed64(field, v)

    def double(mut self, field: Int, v: Float64):
        # (By its bits: -0.0 isn't the default, and is written.)
        var bits = Int(bitcast[DType.uint64, 1](v))
        if bits != 0:
            self.put_fixed64(field, bits)

    def float(mut self, field: Int, v: Float32):
        var bits = Int(bitcast[DType.uint32, 1](v))
        if bits != 0:
            self.put_fixed32(field, bits)

    def string(mut self, field: Int, s: StringSpan):
        if s.byte_length() > 0:
            self.put_bytes(field, Int(s.unsafe_ptr()), s.byte_length())

    def bytes(mut self, field: Int, b: Span[UInt8, _]):
        if len(b) > 0:
            self.put_bytes(field, Int(b.unsafe_ptr()), len(b))

    def message(mut self, field: Int, m: ProtoWriter):
        """A nested message (written even when empty: it's present)."""
        self.put_bytes(field, Int(m.buf.unsafe_ptr()), len(m.buf))
