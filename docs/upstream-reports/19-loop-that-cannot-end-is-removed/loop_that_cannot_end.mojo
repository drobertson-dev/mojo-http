# Report 19: a loop that can never end is removed at -O1 and above, and the
# program goes on past it.
#
# `i` steps by two from 0 and the bound is the largest Int, which is odd: `i`
# passes it, wraps to the smallest Int and goes round again, for ever.
# Expected: no output; the program runs until it is stopped.
from std.sys import argv


@no_inline
def spin(n: Int) -> Int:
    var i = 0
    while i < n:
        i += 2
    return 7


def main():
    # 9223372036854775807 when run without arguments.
    var n = 9223372036854775806 + len(argv())
    print("went on past a loop that cannot end:", spin(n))
