# A `continue` or `break` of an outer `comptime for`, written in the `else`
# clause of an inner `comptime for`. The jump belongs to the outer loop (as
# in Python, and as Mojo does for run-time loops); Mojo 1.2.0 does nothing
# at it, and every line below reads 306.
#
# Expected:
#   continue outer: 206 206 206 306
#   break outer:    2 104 206 306
#   finally at a return: 102 101     (1.2.0: 102 1212)


@no_inline
def continue_outer(m: Int) -> Int:
    var r = 0
    comptime for i in range(3):
        comptime for j in range(2):
            r += 1
        else:
            if m == i:
                continue  # the next `i`: skips the `r += 100` below
        r += 100
    return r


@no_inline
def break_outer(m: Int) -> Int:
    var r = 0
    comptime for i in range(3):
        comptime for j in range(2):
            r += 1
        else:
            if m == i:
                break  # leaves the `i` loop
        r += 100
    return r


@no_inline
def finally_at_a_return(m: Int) -> Int:
    # The `finally` clause runs at the `return` in the inner loop; its
    # `break` belongs to the `i` loop.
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


def main():
    print("continue outer:", continue_outer(0), continue_outer(1), continue_outer(2), continue_outer(3))
    print("break outer:   ", break_outer(0), break_outer(1), break_outer(2), break_outer(3))
    print("finally at a return:", finally_at_a_return(0), finally_at_a_return(1))
