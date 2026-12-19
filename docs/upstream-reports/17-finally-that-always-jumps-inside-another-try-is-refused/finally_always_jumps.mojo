# A `finally` clause that always ends in a jump, in a `try` that stands
# inside another `try`.
#
# Mojo 1.2.0 and the nightly 1.3.0.dev2026113005 refuse the program:
#   error: use of uninitialized value 'tr'
# (at the statement in the outer `except` clause, and in the outer
# `finally` clause, with `(expression temporary)` and `__error__` at the
# outer `try`).
#
# Expected, and what Python prints for the same code:
#   except outside: 2 2 2 3
#   finally outside: 23 23 23 24
# The inner `finally: continue` takes the place of every way out of its
# `try`, the raise included, so the outer `try` has nothing to catch.


def total(tr: List[Int]) -> Int:
    var t = 0
    for x in tr:
        t += x
    return t


def except_outside(m: Int, mut tr: List[Int]) raises -> Int:
    for i in range(3):
        try:
            try:
                if m == i:
                    raise Error("x")
                tr.append(1)
            finally:
                continue
        except e:
            tr.append(50)
    return total(tr)


def finally_outside(m: Int, mut tr: List[Int]) raises -> Int:
    for i in range(3):
        try:
            try:
                if m == i:
                    raise Error("x")
                tr.append(1)
            finally:
                continue
        finally:
            tr.append(7)
    return total(tr)


def main() raises:
    var a = List[Int]()
    var b = List[Int]()
    for m in range(4):
        var tr = List[Int]()
        a.append(except_outside(m, tr))
        var tr2 = List[Int]()
        b.append(finally_outside(m, tr2))
    print("except outside:", a[0], a[1], a[2], a[3])
    print("finally outside:", b[0], b[1], b[2], b[3])
