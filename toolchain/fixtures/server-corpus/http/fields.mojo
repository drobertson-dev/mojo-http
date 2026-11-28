"""Byte-valued HTTP fields shared by parsers, writers and application adapters."""
from std.collections import Span, ImmSpan


def token(c: Int) -> Bool:
    return (
        48 <= c <= 57
        or 65 <= c <= 90
        or 97 <= c <= 122
        or c in (33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126)
    )


def ascii_equal_fold(left: StringSpan, right: StringSpan) -> Bool:
    """HTTP field names use ASCII case folding, without Unicode conversion."""
    if left.byte_length() != right.byte_length():
        return False
    var a = left.as_bytes()
    var b = right.as_bytes()
    for i in range(len(a)):
        var x = Int(a[i])
        var y = Int(b[i])
        if 65 <= x <= 90:
            x += 32
        if 65 <= y <= 90:
            y += 32
        if x != y:
            return False
    return True


def valid_field_name(name: ImmSpan[UInt8, _]) -> Bool:
    if not len(name):
        return False
    for b in name:
        if not token(Int(b)):
            return False
    return True


def valid_field_value(value: ImmSpan[UInt8, _]) -> Bool:
    """A field value after H1 wire OWS removal; H2 and setters forbid OWS."""
    if len(value) and (
        Int(value[0]) in (9, 32) or Int(value[len(value) - 1]) in (9, 32)
    ):
        return False
    for b in value:
        if (b < 32 and b != 9) or b == 127:
            return False
    return True


def core_response_field(name: StringSpan) -> Bool:
    return (
        ascii_equal_fold(name, "content-length")
        or ascii_equal_fold(name, "transfer-encoding")
        or ascii_equal_fold(name, "connection")
        or ascii_equal_fold(name, "keep-alive")
        or ascii_equal_fold(name, "upgrade")
        or ascii_equal_fold(name, "proxy-connection")
        or ascii_equal_fold(name, "trailer")
        or ascii_equal_fold(name, "te")
    )


def valid_response_field_bytes(
    name: StringSpan, value: ImmSpan[UInt8, _]
) -> Bool:
    if not valid_field_name(name.as_bytes()) or core_response_field(name):
        return False
    return valid_field_value(value)


def valid_response_field(name: StringSpan, value: StringSpan) -> Bool:
    return valid_response_field_bytes(name, value.as_bytes())


def valid_response_lines(lines: StringSpan) -> Bool:
    return valid_response_lines_bytes(lines.as_bytes())


def valid_response_lines_bytes(bytes: ImmSpan[UInt8, _]) -> Bool:
    var at = 0
    while at < len(bytes):
        var start = at
        while at < len(bytes) and bytes[at] != 58:
            if not token(Int(bytes[at])):
                return False
            at += 1
        if at == start or at == len(bytes):
            return False
        # The name has just been checked as ASCII tokens. Values remain bytes.
        var name = StringSpan(unsafe_from_utf8=bytes[start:at])
        at += 1
        var value = at
        while at < len(bytes) and bytes[at] != 13:
            at += 1
        if at + 1 >= len(bytes) or bytes[at + 1] != 10:
            return False
        # This API accepts complete H1 wire lines, including their separator
        # OWS. Application setters validate the unpadded value before encoding.
        var end = at
        while value < end and Int(bytes[value]) in (9, 32):
            value += 1
        while end > value and Int(bytes[end - 1]) in (9, 32):
            end -= 1
        if not valid_response_field_bytes(name, bytes[value:end]):
            return False
        at += 2
    return True
