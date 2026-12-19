# A loop with no way out (no `break`, no `return`: a server's loop) that
# stores a field of a value on every pass and then reads it. Every value made
# must be destroyed once at most: after 100 passes, 102 values were made and
# one or two are alive (the fields; the last one stored may already have
# ended after its last use). Never fewer than none.
from std.ffi import external_call
from std.memory import OwnedPointer


struct Counts:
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


@no_inline
def use(x: Int):
    pass


@no_inline
def serve(p: CountsPtr):
    var s = S(p)
    var u = 0
    while True:
        if u == 100:
            print("made", p[].made, "alive", p[].made - p[].drops, "(expect made 102, alive 1 or 2)")
            external_call["exit", NoneType](Int32(0))
        s.a = K(p)
        use(s.a.one())
        u += 1


def main():
    # (on the heap: `serve` never returns, so a local would end before it)
    var counts = OwnedPointer(Counts())
    serve(counts.ptr().unsafe_origin_cast[MutUntrackedOrigin]())
    _ = counts^
