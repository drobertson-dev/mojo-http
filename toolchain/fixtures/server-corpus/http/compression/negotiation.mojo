"""HTTP content-coding selection, independent of the server and scheduler."""


from http.fields import ascii_equal_fold


def _quality(parameter: StringSpan) -> Int:
    var equals = parameter.find("=").or_else(-1)
    if equals < 0 or not ascii_equal_fold(parameter[byte=:equals].strip(), "q"):
        return 0
    var digits = parameter[byte=equals + 1:].strip().as_bytes()
    if not len(digits) or len(digits) > 5 or not 48 <= Int(digits[0]) <= 49:
        return 0
    var whole = 1000 if digits[0] == 49 else 0
    if len(digits) == 1:
        return whole
    if digits[1] != 46:
        return 0
    var scale = 100
    var fraction = 0
    for digit in digits[2:]:
        if digit < 48 or digit > 57:
            return 0
        fraction += (Int(digit) - 48) * scale
        scale //= 10
    return 0 if whole and fraction else whole + fraction


def coding_q(
    value: StringSpan, coding: StringSpan, *, implicit_identity: Bool = False
) -> Int:
    """Read explicit and wildcard quality values directly from the field.

    Identity has no explicit rank unless named or excluded by a wildcard.
    Repeated values use the lowest quality, including malformed parameters.
    """
    var named = -1
    var wildcard = -1
    var start = 0
    while start < value.byte_length():
        var end = value.find(",", start).or_else(-1)
        if end < 0:
            end = value.byte_length()
        var item = value[byte=start:end]
        var semi = item.find(";").or_else(-1)
        var name = item[byte=:(semi if semi >= 0 else item.byte_length())].strip()
        var requested = ascii_equal_fold(name, coding)
        if requested or name == "*":
            var q = _quality(item[byte=semi + 1:]) if semi >= 0 else 1000
            if requested:
                named = q if named < 0 else min(named, q)
            else:
                wildcard = q if wildcard < 0 else min(wildcard, q)
        start = end + 1
    if named >= 0:
        return named
    if implicit_identity:
        return 0 if wildcard == 0 else -1
    return max(wildcard, 0)


def compressible(value: StringSpan) -> Bool:
    var text = String(value).split(";")[0].strip().lower()
    return (
        text.startswith("text/")
        or text.endswith("+json")
        or text.endswith("+xml")
        or text
        in (
            "application/json",
            "application/javascript",
            "application/xml",
            "application/wasm",
            "application/x-ndjson",
            "image/svg+xml",
        )
    )


def token(value: StringSpan, name: StringSpan) -> Bool:
    for part in String(value).split(","):
        if part.strip().split("=")[0].strip().lower() == name:
            return True
    return False
