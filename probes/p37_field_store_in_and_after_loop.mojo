# Probe 37: a field stored in a loop after a nested loop, and again after
# the loop (Modular's Mojo 1.2.0 and its nightly of 2026-11-30: the compiler
# never finishes; this project's toolchain before its patch 0063: an
# assertion in the lifetime check, "Loop should converge in a couple
# iterations". Found 2026-11-29 with generated programs).
# STOCK: no finish
# LEVELS: -O0 -O1 -O3
#
# The lifetime check scans a loop's body again and again until what the body
# needs on entry is what was assumed at its `continue`. The first scan runs
# before the continue point is known: a loop nested in the body then says
# that nothing is needed at its own entry, the meet of that with the loop's
# exit (which needs the rest of the value, the field is stored again there)
# asks for the whole value, and every later scan finds the field taken out
# again by the body's own store. The two sets then never agree, and the
# search only ever added: it had no way down.
#
# Shapes A, B, C, D, E, G and I did not build. F (left by `return`) and H (a
# `break` between the nested loop and the store) always did: they are here
# to show their answers are the same.
#
# J has no nested loop: one field is stored and moved out, then the other is
# stored. Modular's 1.2.0 builds it; this project's toolchain, as released
# with 0.0.5, refused it ("value 's.a' cannot be consumed, because it is used
# later"). A scan made only to measure a loop, with sets that are not the
# loop's own yet, reported what it took for a use after a move. Only the
# scan that inserts the destructors reports that now (patch 0063).
#
# K and L move the field out and then run a loop nested in a loop. Modular's
# 1.2.0 never finishes compiling K and refuses L ("cannot be consumed,
# because 's' is used later"): a loop scanned before the loop around it has
# a continue point said that nothing was needed at its own entry, and the
# meet of that with a loop exit that needs part of the value asked for all
# of it, at the move. Such a loop now says nothing yet (patch 0067).
#
# Each K made must be destroyed once, and none read after it is destroyed.

from std.memory import OwnedPointer


struct Counts:
    var made: Int
    var drops: Int
    var live_sum: Int
    var bad: Int        # a K destroyed twice, or read after it was destroyed
    var alive: List[Bool]
    def __init__(out self):
        self.made = 0
        self.drops = 0
        self.live_sum = 0
        self.bad = 0
        self.alive = List[Bool](length=64, fill=False)

comptime CountPtr = Pointer[Counts, MutUntrackedOrigin]

struct K(Movable):
    var id: Int
    var serial: Int
    var c: CountPtr
    def __init__(out self, id: Int, c: CountPtr):
        self.id = id
        self.c = c
        self.serial = c[].made
        c[].alive[self.serial] = True
        c[].made += 1
        c[].live_sum += id
    @no_inline
    def __deinit__(deinit self):
        if not self.c[].alive[self.serial]:
            self.c[].bad += 1
        self.c[].alive[self.serial] = False
        self.c[].drops += 1
        self.c[].live_sum -= self.id

struct S(Movable):
    var a: K
    var b: K
    def __init__(out self, c: CountPtr):
        self.a = K(1000, c)
        self.b = K(2000, c)

@no_inline
def use(x: Int):
    pass

@no_inline
def peek(k: K) -> Int:
    if not k.c[].alive[k.serial]:
        k.c[].bad += 1
    return k.id

