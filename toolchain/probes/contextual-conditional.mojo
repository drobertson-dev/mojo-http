"""Partially bound contextual types infer each branch before merging values."""
from std.testing import assert_equal


@no_inline
def select(flag: Bool) -> Int:
    var span: StringSpan = "text/plain" if flag else ""
    return span.byte_length()


@no_inline
def owned(flag: Bool) -> Int:
    var first = String("a long first string whose storage is owned")
    var second = String("another owned string")
    var span: StringSpan = first if flag else second
    return span.byte_length()


@no_inline
def mixed(flag: Bool) -> Int:
    var text = String("owned text")
    var borrowed = StringSpan(text)
    var span: StringSpan = "static" if flag else borrowed
    return span.byte_length()


@no_inline
def nested(first: Bool, second: Bool) -> Int:
    var span: StringSpan = "a" if first else ("long" if second else "")
    return span.byte_length()


def main() raises:
    assert_equal(select(True), 10)
    assert_equal(select(False), 0)
    assert_equal(owned(True), 42)
    assert_equal(owned(False), 20)
    assert_equal(mixed(True), 6)
    assert_equal(mixed(False), 10)
    assert_equal(nested(True, False), 1)
    assert_equal(nested(False, True), 4)
    assert_equal(nested(False, False), 0)
    print(
        "PASS contextual conditional inference, literals and borrowed origins"
    )
