# A loop whose body stores one field of a value after a nested `for`, with
# the same field stored again after the loop. Mojo 1.2.0 never finishes
# compiling this file (stop it by hand); a compiler built with assertions
# stops on "Loop should converge in a couple iterations" in
# CheckLifetimes.cpp. Expected: it builds and prints `f 1`.


struct S:
    var a: Int
    var b: Int

    def __init__(out self, a: Int, b: Int):
        self.a = a
        self.b = b


@no_inline
def use(x: Int):
    print("u", x)


@no_inline
def f(n: Int, m: Int) -> Int:
    var s = S(7, n)
    var u = 0
    while u < m:
        for x in range(3):
            use(x)
        s.a = u  # one field stored, after a nested `for`
        u += 1
    s.a = 5  # the same field stored again after the loop
    return s.b


def main():
    print("f", f(1, 2))
