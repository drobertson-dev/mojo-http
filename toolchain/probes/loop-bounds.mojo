"""Counted loops with every kind of exit test (`<`, `<=`, `>`, `>=`, the bound
on either side, the test as the loop's condition or as its `break`), against
the closed form: the number of passes, the sum of the counter over them, and
the counter after the loop."""

struct Run(ImplicitlyCopyable):
    """What a loop did: its passes, the sum of its counter, the counter after it."""

    var passes: Int
    var total: Int
    var last: Int

    def __init__(out self, passes: Int, total: Int, last: Int):
        self.passes = passes
        self.total = total
        self.last = last


def expected(a: Int, passes: Int, step: Int) -> Run:
    """`passes` passes from `a` by `step` (which may be negative)."""
    return Run(passes, passes * a + step * (passes * (passes - 1) // 2), a + passes * step)


def up_passes(a: Int, b: Int, s: Int, inclusive: Bool) -> Int:
    """Passes of a counter from `a` up by `s` while below `b` (or not above)."""
    var span = b - a + (1 if inclusive else 0)
    if span <= 0:
        return 0
    return (span + s - 1) // s


@no_inline
def up_le(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while i <= b:
        t += i
        n += 1
        i += s
    return Run(n, t, i)


@no_inline
def up_bound_ge(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while b >= i:
        t += i
        n += 1
        i += s
    return Run(n, t, i)


@no_inline
def up_break_ge(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while True:
        if i >= b:
            break
        t += i
        n += 1
        i += s
    return Run(n, t, i)


@no_inline
def up_break_bound_le(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while True:
        if b <= i:
            break
        t += i
        n += 1
        i += s
    return Run(n, t, i)


@no_inline
def up_lt(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while i < b:
        t += i
        n += 1
        i += s
    return Run(n, t, i)


@no_inline
def up_break_gt(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while True:
        if i > b:
            break
        t += i
        n += 1
        i += s
    return Run(n, t, i)


@no_inline
def down_ge(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while i >= b:
        t += i
        n += 1
        i -= s
    return Run(n, t, i)


@no_inline
def down_bound_le(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while b <= i:
        t += i
        n += 1
        i -= s
    return Run(n, t, i)


@no_inline
def down_break_le(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while True:
        if i <= b:
            break
        t += i
        n += 1
        i -= s
    return Run(n, t, i)


@no_inline
def down_gt(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while i > b:
        t += i
        n += 1
        i -= s
    return Run(n, t, i)


@no_inline
def down_break_lt(a: Int, b: Int, s: Int) -> Run:
    var i = a
    var n = 0
    var t = 0
    while True:
        if i < b:
            break
        t += i
        n += 1
        i -= s
    return Run(n, t, i)


@no_inline
def sum_last_bytes(xs: List[Int], count: Int) -> Int:
    """The usual countdown over indices: `while i >= 0`."""
    var i = len(xs) - 1
    var stop = len(xs) - count
    var t = 0
    while i >= stop:
        t += xs[i]
        i -= 1
    return t


def same(got: Run, want: Run) -> Bool:
    return got.passes == want.passes and got.total == want.total and got.last == want.last


def main() raises:
    var bad = 0
    var runs = 0
    var steps: List[Int] = [1, 2, 3, 5]
    for a in range(-3, 4):
        for b in range(-4, 7):
            for s in steps:
                var inclusive_up = expected(a, up_passes(a, b, s, True), s)
                var exclusive_up = expected(a, up_passes(a, b, s, False), s)
                # Counting down from a to b is counting up from -a to -b.
                var inclusive_down = expected(a, up_passes(-a, -b, s, True), -s)
                var exclusive_down = expected(a, up_passes(-a, -b, s, False), -s)
                runs += 11
                if not same(up_le(a, b, s), inclusive_up):
                    bad += 1
                    print("up_le", a, b, s)
                if not same(up_bound_ge(a, b, s), inclusive_up):
                    bad += 1
                    print("up_bound_ge", a, b, s)
                if not same(up_break_gt(a, b, s), inclusive_up):
                    bad += 1
                    print("up_break_gt", a, b, s)
                if not same(up_break_ge(a, b, s), exclusive_up):
                    bad += 1
                    print("up_break_ge", a, b, s)
                if not same(up_break_bound_le(a, b, s), exclusive_up):
                    bad += 1
                    print("up_break_bound_le", a, b, s)
                if not same(up_lt(a, b, s), exclusive_up):
                    bad += 1
                    print("up_lt", a, b, s)
                if not same(down_ge(a, b, s), inclusive_down):
                    bad += 1
                    print("down_ge", a, b, s)
                if not same(down_bound_le(a, b, s), inclusive_down):
                    bad += 1
                    print("down_bound_le", a, b, s)
                if not same(down_break_lt(a, b, s), inclusive_down):
                    bad += 1
                    print("down_break_lt", a, b, s)
                if not same(down_break_le(a, b, s), exclusive_down):
                    bad += 1
                    print("down_break_le", a, b, s)
                if not same(down_gt(a, b, s), exclusive_down):
                    bad += 1
                    print("down_gt", a, b, s)
    var xs: List[Int] = [5, 1, 4, 2, 8, 9]
    runs += 3
    if sum_last_bytes(xs, 0) != 0 or sum_last_bytes(xs, 2) != 17 or sum_last_bytes(xs, 6) != 29:
        bad += 1
        print("sum_last_bytes")
    if bad != 0:
        raise Error("loop bounds: a loop differs from its closed form")
    print("PASS loop bounds:", runs, "runs of every exit test match the closed form")
