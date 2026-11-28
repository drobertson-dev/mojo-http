# Probe 30: a variable set in a counted loop that returns on its first pass.
#
# Synchronous code, no unsafe code, default optimization. The first loop's
# `else` clause sets a flag; the second loop returns at once under it, after
# setting `x`. With `m <= 0` the second loop makes no pass and `x` is as it
# was. Mojo 1.2.0 gets this right, and so must any compiler: the probe is
# here because the toolchain's own patches got it wrong on the way (with
# patches 0035 to 0038 the function gave another variable's value, or the
# compiler stopped on an assertion, at -O1 and above: once the first loop
# is a counted one the flag is a known value, the second loop's body ends
# with the `return`, and the pass that turns `x` into a value the loop
# carries took the loop for one that goes round). The toolchain's patch
# 0039 fixes it; the candidate lane runs this so that it stays fixed.


@no_inline
def opaque(x: Int) -> Int:
    return x


@no_inline
def touch(mut x: Int):
    x += 1


@no_inline
def note(b: Bool):
    pass


@no_inline
def slot(n: Int, m: Int) -> Int:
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


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    check("A no pass of the second loop        :", slot(opaque(1), opaque(0)), 100)
    check("A one pass                          :", slot(opaque(1), opaque(2)), 7)
    check("B no pass, beside a carried value   :", slot_beside_carried_value(opaque(1), opaque(0)), 100)
    check("B one pass, beside a carried value  :", slot_beside_carried_value(opaque(1), opaque(2)), 62)
