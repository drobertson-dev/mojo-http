# Probe 28: a counted loop that makes no pass.
#
# Synchronous code, no unsafe code, default optimization. A counted loop
# tests before its first pass; with nothing to count it makes none, and a
# variable it would have set is as it was. Mojo 1.2.0's optimizer follows the
# loop from its first pass and takes the variable's value after the loop
# from the passes it followed alone. Here every pass sets `found` to 1 and
# the third leaves the function, so it has followed every way round the loop
# and concludes `found` is 1 after it: also for `n <= 0`, where no pass was
# made and `found` is 0 (upstream report 12; the SCCP pass, which does not
# count the way past a for-loop among the loop's ways out). No diagnostic.
# At -O0 the answers are right.
#
# It takes a function that is inlined: there the `return` is a jump out of
# the caller's code, which ends the optimizer's walk of that pass. In a
# function that is not inlined the walk goes on (wrongly, into code that
# cannot run) and never settles, so the answer is right. A loop with nothing
# that leaves, or whose passes set different values, is right too. The
# toolchain's patch 0044 fixes it.


@no_inline
def opaque(x: Int) -> Int:
    return x


@always_inline
def seen_in_range(n: Int) -> Int:
    var found = 0
    for i in range(n):
        found = 1
        if i == 2:
            return found
    return found


@always_inline
def seen_in_while(n: Int) -> Int:
    var found = 0
    var i = 0
    while i < n:
        found = 1
        if i == 2:
            return found
        i += 1
    return found


@no_inline
def seen_not_inlined(n: Int) -> Int:
    """Control: not inlined."""
    var found = 0
    var i = 0
    while i < n:
        found = 1
        if i == 2:
            return found
        i += 1
    return found


@always_inline
def seen_without_exit(n: Int) -> Int:
    """Control: nothing leaves the loop early."""
    var found = 0
    var i = 0
    while i < n:
        found = 1
        i += 1
    return found


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    check("A for over range(0), no pass        :", seen_in_range(opaque(0)), 0)
    check("A for over range(-3), no pass       :", seen_in_range(opaque(-3)), 0)
    check("A for over range(5)                 :", seen_in_range(opaque(5)), 1)
    check("B while, no pass                    :", seen_in_while(opaque(0)), 0)
    check("B while, five passes                :", seen_in_while(opaque(5)), 1)
    check("C not inlined, no pass (control)    :", seen_not_inlined(opaque(0)), 0)
    check("D no early exit, no pass (control)  :", seen_without_exit(opaque(0)), 0)
