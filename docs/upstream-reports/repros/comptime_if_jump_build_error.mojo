# In a method of a parametric struct: a `finally` clause that holds two
# `comptime if ...: continue` in a row, in the `else` clause of a
# `comptime for`. Mojo 1.2.0 fails to build this file at -O0 in about one
# build in three, each build started with an empty cache: "'kgen.param.apply'
# op cannot reference generator with input parameters from within a concrete
# 'kgen.func'". The builds that succeed print the right answer.
# Expected: every build succeeds and prints `112`.


struct S[n: Int]:
    var base: Int

    def __init__(out self, base: Int):
        self.base = base

    @no_inline
    def run(self, m: Int) -> Int:
        var h = self.base
        var x = 1
        var w = 0
        while w < m % 3:
            if m % 2 == 1:
                comptime for i in range(Self.n):
                    comptime for j in range(3):
                        if m % 2 == 0:
                            return h + 4
            w += 1
        else:
            comptime for i in range(Self.n):
                comptime for j in range(Self.n):
                    if (m + j) % 2 == 0:
                        var q = 10
                    try:
                        continue
                    finally:
                        break
                else:
                    try:
                        x = (x * 3 + i) % 1009
                    finally:
                        comptime if i == 0:
                            continue
                        comptime if i == 2:
                            continue
        return h + x


def main():
    var t = 0
    for m in range(7):
        t += S[2](7).run(m) + S[0](7).run(m)
    print(t)
