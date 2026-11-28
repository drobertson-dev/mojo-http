"""Computed global names use static bytes; repeated lookup retains one payload."""
from std.ffi import _Global
from std.testing import assert_equal


def initial() -> Int:
    return 7


@inline(.never)
def lookup[part: StaticString]() raises -> Int:
    comptime G = _Global[
        "native.global.key.materialization.regression:" + part, initial
    ]
    return G.get_or_create_ptr()[]


def main() raises:
    comptime A = _Global[
        "native.global.key.materialization.regression:one", initial
    ]
    comptime B = _Global[
        "native.global.key.materialization.regression:" + StaticString("one"),
        initial,
    ]
    var first = A.get_or_create_ptr()
    var second = B.get_or_create_ptr()
    assert_equal(Int(first), Int(second))
    for _ in range(1000):
        assert_equal(lookup["one"](), 7)
        assert_equal(lookup["café-λ-字"](), 7)
        assert_equal(lookup[""](), 7)
    print("PASS computed global keys: stable identity and 3000 repeated lookups")
