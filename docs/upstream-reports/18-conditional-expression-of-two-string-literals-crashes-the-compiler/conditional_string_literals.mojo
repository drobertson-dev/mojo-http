# Report 18: a conditional expression whose two arms are string literals, for
# a variable declared `StringSpan`.
# Expected: 10 0, then 1 4 0.


@no_inline
def pick(flag: Bool) -> Int:
    var span: StringSpan = "text/plain" if flag else ""
    return span.byte_length()


@no_inline
def nested(first: Bool, second: Bool) -> Int:
    var span: StringSpan = "a" if first else ("long" if second else "")
    return span.byte_length()


def main():
    print(pick(True), pick(False))
    print(nested(True, False), nested(False, True), nested(False, False))
