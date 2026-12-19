# Probe 41: a loop with no way out that stores a field of a value on every
# pass (this project's toolchain before its patch 0069: the value a store
# replaced was never destroyed, one a pass; found 2026-11-30 in a review of
# patch 0067).
# LEVELS: -O0 -O3
#
# The lifetime check scans a loop's body until what the body needs on entry
# is what was assumed at its continue point. For a loop that has no `break`
# and no `return` (a server's loop) it stopped sooner, on any assumption
# that covered the body's need. A field that the assumption kept at the
# continue point, and the body's entry had done with, was then destroyed by
# neither. As released with 0.0.5 this toolchain lost a value a pass in
# shapes A and C; with patch 0067 and not 0069, in A to F. The search now
# ends only on a set the body gives back unchanged.
#
# Each loop reports after 100 passes and goes on to the next one by a call
# that never returns; the last leaves the process. Of what a loop made, one
# value is alive when it reports: the field its body does not store.

from std.ffi import external_call
from std.memory import OwnedPointer


struct Counts(ImplicitlyCopyable):
    var made: Int
    var drops: Int

    def __init__(out self):
        self.made = 0
        self.drops = 0


comptime CountsPtr = Pointer[Counts, MutUntrackedOrigin]


struct K(Movable):
    var counts: CountsPtr

    @no_inline
    def __init__(out self, counts: CountsPtr):
        self.counts = counts
        self.counts[].made += 1

    @no_inline
    def __deinit__(deinit self):
        self.counts[].drops += 1

    @no_inline
    def one(self) -> Int:
        return 1


struct S(Movable):
    var a: K
    var b: K

    def __init__(out self, p: CountsPtr):
        self.a = K(p)
        self.b = K(p)

    # E: a method that never returns.
    @no_inline
    def run(mut self, p: CountsPtr, base: Counts):
        var u = 0
        var acc = 0
        while True:
            if u == 100:
                report("E, in a method:", p, base, 102, 1)
                shape_f(p)
            self.a = K(p)
            acc += self.a.one()
            for x in range(2):
                use(x)
            u += 1


@no_inline
def use(x: Int):
    pass


@no_inline
def maybe_raise(x: Int) raises -> Int:
    if x % 3 == 0:
        raise Error("every third")
    return x


@no_inline
def report(name: StaticString, p: CountsPtr, base: Counts, want_made: Int, want_alive: Int):
    """What the loop has made, and how much of it is alive."""
    var made = p[].made - base.made
    var alive = made - (p[].drops - base.drops)
    var right = made == want_made and alive == want_alive
    print(name, "made", made, "alive", alive, "(expect", want_made, want_alive, ") ->", "OK" if right else "BROKEN")


@no_inline
def now(p: CountsPtr) -> Counts:
    return p[]


# A: the store and a read.
@no_inline
def shape_a(p: CountsPtr):
    var base = now(p)
    var s = S(p)
    var u = 0
    while True:
        if u == 100:
            report("A, store and a read:", p, base, 102, 1)
            shape_b(p)
        s.a = K(p)
        use(s.a.one())
        u += 1


# B: the store, then a nested loop.
@no_inline
def shape_b(p: CountsPtr):
    var base = now(p)
    var s = S(p)
    var u = 0
    while True:
        if u == 100:
            report("B, store then a loop:", p, base, 102, 1)
            shape_c(p)
        s.a = K(p)
        use(s.a.one())
        for x in range(2):
            use(x)
        u += 1


# C: a nested loop, then the store.
@no_inline
def shape_c(p: CountsPtr):
    var base = now(p)
    var s = S(p)
    var u = 0
    while True:
        if u == 100:
            report("C, a loop then the store:", p, base, 102, 1)
            shape_d(p)
        for x in range(2):
            use(x)
        s.a = K(p)
        use(s.a.one())
        u += 1


# D: the store, a read, a nested loop, a read again.
@no_inline
def shape_d(p: CountsPtr):
    var base = now(p)
    var s = S(p)
    var u = 0
    var acc = 0
    while True:
        if u == 100:
            report("D, read around a loop:", p, base, 102, 1)
            shape_e(p)
        s.a = K(p)
        acc += s.a.one()
        for x in range(2):
            use(x)
        acc += s.a.one()
        u += 1


@no_inline
def shape_e(p: CountsPtr):
    var base = now(p)
    var s = S(p)
    s.run(p, base)


# F: the store, a call whose raise is caught in the loop, a nested loop.
@no_inline
def shape_f(p: CountsPtr):
    var base = now(p)
    var s = S(p)
    var u = 0
    var acc = 0
    while True:
        if u == 100:
            report("F, a caught raise:", p, base, 102, 1)
            shape_g(p)
        s.a = K(p)
        use(s.a.one())
        try:
            acc += maybe_raise(u)
        except e:
            acc += 1
        for x in range(2):
            use(x)
        u += 1


# G: the whole value assigned, then a nested loop.
@no_inline
def shape_g(p: CountsPtr):
    var base = now(p)
    var s = S(p)
    use(s.a.one())
    var u = 0
    while True:
        if u == 100:
            report("G, the whole value:", p, base, 202, 0)
            shape_h(p)
        s = S(p)
        use(s.a.one())
        for x in range(2):
            use(x)
        u += 1


# H: a value of the pass, then a nested loop.
@no_inline
def shape_h(p: CountsPtr):
    var base = now(p)
    var u = 0
    while True:
        if u == 100:
            report("H, a value of the pass:", p, base, 100, 0)
            external_call["exit", NoneType](Int32(0))
        var k = K(p)
        for x in range(2):
            use(x)
        use(k.one())
        u += 1


def main():
    var owner = OwnedPointer(Counts())
    var p = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    shape_a(p)
    _ = owner^
