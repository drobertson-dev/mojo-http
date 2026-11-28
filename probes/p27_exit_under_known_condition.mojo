# Probe 27: an exit under a condition the optimizer knows, in a place that
# does not always run.
#
# Synchronous code, no unsafe code, default optimization. Mojo 1.2.0's
# optimizer follows a loop a few passes at a time with the values it knows.
# On the first pass it follows, `k == 0` is known here, so the inner `if`
# leaves the loop, and it stops following the code after it. That is right
# where the inner `if` always runs. It is not where the inner `if` stands in
# an arm of an `if`/`elif` chain, in a `try`, `except` or try-`else` block,
# or in a `comptime if`: those may not run at all, and what comes after them
# is then taken for dead. The function gives the answer of the pass that
# left, whatever its arguments are (upstream report 12; the SCCP pass, which
# keeps "control leaves here" when it comes back out of an operation it
# does not model). No diagnostic. At -O0 the answers are right.
#
# What makes it happen is the condition being known on a pass the optimizer
# follows: a counter or a flag that starts as a constant, tested for that
# value. The controls test something it cannot know (an argument), or have
# the inner `if` where it always runs. No known condition is needed where
# both sides of the inner `if` leave, one by `break` and one by `continue`,
# in a loop the optimizer follows to its end (H): it then knows the `if`
# leaves. The lint reports both shapes (E10). The toolchain's patch 0041
# fixes it.


@no_inline
def opaque(x: Int) -> Int:
    return x


def in_elif_arm(a: Bool, b: Bool) -> Int:
    var r = 0
    var k = 0
    while k < 3:
        if a:
            if k == 0:
                r = 1
                break
        elif b:
            r = 2
        else:
            r = 0
        k += 1
    return r


def in_elif_arm_unknown(a: Bool, b: Bool, at: Int) -> Int:
    """Control: the inner condition is on an argument."""
    var r = 0
    var k = 0
    while k < 3:
        if a:
            if k == at:
                r = 1
                break
        elif b:
            r = 2
        else:
            r = 0
        k += 1
    return r


def in_two_arm_if(a: Bool) -> Int:
    """Control: no `elif`, which the optimizer models."""
    var r = 0
    var k = 0
    while k < 3:
        if a:
            if k == 0:
                r = 1
                break
        else:
            r = 0
        k += 1
    return r


def in_except(h: Bool) -> Int:
    var r = 0
    var k = 0
    while k < 3:
        try:
            if h:
                raise Error("boom")
        except:
            if k == 0:
                r = 1
                break
        k += 1
    return r


def in_try_else(h: Bool) -> Int:
    var r = 0
    var k = 0
    while k < 3:
        try:
            if h:
                raise Error("boom")
        except:
            pass
        else:
            if k == 0:
                r = 1
                break
        k += 1
    return r


def in_try_body(h: Bool) -> Int:
    var r = 0
    var k = 0
    while k < 3:
        try:
            if h:
                raise Error("boom")
            if k == 0:
                r = 1
                break
        except:
            pass
        k += 1
    return r


def in_comptime_arm[with_exit: Bool]() -> Int:
    var r = 0
    var k = 0
    while k < 3:
        comptime if with_exit:
            if k == 0:
                r = 1
                break
        k += 1
    return r


def break_or_continue(a: Bool, b: Bool, x: Int) -> Int:
    """Both sides of the inner `if` leave, on a test of an argument, in a
    loop of three passes."""
    var total = 0
    for _ in range(3):
        if a:
            if x > 0:
                break
            else:
                continue
        elif b:
            total += 10
        total += 1
    return total


def break_or_continue_any_count(a: Bool, b: Bool, x: Int, n: Int) -> Int:
    """Control: a loop whose count the optimizer does not know."""
    var total = 0
    for _ in range(n):
        if a:
            if x > 0:
                break
            else:
                continue
        elif b:
            total += 10
        total += 1
    return total


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    var no = opaque(0) == 1
    var yes = opaque(1) == 1
    check("A elif arm not taken                :", in_elif_arm(no, no), 0)
    check("A elif arm not taken, other arm     :", in_elif_arm(no, yes), 2)
    check("A elif arm taken                    :", in_elif_arm(yes, no), 1)
    check("B except block, nothing raised      :", in_except(no), 0)
    check("B except block, raised              :", in_except(yes), 1)
    check("C try-else, raised every pass       :", in_try_else(yes), 0)
    check("D try block, raised before the exit :", in_try_body(yes), 0)
    check("E comptime arm absent               :", in_comptime_arm[False](), 0)
    check("E comptime arm present              :", in_comptime_arm[True](), 1)
    check("F condition on an argument (control):", in_elif_arm_unknown(no, yes, opaque(0)), 2)
    check("G two-arm if (control)              :", in_two_arm_if(no), 0)
    check("H break or continue, arm not taken  :", break_or_continue(no, no, opaque(0)), 3)
    check("H break or continue, other arm      :", break_or_continue(no, yes, opaque(0)), 33)
    check("I count not known (control)         :", break_or_continue_any_count(no, yes, opaque(0), opaque(3)), 33)
