# Report 12, first fault: each line should end in OK. Mojo 1.2.0 prints
# BROKEN for A, B, C and E at the default optimization level (right at -O0).
#
#   mojo run exit_under_known_condition.mojo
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


def break_or_continue(a: Bool, b: Bool, x: Int) -> Int:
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


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    var no = opaque(0) == 1
    var yes = opaque(1) == 1
    check("A elif arm not taken           :", in_elif_arm(no, no), 0)
    check("B elif arm not taken, other arm:", in_elif_arm(no, yes), 2)
    check("C except block, nothing raised :", in_except(no), 0)
    check("D elif arm taken (control)     :", in_elif_arm(yes, no), 1)
    check("E break or continue, other arm :", break_or_continue(no, yes, opaque(0)), 33)