# A: while + inner for + store, store after.
@no_inline
def shape_a(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var u = 0
    while u < m:
        for x in range(3):
            use(x)
        s.a = K(u, c)
        use(peek(s.a))
        u += 1
    s.a = K(500, c)
    return peek(s.b) + peek(s.a)

# B: for + inner for + store, store after.
@no_inline
def shape_b(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    for u in range(m):
        for x in range(2):
            use(x)
        s.a = K(u, c)
        use(peek(s.a))
    s.a = K(500, c)
    return peek(s.b) + peek(s.a)

# C: the second store in the loop's else clause.
@no_inline
def shape_c(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var u = 0
    while u < m:
        for x in range(2):
            use(x)
        s.a = K(u, c)
        use(peek(s.a))
        u += 1
    else:
        s.a = K(500, c)
    return peek(s.b) + peek(s.a)

# D: a mut argument.
@no_inline
def shape_d_in(mut s: S, m: Int, c: CountPtr):
    var u = 0
    while u < m:
        for x in range(2):
            use(x)
        s.a = K(u, c)
        use(peek(s.a))
        u += 1
    s.a = K(500, c)

@no_inline
def shape_d(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    shape_d_in(s, m, c)
    return peek(s.b) + peek(s.a)

# E: the body reads the field it stored, and reads the other one.
@no_inline
def shape_e(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var u = 0
    var t = 0
    while u < m:
        for x in range(2):
            use(x)
        s.a = K(u, c)
        use(peek(s.a))
        t += peek(s.a) + peek(s.b)
        u += 1
    s.a = K(500, c)
    return peek(s.b) + peek(s.a) + t

# F: an endless loop left by return; store in the body after a nested for.
@no_inline
def shape_f(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var u = 0
    while True:
        for x in range(2):
            use(x)
        s.a = K(u, c)
        use(peek(s.a))
        if u >= m:
            return peek(s.b) + peek(s.a)
        u += 1

# G: two levels of nesting, stores at both levels and after.
@no_inline
def shape_g(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var u = 0
    while u < m:
        var v = 0
        while v < 2:
            for x in range(2):
                use(x)
            s.b = K(10 + v, c)
            use(peek(s.b))
            v += 1
        s.a = K(u, c)
        use(peek(s.a))
        s.b = K(2000, c)
        use(peek(s.b))
        u += 1
    s.a = K(500, c)
    return peek(s.b) + peek(s.a)

# H: a break out of the loop between the nested for and the store.
@no_inline
def shape_h(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var u = 0
    while True:
        for x in range(2):
            use(x)
        if u >= m:
            break
        s.a = K(u, c)
        use(peek(s.a))
        u += 1
    s.a = K(500, c)
    return peek(s.b) + peek(s.a)

# I: the field stored in the body is moved out there, and stored again
# after the loop.
@no_inline
def shape_i(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var acc = 0
    var u = 0
    while u < m:
        for x in range(2):
            use(x)
        s.a = K(u, c)
        var t = s.a^
        acc += peek(t)
        u += 1
    s.a = K(500, c)
    return acc + peek(s.b) + peek(s.a)

# J: no nested loop: one field stored and moved out, then the other stored.
@no_inline
def shape_j(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var acc = 0
    var u = 0
    while u < m:
        s.a = K(u, c)
        var t = s.a^
        acc += peek(t)
        s.b = K(2000, c)
        u += 1
    s.a = K(500, c)
    return acc + peek(s.b) + peek(s.a)

# K: the field is moved out, and a loop nested in a loop follows.
@no_inline
def shape_k(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var acc = 0
    var u = 0
    while u < m:
        for x in range(2):
            use(x)
        s.a = K(u, c)
        var t = s.a^
        acc += peek(t)
        for v in range(2):
            for y in range(2):
                use(v + y)
        u += 1
    s.a = K(500, c)
    return acc + peek(s.b) + peek(s.a)

# L: the same, in a loop that is left by `break`.
@no_inline
def shape_l(m: Int, c: CountPtr) -> Int:
    var s = S(c)
    var acc = 0
    var u = -1
    while True:
        u += 1
        s.a = K(u, c)
        var t = s.a^
        acc += peek(t)
        for v in range(2):
            for y in range(2):
                use(v + y)
        if u + 1 >= m:
            break
    s.a = K(500, c)
    return acc + peek(s.b) + peek(s.a)

def report(name: StaticString, m: Int, got: Int, want: Int, p: CountPtr):
    var ok = got == want and p[].made == p[].drops and p[].live_sum == 0 and p[].bad == 0
    print(name, m, "got", got, "made", p[].made, "drops", p[].drops, "bad", p[].bad, "->", "OK" if ok else "BROKEN")
    p[].made = 0
    p[].drops = 0
    p[].live_sum = 0
    p[].bad = 0

def main():
    var owner = OwnedPointer(Counts())
    var p = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    for m in range(4):
        report("A", m, shape_a(m, p), 2500, p)
        report("B", m, shape_b(m, p), 2500, p)
        report("C", m, shape_c(m, p), 2500, p)
        report("D", m, shape_d(m, p), 2500, p)
        var t = 0
        for u in range(m):
            t += u + 2000
        report("E", m, shape_e(m, p), 2500 + t, p)
        report("F", m, shape_f(m, p), 2000 + m, p)
        report("G", m, shape_g(m, p), 2500, p)
        report("H", m, shape_h(m, p), 2500, p)
        report("I", m, shape_i(m, p), 2500 + (m * (m - 1)) // 2, p)
        report("J", m, shape_j(m, p), 2500 + (m * (m - 1)) // 2, p)
        report("K", m, shape_k(m, p), 2500 + (m * (m - 1)) // 2, p)
        var passes = m if m > 0 else 1
        report("L", m, shape_l(m, p), 2500 + (passes * (passes - 1)) // 2, p)
    _ = owner^
