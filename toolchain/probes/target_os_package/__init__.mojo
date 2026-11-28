"""Precompilation must not recurse through C char's target-type predicate."""
from std.collections import ImmSpan


def size(value: ImmSpan[UInt8, _]) -> Int:
    var text = StringSpan(unsafe_from_utf8=value)
    return text.byte_length()
