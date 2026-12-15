# Report 21: a `continue` or a `break` of a `comptime for`, written in the
# `else` clause of a run-time loop of its body.
# Expected: 22 22 22 33, then 0 11 22 33.


@no_inline
def continue_from_else(m: Int) -> Int:
    var r = 0
    comptime for i in range(3):
        var u = 0
        while u < 2:
            u += 1
        else:
            if m == i:
                continue
        r += 11
    return r


@no_inline
def break_from_else(m: Int) -> Int:
    var r = 0
    comptime for i in range(3):
        var u = 0
        while u < 2:
            u += 1
        else:
            if m == i:
                break
        r += 11
    return r


def main():
    print(
        continue_from_else(0),
        continue_from_else(1),
        continue_from_else(2),
        continue_from_else(3),
    )
    print(
        break_from_else(0),
        break_from_else(1),
        break_from_else(2),
        break_from_else(3),
    )
