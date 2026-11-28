# Probe 26: the `else` clause of a `for` over a range.
#
# Synchronous code, no unsafe code, default optimization. A `for ... else`
# runs its `else` clause once, when the iterator ends, and not after a
# `break`. Mojo 1.2.0 turns a `for` over `range(n)` or `range(0, n)` into a
# counted loop, and what the clause does goes with the change: a call or an
# append in it never runs, with no diagnostic (upstream report 11; the
# `raise-for-loops` pass, which rewrites the loop's StopIteration handler and
# erases what stands in it). A value the clause only assigns survives; so
# does the clause over `range(a, b)` with a start that isn't 0, over a list,
# and of a `while`. A flag set where the loop breaks and tested after the
# loop is right everywhere. The toolchain's patch 0035 fixes it.


@no_inline
def total_of(n: Int, mut ended: List[Int]) -> Int:
    var total = 0
    for i in range(n):
        total += i
    else:
        ended.append(total)
    return total


@no_inline
def total_from_zero(n: Int, mut ended: List[Int]) -> Int:
    var total = 0
    for i in range(0, n):
        total += i
    else:
        ended.append(total)
    return total


@no_inline
def search(xs: List[Int], target: Int, mut missed: List[Int]) -> Int:
    var at = -1
    for i in range(len(xs)):
        if xs[i] == target:
            at = i
            break
    else:
        missed.append(target)
    return at


@no_inline
def search_with_flag(xs: List[Int], target: Int, mut missed: List[Int]) -> Int:
    var at = -1
    var found = False
    for i in range(len(xs)):
        if xs[i] == target:
            at = i
            found = True
            break
    if not found:
        missed.append(target)
    return at


@no_inline
def total_of_list(xs: List[Int], mut ended: List[Int]) -> Int:
    var total = 0
    for x in xs:
        total += x
    else:
        ended.append(total)
    return total


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    var xs: List[Int] = [3, 1, 4]
    var ended = List[Int]()
    _ = total_of(4, ended)
    check("A range(n), the clause ran          :", len(ended), 1)
    var from_zero = List[Int]()
    _ = total_from_zero(4, from_zero)
    check("B range(0, n), the clause ran       :", len(from_zero), 1)
    var missed = List[Int]()
    _ = search(xs, 9, missed)
    check("C a search that misses, clause ran  :", len(missed), 1)
    var hit = List[Int]()
    _ = search(xs, 1, hit)
    check("C a search that finds (control)     :", len(hit), 0)
    var flagged = List[Int]()
    _ = search_with_flag(xs, 9, flagged)
    check("D a flag and an `if` (control)      :", len(flagged), 1)
    var listed = List[Int]()
    _ = total_of_list(xs, listed)
    check("E over a list (control)             :", len(listed), 1)
