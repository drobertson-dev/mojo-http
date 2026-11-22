"""Safe scalar tail positions remain candidates for LLVM sibling-call lowering."""
from std.sys import argv


@no_inline
def scalar_leaf(value: Int) -> Int:
    return value + 1


@no_inline
def scalar_tail(value: Int) -> Int:
    return scalar_leaf(value)


@no_inline
def scalar_nontail(value: Int) -> Int:
    return scalar_leaf(value) + value


def main() raises:
    var args = argv()
    var value = Int(args[1]) if len(args) > 1 else 41
    print("tail control", scalar_tail(value))
    print("non-tail control", scalar_nontail(value))
