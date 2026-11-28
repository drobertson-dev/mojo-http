# Probe 23: what a loop runs before its exit test, on the pass that leaves.
#
# Synchronous code, no unsafe code, default optimization. Each loop is
# `while True:` with an effect first, then one exit test on a counter (`<` or
# `>` against a value that doesn't change in the loop), then the count. The
# effect should run once more than the body after the test: it also runs on
# the pass that leaves. Mojo 1.2.0 turns such a loop into a counted loop that
# tests first, so the effect runs one time fewer, with no diagnostic
# (upstream report 11; the `raise-for-loops` pass). A `>=` or `<=` test, a
# second `break`, or a `return` in the loop keeps it right. The toolchain's
# patch 0035 fixes it.


@no_inline
def retry(limit: Int, mut sent: List[Int]) -> Int:
    var attempts = 0
    while True:
        sent.append(attempts)
        if attempts > limit:
            break
        attempts += 1
    return attempts


@no_inline
def scan(n: Int, mut seen: List[Int]):
    var i = 0
    while True:
        seen.append(i)
        if i < n:
            pass
        else:
            break
        i += 1


@no_inline
def retry_at_least(limit: Int, mut sent: List[Int]) -> Int:
    var attempts = 0
    while True:
        sent.append(attempts)
        if attempts >= limit:
            break
        attempts += 1
    return attempts


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    var sent = List[Int]()
    var attempts = retry(3, sent)
    check("A `if n > limit: break`, sends    :", len(sent), 5)
    check("A the count after the loop        :", attempts, 4)
    var seen = List[Int]()
    scan(3, seen)
    check("B `if i < n: pass else: break`    :", len(seen), 4)
    var again = List[Int]()
    _ = retry_at_least(3, again)
    check("C `if n >= limit: break` (control):", len(again), 4)
