"""HTTP/2 request field semantics, independent of framing and task state."""
from .hpack import Field, equal
from .frame import PROTOCOL_ERROR
from http.parser import _authority, _path_query, ByteRange
from http.fields import valid_field_value
from std.collections import Span


def token(b: UInt8) -> Bool:
    var c = Int(b)
    return (
        48 <= c <= 57
        or 97 <= c <= 122
        or c in (33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126)
    )


def same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def lower_equal(bytes: List[UInt8], text: StringSpan) -> Bool:
    if len(bytes) != text.byte_length():
        return False
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if 65 <= c <= 90:
            c += 32
        if c != Int(text.as_bytes()[i]):
            return False
    return True


def valid_field(field: Field) -> Bool:
    if not len(field.name):
        return False
    var begin = 1 if field.name[0] == 58 else 0
    if begin == len(field.name):
        return False
    for i in range(begin, len(field.name)):
        if not token(field.name[i]):
            return False
    if not valid_field_value(
        Span(unsafe_ptr=field.value.unsafe_ptr(), length=len(field.value))
    ):
        return False
    if (
        equal(field.name, "connection")
        or equal(field.name, "proxy-connection")
        or equal(field.name, "keep-alive")
        or equal(field.name, "transfer-encoding")
        or equal(field.name, "upgrade")
    ):
        return False
    if equal(field.name, "te") and not lower_equal(field.value, "trailers"):
        return False
    return True


struct Request(Movable):
    var fields: List[Field]
    var method: List[UInt8]
    var path: List[UInt8]
    var authority: List[UInt8]
    var content_length: Int
    var regular_start: Int
    var head: Bool
    var connect: Bool

    def __init__(out self):
        self.fields = List[Field]()
        self.method = List[UInt8]()
        self.path = List[UInt8]()
        self.authority = List[UInt8]()
        self.content_length = -1
        self.regular_start = 0
        self.head = False
        self.connect = False

    def reset(mut self):
        # Reusable decoded fields never escape the generational slot. Bound
        # the aggregate capacity, not just individual field lengths.
        var capacity = (
            self.method.capacity()
            + self.path.capacity()
            + self.authority.capacity()
        )
        for field in self.fields:
            capacity += field.name.capacity() + field.value.capacity()
        if capacity > 4096:
            self = Self()
            return
        self.method.clear()
        self.path.clear()
        self.authority.clear()
        for i in range(len(self.fields)):
            self.fields[i].name.clear()
            self.fields[i].value.clear()
            self.fields[i].never_index = False
        self.content_length = -1
        self.regular_start = 0
        self.head = False
        self.connect = False

    def parse(mut self, var fields: List[Field], secure: Bool) -> Int:
        self.method.clear()
        self.path.clear()
        self.authority.clear()
        self.content_length = -1
        self.regular_start = 0
        self.head = False
        self.connect = False
        var seen = 0
        var regular = False
        var host = List[UInt8]()
        var has_host = False
        for field in fields:
            if not valid_field(field):
                return PROTOCOL_ERROR
            if field.name[0] == 58:
                if regular:
                    return PROTOCOL_ERROR
                var flag: Int
                if equal(field.name, ":method"):
                    flag = 1
                    self.method.extend(Span(field.value))
                    if not len(field.value):
                        return PROTOCOL_ERROR
                    for b in field.value:
                        if not token(b) and not 65 <= Int(b) <= 90:
                            return PROTOCOL_ERROR
                elif equal(field.name, ":scheme"):
                    flag = 2
                    if not equal(field.value, "https" if secure else "http"):
                        return PROTOCOL_ERROR
                elif equal(field.name, ":path"):
                    flag = 4
                    self.path.extend(Span(field.value))
                elif equal(field.name, ":authority"):
                    flag = 8
                    self.authority.extend(Span(field.value))
                    if not len(field.value):
                        return PROTOCOL_ERROR
                else:
                    return PROTOCOL_ERROR
                if seen & flag:
                    return PROTOCOL_ERROR
                seen |= flag
            else:
                regular = True
                if equal(field.name, "host"):
                    if has_host or not len(field.value):
                        return PROTOCOL_ERROR
                    host = field.value.copy()
                    has_host = True
                if equal(field.name, "content-length"):
                    if not len(field.value):
                        return PROTOCOL_ERROR
                    var n = 0
                    for b in field.value:
                        if (
                            b < 48
                            or b > 57
                            or n > (0x7FFFFFFFFFFFFFFF - Int(b) + 48) // 10
                        ):
                            return PROTOCOL_ERROR
                        n = n * 10 + Int(b) - 48
                    if self.content_length >= 0 and n != self.content_length:
                        return PROTOCOL_ERROR
                    self.content_length = n
        self.head = equal(self.method, "HEAD")
        self.connect = equal(self.method, "CONNECT")
        if self.connect:
            if seen != 9:
                return PROTOCOL_ERROR
        else:
            if seen & 7 != 7 or not len(self.path):
                return PROTOCOL_ERROR
            if self.path[0] != 47 and not (
                equal(self.method, "OPTIONS") and equal(self.path, "*")
            ):
                return PROTOCOL_ERROR
            if _path_query(Int(self.path.unsafe_ptr()), 0, len(self.path)) < 0:
                return PROTOCOL_ERROR
        if seen & 8:
            if has_host and not same(host, self.authority):
                return PROTOCOL_ERROR
        elif has_host:
            self.authority = host^
        else:
            return PROTOCOL_ERROR
        if not _authority(
            Int(self.authority.unsafe_ptr()),
            ByteRange(0, len(self.authority)),
            self.connect,
        ):
            return PROTOCOL_ERROR
        # Normalize only after validating every received field. HPACK's field
        # count/byte limits and dynamic table still see the original wire list.
        # Native handlers and ASGI share this application-facing request view.
        # RFC 9113: Cookie crumbs join with '; ', never a comma. Keep the first
        # field's position and every value byte, including repeated names.
        var cookie = -1
        var i = 0
        while i < len(fields):
            if equal(fields[i].name, "cookie"):
                if cookie >= 0:
                    var part = fields.pop(i)
                    fields[cookie].value.append(59)
                    fields[cookie].value.append(32)
                    for b in part.value:
                        fields[cookie].value.append(b)
                    fields[cookie].never_index |= part.never_index
                    continue
                cookie = i
            i += 1
        self.regular_start = 0
        while (
            self.regular_start < len(fields)
            and fields[self.regular_start].name[0] == 58
        ):
            self.regular_start += 1
        self.fields = fields^
        return 0


def trailers(fields: List[Field]) -> Int:
    for field in fields:
        if not valid_field(field) or field.name[0] == 58:
            return PROTOCOL_ERROR
        if equal(field.name, "content-length") or equal(field.name, "host"):
            return PROTOCOL_ERROR
    return 0
