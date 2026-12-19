# A loop left by `break` whose body stores a field, moves it out and then
# runs a `for` nested in a `for`; the field is stored again after the
# loop. The program is valid: the field is set again on every way from the
# move to any use. Mojo 1.2.0 refuses it:
#   error: value 's.a' cannot be consumed, because 's' is used later
# Expected: it builds and prints `f 9` (as it does without the nested loops).


struct S(Movable):
    var a: String
    var b: String

    def __init__(out self):
        self.a = String("a")
        self.b = String("b")


@no_inline
def use(x: Int):
    pass


@no_inline
def f(m: Int) -> Int:
    var s = S()
    var n = 0
    var u = -1
    while True:
        u += 1
        s.a = String("x")
        var t = s.a^
        n += t.byte_length()
        for i in range(2):
            for x in range(3):
                use(x + i)
        if u >= m + 1:
            break
    s.a = String("zzz")
    return n + s.a.byte_length() + s.b.byte_length()


def main():
    print("f", f(3))
