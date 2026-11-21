# Report 11, sixth symptom: each line should end in OK. Mojo 1.2.0 prints
# BROKEN for A and B (the `else` clause of a `for` over a range never runs).
#
#   mojo run for_else_over_range.mojo
@no_inline
def total_of(n: Int, mut ended: List[Int]) -> Int:
    var total = 0
    for i in range(n):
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


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    var xs: List[Int] = [3, 1, 4]
    var ended = List[Int]()
    _ = total_of(4, ended)
    check("A the range ended, the clause ran  :", len(ended), 1)
    var missed = List[Int]()
    _ = search(xs, 9, missed)
    check("B the search missed, the clause ran:", len(missed), 1)
    var hit = List[Int]()
    _ = search(xs, 1, hit)
    check("C the search found (control)       :", len(hit), 0)
