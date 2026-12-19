# Probe 42: a `finally` clause that always ends in a jump, in a `try` that
# stands inside another `try` (Modular's Mojo 1.2.0 and its nightly of
# 2026-11-30 refuse the program: "use of uninitialized value").
# STOCK: no build
# LEVELS: -O0 -O3
#
# A `finally` clause is copied to every jump that leaves its `try`. One that
# always ends in a `continue`, a `break` or a `return` takes the place of
# each of those jumps: a raise in the body never leaves the `try`, and a
# `break` there never breaks. The `try` around it was told all the same
# that its body raises, kept its `except` clause (or the error path of its
# own `finally`) with no way in, and the lifetime check refused every value
# used there as one nothing had set. What the body, the `except` clause and
# the `else` clause do now reaches the code around the `try` only where the
# `finally` clause falls through (patch 0074).
#
# Each line is a function's answer beside what the same code gives in
# Python; `counted` also says how many values were made and destroyed.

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
    def peek(self) -> Int:
        return 2


@no_inline
def total(tr: List[Int]) -> Int:
    var t = 0
    for x in tr:
        t += x
    return t


@no_inline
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


@no_inline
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


@no_inline
def both_outside(m: Int) raises -> Int:
    var h = 7
    for u in range(2):
        try:
            try:
                if m == u:
                    raise Error("x")
            finally:
                continue
        except e:
            h += 1
        finally:
            h += 10
    return h


@no_inline
def break_in_finally(m: Int, mut tr: List[Int]) raises -> Int:
    for i in range(3):
        try:
            try:
                if m == i:
                    raise Error("x")
                tr.append(1)
            finally:
                break
        except e:
            tr.append(50)
    tr.append(1000)
    return total(tr)


@no_inline
def return_in_finally(m: Int, mut tr: List[Int]) raises -> Int:
    for i in range(3):
        try:
            try:
                if m == i:
                    raise Error("x")
                tr.append(1)
            finally:
                return 500 + total(tr)
        except e:
            tr.append(50)
    return total(tr)


@no_inline
def jump_on_one_pass(m: Int, k: Int, mut tr: List[Int]) raises -> Int:
    for i in range(3):
        try:
            try:
                if m == i:
                    raise Error("x")
                tr.append(1)
            finally:
                if k == i:
                    continue
                tr.append(3)
        except e:
            tr.append(50)
    return total(tr)


@no_inline
def break_never_breaks(mut tr: List[Int]) -> Int:
    for i in range(3):
        try:
            tr.append(1)
            break
        finally:
            continue
    else:
        tr.append(100)
    return total(tr)


@no_inline
def counted(p: CountsPtr, m: Int) raises -> Int:
    var sum = 0
    for i in range(3):
        var c = Counted(p)
        try:
            try:
                if m == i:
                    raise Error("x")
                sum += c.peek()
            finally:
                continue
        except e:
            sum += 50 + c.peek()
    return sum


def main() raises:
    var got = List[String]()
    for m in range(4):
        var tr = List[Int]()
        got.append(String("except outside ", m, " ", except_outside(m, tr)))
    for m in range(4):
        var tr = List[Int]()
        got.append(String("finally outside ", m, " ", finally_outside(m, tr)))
    got.append(String("both outside ", both_outside(0), " ", both_outside(5)))
    for m in range(4):
        var tr = List[Int]()
        got.append(String("break in finally ", m, " ", break_in_finally(m, tr)))
    for m in range(4):
        var tr = List[Int]()
        got.append(String("return in finally ", m, " ", return_in_finally(m, tr)))
    for m in range(4):
        for k in range(4):
            var tr = List[Int]()
            got.append(String("jump on one pass ", m, " ", k, " ", jump_on_one_pass(m, k, tr)))
    var tr = List[Int]()
    got.append(String("break never breaks ", break_never_breaks(tr)))
    var counts = Counts()
    var p = Pointer(to=counts).unsafe_origin_cast[MutUntrackedOrigin]()
    for m in range(4):
        p[] = Counts()
        var r = counted(p, m)
        got.append(String("counted ", m, " ", r, " made ", p[].made, " drops ", p[].drops))
    _ = counts^

    var want: List[String] = [
        "except outside 0 2",
        "except outside 1 2",
        "except outside 2 2",
        "except outside 3 3",
        "finally outside 0 23",
        "finally outside 1 23",
        "finally outside 2 23",
        "finally outside 3 24",
        "both outside 27 27",
        "break in finally 0 1000",
        "break in finally 1 1001",
        "break in finally 2 1001",
        "break in finally 3 1001",
        "return in finally 0 500",
        "return in finally 1 501",
        "return in finally 2 501",
        "return in finally 3 501",
        "jump on one pass 0 0 8",
        "jump on one pass 0 1 58",
        "jump on one pass 0 2 58",
        "jump on one pass 0 3 61",
        "jump on one pass 1 0 58",
        "jump on one pass 1 1 8",
        "jump on one pass 1 2 58",
        "jump on one pass 1 3 61",
        "jump on one pass 2 0 58",
        "jump on one pass 2 1 58",
        "jump on one pass 2 2 8",
        "jump on one pass 2 3 61",
        "jump on one pass 3 0 9",
        "jump on one pass 3 1 9",
        "jump on one pass 3 2 9",
        "jump on one pass 3 3 12",
        "break never breaks 103",
        "counted 0 4 made 3 drops 3",
        "counted 1 4 made 3 drops 3",
        "counted 2 4 made 3 drops 3",
        "counted 3 6 made 3 drops 3",
    ]
    var right = len(got) == len(want)
    for i in range(len(got)):
        var expect = want[i] if i < len(want) else String("nothing")
        print(got[i], " (expect ", expect, ")", sep="")
        right = right and got[i] == expect
    if right:
        print("a finally that always jumps, inside another try -> OK")
    else:
        print("a finally that always jumps, inside another try -> BROKEN")
