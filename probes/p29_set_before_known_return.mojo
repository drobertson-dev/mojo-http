# STOCK: no build
# Probe 29: a variable set just before a `return` the optimizer knows is
# taken.
#
# Synchronous code, no unsafe code, default optimization. On the first pass
# of the loop the optimizer follows, `k == 0` is known, so only the branch
# that returns is followed. Mojo 1.2.0's optimizer does not take a `return`
# for a way out, as it does a `break`: it goes on into the code after the
# `if`, on a pass the program cannot make, and reads there the value `v`
# has after the `if`, which nothing gave on the way it followed. What it
# reads is memory that was never written (upstream report 12; the SCCP
# pass). The build then fails more often than not, each time differently:
# a crash, or an error such as "'kgen.param.constant' op invalid use of
# parameter with no declaration" with a name from somewhere else in the
# program. When it does build, the answers are right (the garbage lands in
# code that cannot run). At -O0 it always builds.
#
# Hence `# STOCK: no build` above: on the pinned release this probe may or
# may not build. The `+=` in the first function matters: it keeps `v` in
# memory until the operator is inlined, which is late enough for this pass
# to be the next one. The toolchain's patch 0042 fixes it.


@no_inline
def opaque(x: Int) -> Int:
    return x


def set_then_returns(n: Int) -> Int:
    var v = n
    var k = 0
    while k < 3:
        if k == 0:
            v += 1
            return 0
        k += 1
    return v


def set_then_returns_then_used(n: Int) -> Int:
    var v = n
    var k = 0
    while k < 3:
        if k == 0:
            v = 2
            return v - 2
        v += 4
        k += 1
    return v


def set_then_returns_then_loops(n: Int) -> Int:
    var v = n
    var k = 0
    while k < 3:
        if k == 0:
            v = 2
            return v - 2
        while v < 10:
            v += 4
        k += 1
    return v


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    check("A set, then returns                 :", set_then_returns(opaque(5)), 0)
    check("B set, returns; used after the if   :", set_then_returns_then_used(opaque(5)), 0)
    check("C set, returns; a loop after the if :", set_then_returns_then_loops(opaque(5)), 0)
