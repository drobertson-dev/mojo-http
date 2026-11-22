# Probe 20: a field store after a `mut self` call lands on a dead stack slot.
#
# `count` makes a small register-passable reader, reads a length with a
# mutating method, then narrows the reader with a field store
# (`r.end = r.pos + n`) and walks the entries. With optimization on (the
# default) the walk never runs: Mojo emits `llvm.lifetime.end` for the
# reader's stack slot right after the method's result is written back, and
# the field store and every later read of the slot come after it, so LLVM
# may treat them as undefined. `-O0` is right. Needs the struct to be
# `TrivialRegisterPassable` and the loop's `r.sub(2)` (a `mut self` method
# returning the same type); assigning a whole new reader instead of the
# field store avoids it, and so does a `sub` that only reads a u16 (then
# it is inlined differently).
#
# Found by the http-mojo lab on 2026-10-26 (its HelloRetryRequest check
# compared no extensions at all at -O3); this is its reproducer made
# stdlib-only. Present on Mojo 1.2.0 and on the lab's 20-patch candidate.
# toolchain/checks/lifetime_scan.py lists such accesses in a program's IR (C17).
struct Reader(ImplicitlyCopyable, TrivialRegisterPassable):
    var base: Int
    var pos: Int
    var end: Int
    var ok: Bool

    def __init__(out self, base: Int, pos: Int, end: Int):
        self.base = base
        self.pos = pos
        self.end = end
        self.ok = True

    def byte(self, i: Int) -> Int:
        return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=self.base + i)[])

    def take(mut self, n: Int) -> Int:
        if not self.ok or n < 0 or self.end - self.pos < n:
            self.ok = False
            return -1
        var at = self.pos
        self.pos += n
        return at

    def u8(mut self) -> Int:
        var at = self.take(1)
        return self.byte(at) if at >= 0 else 0

    def u16(mut self) -> Int:
        var at = self.take(2)
        return (self.byte(at) << 8 | self.byte(at + 1)) if at >= 0 else 0

    def sub(mut self, len_bytes: Int) -> Reader:
        var n = self.u8() if len_bytes == 1 else self.u16()
        var at = self.take(n)
        var r = Reader(self.base, at if at >= 0 else self.pos, at + n if at >= 0 else self.pos)
        r.ok = self.ok
        return r


@no_inline
def count(msg: Int) -> Int:
    """Bytes of the entries after a 2-byte length at offset 0: each entry is
    a 2-byte kind and a 2-byte-length body."""
    var r = Reader(msg, 0, 1 << 16)
    var n = r.u16()
    r.end = r.pos + n
    var total = 0
    while r.pos < r.end:
        var start = r.pos
        _ = r.u16()
        _ = r.sub(2)
        total += r.pos - start
    return total


def main():
    var data: List[UInt8] = [0, 10, 0, 46, 0, 0, 0, 21, 0, 2, 7, 7]
    var got = count(Int(data.unsafe_ptr()))
    print("entry bytes", got, "(expect 10) ->", "OK" if got == 10 else "BROKEN")
    _ = data^
