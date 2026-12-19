# Report 30: a `while` loop's `else` clause stores a variable of the loop
# around it; what was stored is read after both loops.
# Expected: seen 3 expect 3 -> OK


@no_inline
def opaque(x: Int) -> Int:
    return x


@no_inline
def last_pass_seen(m: Int) -> Int:
    """The outer loop makes two passes, with `i` at 0 and at 3. In each the
    inner loop makes no pass when `m` is 0, so its `else` notes `i`."""
    var i = 0
    var j = 0
    var seen = 1
    while 3 >= i:
        while j < m:
            j += 1
        else:
            seen = i
        i += 3
    return seen


def main():
    var seen = last_pass_seen(opaque(0))
    print("seen", seen, "expect 3 ->", "OK" if seen == 3 else "BROKEN")
