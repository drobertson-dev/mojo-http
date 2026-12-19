# Report 12, third fault: each line should end in OK. Mojo 1.2.0 prints
# BROKEN for A and B at the default optimization level (right at -O0). The
# nightly 1.3.0.dev2026112105 prints BROKEN for B and C.
#
#   mojo run loop_makes_no_pass.mojo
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
    var found = 0
    var i = 0
    while i < n:
        found = 1
        if i == 2:
            return found
        i += 1
    return found


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    check("A for over range(0), no pass:", seen_in_range(opaque(0)), 0)
    check("B while, no pass            :", seen_in_while(opaque(0)), 0)
    check("C not inlined, no pass      :", seen_not_inlined(opaque(0)), 0)
    check("D five passes (control)     :", seen_in_while(opaque(5)), 1)
