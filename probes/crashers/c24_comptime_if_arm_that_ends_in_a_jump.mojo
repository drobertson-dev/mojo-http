# EXPECT: compiler crash at -O1 and above (a segmentation fault while the comptime for is expanded)
# FIXED: 11 207
# LEVELS: -O0 -O1 -O3
# A `comptime if` arm that ends in a jump (here the `continue` of the
# `comptime for` around it) cuts off the code after the `comptime if`: the
# expansion kept that code in a block of its own until the function was
# finished, without the values the `comptime if` gave it. Where the
# `comptime if` stood inside a run-time statement, a later jump of the
# `comptime for` in the cut-off code was still rewritten, with a value that
# was no longer there. The toolchain's patch 0068 takes the code out when
# it is cut off.
# Modular's 1.2.0 and its nightly of 2026-11-30 crash on this file at the
# default level.


@no_inline
def f(m: Int) -> Int:
    var h = m
    comptime for i in range(2):
        if m < 5:
            comptime if i == 0:
                h += 10
                continue
            comptime if i == 1:
                continue
        h += 100
    return h


def main():
    print(f(1), f(7))
