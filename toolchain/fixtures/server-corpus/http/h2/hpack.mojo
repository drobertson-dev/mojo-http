"""Bounded HPACK decoding; response encoding uses no dynamic entries."""
from std.collections import Span
from .tables import (
    HUFFMAN_NIBBLES, FIRST_NAME_BY_LENGTH, NEXT_NAME_OF_LENGTH,
    static_name, static_value,
)

comptime COMPRESSION_ERROR = 9
comptime HEADER_LIMIT = 11
comptime MAX_HEADER_BYTES = 32768
comptime MAX_FIELDS = 128
comptime MAX_STRING = 8192


struct Field(Copyable):
    var name: List[UInt8]
    var value: List[UInt8]
    var never_index: Bool

    def __init__(
        out self,
        name: StringSpan = "",
        value: StringSpan = "",
        never_index: Bool = False,
    ):
        # The lengths are known before copying. Reserve once instead of
        # reallocating for every power of two while appending the field.
        self.name = List[UInt8](capacity=name.byte_length())
        self.value = List[UInt8](capacity=value.byte_length())
        self.never_index = never_index
        for b in name.as_bytes():
            self.name.append(b)
        for b in value.as_bytes():
            self.value.append(b)

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.value = copy.value.copy()
        self.never_index = copy.never_index

    def assign(
        mut self,
        name: Span[UInt8, _],
        value: Span[UInt8, _],
        never_index: Bool = False,
    ):
        self.name.clear()
        self.value.clear()
        self.name.extend(name)
        self.value.extend(value)
        self.never_index = never_index

    def size(self) -> Int:
        return 32 + len(self.name) + len(self.value)


def equal(value: List[UInt8], text: StringSpan) -> Bool:
    var bytes = text.as_bytes()
    if len(value) != len(bytes):
        return False
    for i in range(len(value)):
        if value[i] != bytes[i]:
            return False
    return True


def integer(
    source: List[UInt8], mut at: Int, prefix: Int, mut value: Int
) -> Bool:
    if at >= len(source):
        return False
    var mask = (1 << prefix) - 1
    value = Int(source[at]) & mask
    at += 1
    if value < mask:
        return True
    var shift = 0
    while at < len(source) and shift <= 28:
        var b = Int(source[at])
        at += 1
        var part = (b & 127) << shift
        if part > 0x7FFFFFFF - value:
            return False
        value += part
        if b < 128:
            return True
        shift += 7
    return False


def huffman(
    source: List[UInt8], start: Int, n: Int, mut output: List[UInt8], limit: Int
) -> Bool:
    if (
        start < 0
        or n < 0
        or start > len(source)
        or n > len(source) - start
        or limit < len(output)
    ):
        return False
    var node = 0
    var accepted = True
    var table = HUFFMAN_NIBBLES.as_bytes()
    for i in range(start, start + n):
        var b = Int(source[i])
        for shift in range(4, -1, -4):
            var at = (node * 16 + ((b >> shift) & 15)) * 4
            var flags = Int(table[at + 3])
            if flags & 4:
                return False
            if flags & 2:
                if len(output) >= limit:
                    return False
                output.append(table[at + 2] | UInt8((flags & 1) << 7))
            node = Int(table[at]) | (Int(table[at + 1]) << 7)
            accepted = (flags & 8) != 0
    return accepted


def string(source: List[UInt8], mut at: Int, mut output: List[UInt8]) -> Int:
    if at >= len(source):
        return COMPRESSION_ERROR
    var encoded = (Int(source[at]) & 128) != 0
    var n = 0
    if not integer(source, at, 7, n) or n > len(source) - at:
        return COMPRESSION_ERROR
    output.clear()
    if encoded:
        if not huffman(source, at, n, output, MAX_STRING):
            return COMPRESSION_ERROR
    else:
        if n > MAX_STRING:
            return HEADER_LIMIT
        output.extend(
            Span(unsafe_ptr=source.unsafe_ptr().unsafe_offset(at), length=n)
        )
    at += n
    return 0


