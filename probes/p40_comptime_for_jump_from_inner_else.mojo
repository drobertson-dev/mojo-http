# Probe 40: a `break` or `continue` of an outer `comptime for`, written in
# the `else` clause of an inner `comptime for` (Modular's Mojo 1.2.0 and its
# nightly of 2026-11-30: the jump does nothing; found 2026-11-30 in a review
# of this project's patch 0061, which repairs the same jump out of a
# run-time loop's `else`).
# STOCK: no build
# LEVELS: -O0 -O3
#
# A loop's `else` clause is outside the loop: a jump there belongs to the
# loop around it. The jumps of a `comptime for` named no loop (each belonged
# to the nearest `comptime for` around it), and the `else` clause is moved
# into the inner loop's body before the loops are expanded: there the
# nearest loop is the inner one, whose last pass is where control already
# is. `comptime for ...: ... else: continue`, the plainest form, went on
# with the rest of the outer pass. The jump now says how many comptime
# loops it passes over (patch 0068).
#
# Two things went with it. A `finally` clause is copied to each jump that
# leaves its `try`, and a `break` or `continue` written in the clause went
# to the wrong loop where the copy stood inside a `comptime for` that the
# `try` holds (at a `return` there, on Modular's 1.2.0 too). And code after
# a `comptime for` that nothing falls through (no `break`, an `else` clause
# that always leaves) was refused as using values nothing had set
# (Modular's 1.2.0: "use of uninitialized value"); it is cut off now, with
# a warning, as it is after an `if` that does not fall through.
#
# Each line is a function's answer for four arguments, then the values made
# and destroyed in all, beside what the same loops give in Python.

struct Counts:
    var made: Int
    var drops: Int

    def __init__(out self):
        self.made = 0
        self.drops = 0


comptime CountsPtr = Pointer[Counts, MutUntrackedOrigin]


struct Counted(Movable):
    var counts: CountsPtr

    @no_inline
    def __init__(out self, counts: CountsPtr):
        self.counts = counts
        self.counts[].made += 1

    @no_inline
    def __deinit__(deinit self):
        self.counts[].drops += 1

    @no_inline
    def one(self) -> Int:
        return 1


@no_inline
def continue_outer(p: CountsPtr, m: Int) -> Int:
    var r = 0
    comptime for i in range(3):
        var t = Counted(p)
        comptime for j in range(2):
            var s = Counted(p)
            r += s.one()
        else:
            if m == i:
                continue
        r += 100 * t.one()
    return r


@no_inline
def break_outer(p: CountsPtr, m: Int) -> Int:
    var r = 0
    comptime for i in range(3):
        var t = Counted(p)
        comptime for j in range(2):
            var s = Counted(p)
            r += s.one()
        else:
            if m == i:
                break
        r += 100 * t.one()
    return r


@no_inline
def break_inner_then_else_skipped(p: CountsPtr, m: Int) -> Int:
    # A break of the inner loop skips its else clause: the outer loop goes on.
    var r = 0
    comptime for i in range(3):
        var t = Counted(p)
        comptime for j in range(2):
            if m == i:
                break
            r += 1
        else:
            continue
        r += 100 * t.one()
    return r


@no_inline
def three_levels(p: CountsPtr, m: Int) -> Int:
    # The innermost loop's else clause is in the middle loop's body; the
    # middle loop's else clause is in the outer loop's body.
    var r = 0
    comptime for i in range(2):
        var a = Counted(p)
        comptime for j in range(2):
            var b = Counted(p)
            comptime for k in range(2):
                r += 1
            else:
                if m == j:
                    continue  # the next j
            r += 10 * b.one()
        else:
            if m == 5 + i:
                break  # leaves the i loop
        r += 100 * a.one()
    return r


@no_inline
def else_in_else(p: CountsPtr, m: Int) -> Int:
    # A loop in the else clause of a loop: its else clause is in the outer
    # loop's body too, and its break leaves the outer loop.
    var r = 0
    comptime for i in range(3):
        var a = Counted(p)
        comptime for j in range(2):
            r += 1
        else:
            comptime for k in range(2):
                r += 10
            else:
                if m == i:
                    break
        r += 100 * a.one()
    return r


@no_inline
def runtime_loop_between(p: CountsPtr, m: Int) -> Int:
    # A run-time loop stands between the two comptime loops.
    var r = 0
    comptime for i in range(2):
        var a = Counted(p)
        var u = 0
        while u < 2:
            comptime for j in range(2):
                r += 1
            else:
                if m == u:
                    break  # the while loop
            u += 1
        r += 100 * a.one()
    return r


