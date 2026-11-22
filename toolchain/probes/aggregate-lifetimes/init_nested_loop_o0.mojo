# Lab compilers only, at -O0: an initializer frees a pointer that was never
# allocated. `T.__init__` fills `self.info` from a `for` loop with a `while`
# inside it that reads `self.base`, then initializes a later field
# (`self.dec`). Built at -O0 with any of the mojo-native-http lab's Mojo 1.2
# snapshots (mojo12-frozen-4280c28f through tail20-mac2-frozen-c7bf1d7e),
# it aborts with tcmalloc's "Attempt to free invalid pointer"; at the default
# level, -O1, -O2 and -O3 it prints "entries 0 2" and "freed", as does the
# Mojo 1.2.0 release at -O0. Without the later field, without the inner
# `while`, or without the outer `for` it works. Found when mojo-http's HPACK
# tables (mojo_http/h2/hpack.mojo, HpackTables.__init__) crashed both HTTP/2
# test files at -O0 on the lab's 20-patch candidate (C18).
#   MOJO=<lab launcher>; $MOJO build -O0 probes/repros/r02_init_nested_loop_O0.mojo -o build/r02
comptime TABLE = "ab\x00c\x00\x00de\x00"


@always_inline
def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


struct T(Movable):
    var base: Int
    var info: List[Int]
    var dec: List[UInt32]

    def __init__(out self):
        self.base = Int(TABLE.ptr())
        self.info = List[Int](capacity=4)
        var at = 0
        for _ in range(2):
            var name = at
            while _b(self.base + at) != 0:
                at += 1
            at += 1
            self.info.append(name)
        self.dec = List[UInt32](capacity=16)


def main():
    var t = T()
    print("entries", len(t.dec), len(t.info))
    _ = t^
    print("freed")