struct Decoder(Movable):
    var entries: List[Field]
    var bytes: Int
    var capacity: Int
    var allowed: Int

    def __init__(out self, allowed: Int = 4096):
        self.entries = List[Field]()
        self.bytes = 0
        self.allowed = max(0, min(allowed, 4096))
        self.capacity = self.allowed

    def evict(mut self, incoming: Int = 0):
        while self.bytes + incoming > self.capacity and len(self.entries):
            self.bytes -= self.entries[len(self.entries) - 1].size()
            _ = self.entries.pop()

    def lookup(self, index: Int, mut result: Field) -> Bool:
        if 1 <= index <= 61:
            result.assign(
                static_name(index).as_bytes(), static_value(index).as_bytes()
            )
            return True
        if index >= 62 and index - 62 < len(self.entries):
            ref entry = self.entries[index - 62]
            result.assign(
                Span(
                    unsafe_ptr=entry.name.unsafe_ptr(), length=len(entry.name)
                ),
                Span(
                    unsafe_ptr=entry.value.unsafe_ptr(), length=len(entry.value)
                ),
                entry.never_index,
            )
            return True
        return False

    def decode(mut self, source: List[UInt8], mut fields: List[Field]) -> Int:
        var count = 0
        var code = self.decode_into(source, fields, count)
        fields.shrink(count)
        return code

    def decode_into(
        mut self, source: List[UInt8], mut fields: List[Field], mut count: Int
    ) -> Int:
        if len(source) > MAX_HEADER_BYTES:
            return HEADER_LIMIT
        var at = 0
        var total = 0
        var seen = False
        while at < len(source):
            var first = Int(source[at])
            var number = 0
            if (first & 0xE0) == 0x20:
                if (
                    seen
                    or not integer(source, at, 5, number)
                    or number > self.allowed
                ):
                    return COMPRESSION_ERROR
                self.capacity = number
                self.evict()
                continue
            seen = True
            if count >= MAX_FIELDS:
                return HEADER_LIMIT
            if count == len(fields):
                fields.append(Field())
            ref field = fields[count]
            field.name.clear()
            field.value.clear()
            field.never_index = False
            if first & 128:
                if not integer(source, at, 7, number) or not self.lookup(
                    number, field
                ):
                    return COMPRESSION_ERROR
            else:
                var indexed = (first & 64) != 0
                if not integer(source, at, 6 if indexed else 4, number):
                    return COMPRESSION_ERROR
                var error = 0
                if number:
                    if not self.lookup(number, field):
                        return COMPRESSION_ERROR
                else:
                    error = string(source, at, field.name)
                if error:
                    return error
                error = string(source, at, field.value)
                if error:
                    return error
                field.never_index = (first & 0xF0) == 0x10
                if indexed:
                    var size = field.size()
                    self.evict(size)
                    if size <= self.capacity:
                        self.entries.insert(0, field.copy())
                        self.bytes += size
            total += field.size()
            if total > MAX_HEADER_BYTES:
                return HEADER_LIMIT
            count += 1
        return 0


def append_integer(mut output: List[UInt8], value: Int, prefix: Int, tag: Int):
    var mask = (1 << prefix) - 1
    if value < mask:
        output.append(UInt8(tag | value))
        return
    output.append(UInt8(tag | mask))
    var remaining = value - mask
    while remaining >= 128:
        output.append(UInt8((remaining & 127) | 128))
        remaining >>= 7
    output.append(UInt8(remaining))


def append_string(mut output: List[UInt8], value: List[UInt8]):
    append_integer(output, len(value), 7, 0)
    for b in value:
        output.append(b)


def encode(fields: List[Field], mut output: List[UInt8]) -> Bool:
    output.clear()
    # Empty dynamic table, even if the peer changed SETTINGS_HEADER_TABLE_SIZE.
    output.append(0x20)
    if len(fields) > MAX_FIELDS:
        return False
    var total = 0
    for field in fields:
        total += field.size()
        if total > MAX_HEADER_BYTES:
            return False
        var index = 0
        for i in range(1, 62):
            if equal(field.name, static_name(i)):
                index = i
                break
        append_integer(output, index, 4, 0x10 if field.never_index else 0)
        if index == 0:
            append_string(output, field.name)
        append_string(output, field.value)
    return len(output) <= MAX_HEADER_BYTES


def static_index(name: List[UInt8]) -> Int:
    var n = len(name)
    if n >= FIRST_NAME_BY_LENGTH.byte_length():
        return 0
    var i = Int(FIRST_NAME_BY_LENGTH.as_bytes()[n])
    while i:
        if equal(name, static_name(i)):
            return i
        i = Int(NEXT_NAME_OF_LENGTH.as_bytes()[i])
    return 0


def encode_literal(
    mut output: List[UInt8],
    index: Int,
    name: Span[UInt8, _],
    value: Span[UInt8, _],
    never_index: Bool = False,
):
    append_integer(output, index, 4, 0x10 if never_index else 0)
    if index == 0:
        append_integer(output, len(name), 7, 0)
        output.extend(name)
    append_integer(output, len(value), 7, 0)
    output.extend(value)
