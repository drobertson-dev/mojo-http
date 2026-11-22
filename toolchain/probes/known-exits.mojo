"""Control that leaves under a condition the optimizer knows.

The optimizer follows a function with what it knows of its values, a few
passes of each loop at a time. On a pass where it knows a condition, it
knows which way an `if` goes, and where that way leaves (a `break`, a
`return`) it stops following the code after it. Each function here has such
an exit in a place that does not always run, or a loop that may make no
pass, or a variable set before the exit: the answer must be the one the
program gives without optimization.

Every argument comes through `opaque`, so nothing is known at the call.
"""


@no_inline
def opaque(x: Int) -> Int:
    return x


@no_inline
def flag(x: Int) -> Bool:
    return x != 0


@no_inline
def touch(mut x: Int):
    x += 1


@no_inline
def note(b: Bool):
    """Reads a flag, so that its first value counts as used."""
    pass


# --- an exit in a region that may not run -------------------------------


def in_elif_arm(a: Bool, b: Bool) -> Int:
    """The exit is in the first arm of an if / elif / else."""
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


def in_elif_arm_changes_nothing(a: Bool, b: Bool, n: Int) -> Int:
    """The same in a loop of unknown length, the exit setting nothing."""
    var r = 0
    var k = 0
    while k < n:
        if a:
            if k == 0:
                break
        elif b:
            pass
        r = 5
        k += 1
    return r


def in_except(h: Bool) -> Int:
    """The exit is in the `except` block: it runs only if the try raised."""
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
    """The exit is in the `else` clause of the try."""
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
    """The exit is in the try block, after a statement that may raise."""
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


def in_comptime_arm[with_exit: Bool](h: Bool) -> Int:
    """The exit is in the arm of a `comptime if`."""
    var r = 0
    var k = 0
    while k < 3:
        comptime if with_exit:
            if k == 0:
                r = 1
                break
        k += 1
    return r


@always_inline
def returns_in_except(h: Bool) -> Int:
    """Inlined: the return under a flag the optimizer works out is a break of
    the caller's scope, in the `except` block."""
    var known = False
    var i = 0
    while i != 2:
        i += 1
        known = True
    try:
        if h:
            raise Error("boom")
    except:
        if known:
            return 0
    return 7


# --- a loop that may make no pass ---------------------------------------


@always_inline
def found_in_range(n: Int) -> Int:
    """Every pass sets `found`, the third leaves. With n <= 0 there is no
    pass and `found` is as it was."""
    var found = 0
    for i in range(n):
        found = 1
        if i == 2:
            return found
    return found


@always_inline
def found_in_while(n: Int) -> Int:
    var found = 0
    var i = 0
    while i < n:
        found = 1
        if i == 2:
            return found
        i += 1
    return found


@no_inline
def found_not_inlined(n: Int) -> Int:
    var found = 0
    var i = 0
    while i < n:
        found = 1
        if i == 2:
            return found
        i += 1
    return found


# --- a variable set before a return the optimizer knows is taken ---------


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


@no_inline
def returns_on_second_pass(a: Int) -> Int:
    var i = 7
    while True:
        var x: Int
        if i <= 7:
            x = 7
        else:
            return 7
        if x == a:
            return a
        i += 2


# --- a slot written in a counted loop that returns on its first pass -----


@no_inline
def slot_in_returning_loop(n: Int, m: Int) -> Int:
    """The first loop's `else` sets a flag; once that loop is a counted one
    the flag is known, and the second loop returns on its first pass. With
    m <= 0 it makes no pass and x is as it was."""
    var done = False
    note(done)
    var i = 0
    while i < n:
        i += 1
    else:
        done = True
    var x = 100
    var j = 0
    while j < m:
        x = j + 7
        if done:
            return x
        touch(x)
        j += 1
    return x


@no_inline
def slot_beside_carried_value(n: Int, m: Int) -> Int:
    var done = False
    note(done)
    var i = 0
    while i < n:
        i += 1
    else:
        done = True
    var x = 100
    var acc = 55
    var j = 0
    while j < m:
        acc += j
        x = j + 7
        if done:
            return x + acc
        touch(x)
        j += 1
    return x


def check(name: StringLiteral, got: Int, want: Int, mut wrong: Int):
    if got != want:
        wrong += 1
        print("WRONG", name, "gives", got, "for", want)


def main():
    var wrong = 0
    var no = flag(opaque(0))
    var yes = flag(opaque(1))

    check("in_elif_arm(False, False)", in_elif_arm(no, no), 0, wrong)
    check("in_elif_arm(False, True)", in_elif_arm(no, yes), 2, wrong)
    check("in_elif_arm(True, False)", in_elif_arm(yes, no), 1, wrong)
    check("in_elif_arm_changes_nothing(False, False, 3)", in_elif_arm_changes_nothing(no, no, opaque(3)), 5, wrong)
    check("in_elif_arm_changes_nothing(True, False, 3)", in_elif_arm_changes_nothing(yes, no, opaque(3)), 0, wrong)
    check("in_except(False)", in_except(no), 0, wrong)
    check("in_except(True)", in_except(yes), 1, wrong)
    check("in_try_else(True)", in_try_else(yes), 0, wrong)
    check("in_try_else(False)", in_try_else(no), 1, wrong)
    check("in_try_body(True)", in_try_body(yes), 0, wrong)
    check("in_try_body(False)", in_try_body(no), 1, wrong)
    check("in_comptime_arm[False]", in_comptime_arm[False](no), 0, wrong)
    check("in_comptime_arm[True]", in_comptime_arm[True](no), 1, wrong)
    check("returns_in_except(False)", returns_in_except(no), 7, wrong)
    check("returns_in_except(True)", returns_in_except(yes), 0, wrong)

    for n in range(0, 6):
        var want = 0 if n == 0 else 1
        check("found_in_range", found_in_range(opaque(n)), want, wrong)
        check("found_in_while", found_in_while(opaque(n)), want, wrong)
        check("found_not_inlined", found_not_inlined(opaque(n)), want, wrong)
    check("found_in_range(-3)", found_in_range(opaque(-3)), 0, wrong)

    check("set_then_returns", set_then_returns(opaque(5)), 0, wrong)
    check("set_then_returns_then_used", set_then_returns_then_used(opaque(5)), 0, wrong)
    check("set_then_returns_then_loops", set_then_returns_then_loops(opaque(5)), 0, wrong)
    check("returns_on_second_pass(3)", returns_on_second_pass(opaque(3)), 7, wrong)
    check("returns_on_second_pass(7)", returns_on_second_pass(opaque(7)), 7, wrong)

    for n in range(0, 2):
        for m in range(0, 3):
            check("slot_in_returning_loop", slot_in_returning_loop(opaque(n), opaque(m)), 100 if m == 0 else 7, wrong)
            check("slot_beside_carried_value", slot_beside_carried_value(opaque(n), opaque(m)), 100 if m == 0 else 62, wrong)

    if wrong == 0:
        print("PASS known exits: regions that may not run, loops that make no pass, values set before a return, slots in returning loops")
    else:
        print("FAIL known exits:", wrong, "wrong")