@no_inline
def finally_breaks(m: Int) -> Int:
    # The `continue` in the inner loop's else clause leaves the `try`, so the
    # `finally` clause runs on the way, and its `break` leaves the i loop.
    var h = 0
    var n = 0
    comptime for i in range(3):
        try:
            comptime for k in range(2):
                h += 1
            else:
                if m == i:
                    continue
        finally:
            n += 1
            if n == 2:
                break
        h += 10
    return h + 100 * n


@no_inline
def finally_at_a_return(m: Int) -> Int:
    # The `finally` clause runs at a `return` inside the inner loop.
    var h = 0
    var n = 0
    comptime for i in range(2):
        try:
            comptime for k in range(2):
                h += 1
                if m == 1:
                    return h + 1000 + 100 * n
        finally:
            n += 1
            if n == 1:
                break
        h += 10
    return h + 100 * n


@no_inline
def finally_continues(m: Int) -> Int:
    var h = 0
    var n = 0
    comptime for i in range(3):
        try:
            comptime for k in range(2):
                h += 1
            else:
                if m == i:
                    break
        finally:
            n += 1
            if n == 1:
                continue
        h += 10
    return h + 100 * n


@no_inline
def else_always_leaves(m: Int) -> Int:
    # The inner loop has no `break` and its else clause always leaves: what
    # follows it is never reached (the compiler says so, in a warning).
    var h = 7
    comptime for i in range(2):
        comptime for j in range(2):
            h += m
        else:
            break
        h += 5
    return h


@no_inline
def else_always_returns(m: Int) -> Int:
    var h = 7
    comptime for i in range(2):
        h += m
    else:
        return h
    h += 5
    return h


def check(name: StaticString, p: CountsPtr, a: Int, b: Int, c: Int, d: Int, want: StaticString) -> Bool:
    var got = String(a, " ", b, " ", c, " ", d, " made ", p[].made, " drops ", p[].drops)
    p[].made = 0
    p[].drops = 0
    print(name, got, "(expect", want, ")")
    return got == want


def main():
    var counts = Counts()
    var p = Pointer(to=counts).unsafe_origin_cast[MutUntrackedOrigin]()
    var right = True
    right = check("continue outer:", p, continue_outer(p, 0), continue_outer(p, 1), continue_outer(p, 2), continue_outer(p, 3), "206 206 206 306 made 36 drops 36") and right
    right = check("break outer:", p, break_outer(p, 0), break_outer(p, 1), break_outer(p, 2), break_outer(p, 3), "2 104 206 306 made 27 drops 27") and right
    right = check("inner break:", p, break_inner_then_else_skipped(p, 0), break_inner_then_else_skipped(p, 1), break_inner_then_else_skipped(p, 2), break_inner_then_else_skipped(p, 3), "104 104 104 6 made 12 drops 12") and right
    right = check("three levels:", p, three_levels(p, 0), three_levels(p, 1), three_levels(p, 5), three_levels(p, 6), "228 228 24 148 made 21 drops 21") and right
    right = check("else in else:", p, else_in_else(p, 0), else_in_else(p, 1), else_in_else(p, 2), else_in_else(p, 3), "22 144 266 366 made 9 drops 9") and right
    right = check("run-time between:", p, runtime_loop_between(p, 0), runtime_loop_between(p, 1), runtime_loop_between(p, 2), runtime_loop_between(p, 3), "204 208 208 208 made 8 drops 8") and right
    # A `finally` clause runs where a jump leaves its `try`; a jump written
    # in the clause belongs to the loop around the `try` wherever that is.
    var f1 = String(finally_breaks(0), " ", finally_breaks(1), " ", finally_breaks(2), " ", finally_breaks(3))
    var f2 = String(finally_at_a_return(0), " ", finally_at_a_return(1))
    var f3 = String(finally_continues(0), " ", finally_continues(1), " ", finally_continues(2), " ", finally_continues(3))
    var d1 = String(else_always_leaves(1), " ", else_always_returns(1))
    print("finally breaks:", f1, "(expect 204 214 214 214 )")
    print("finally at a return:", f2, "(expect 102 101 )")
    print("finally continues:", f3, "(expect 326 204 316 326 )")
    print("nothing after the loop:", d1, "(expect 9 9 )")
    right = right and f1 == "204 214 214 214" and f2 == "102 101" and f3 == "326 204 316 326" and d1 == "9 9"
    _ = counts.made
    if right:
        print("jumps of an outer comptime for from an inner one's else -> OK")
    else:
        print("jumps of an outer comptime for from an inner one's else -> BROKEN")
