# Probe 21: more shapes of C17 (p20) than the lab's reproducer.
# STOCK: no finish
#
# Each function reads a 2-byte length with a `mut self` method of a
# register-passable reader, narrows it with a field store, then walks the
# entries with a loop calling `sub` (a `mut self` method returning the same
# type); each should count 10 bytes. Mojo 1.2.0 ends the reader's stack-slot
# lifetime too early in four of them with optimization on: the reader as a
# field of a register-passable owner, two field stores, a field store in a
# branch, and a field store in the loop (without `steps` that one never
# ends). A reader inside a non-register-passable owner is right. `-O0` is
# right everywhere. `toolchain/checks/lifetime_scan.py` flags exactly the four broken
# functions; the lab's patch 0021 (23-patch candidate) fixes all of them.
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


struct Holder(Movable):
    var r: Reader
    var seen: List[Int]

    def __init__(out self, msg: Int):
        self.r = Reader(msg, 0, 1 << 16)
        self.seen = List[Int]()


struct Pair(ImplicitlyCopyable, TrivialRegisterPassable):
    var r: Reader
    var k: Int

    def __init__(out self, msg: Int):
        self.r = Reader(msg, 0, 1 << 16)
        self.k = 0


@no_inline
def in_movable_owner(msg: Int) -> Int:
    var h = Holder(msg)
    var n = h.r.u16()
    h.r.end = h.r.pos + n
    var total = 0
    while h.r.pos < h.r.end:
        var start = h.r.pos
        _ = h.r.u16()
        _ = h.r.sub(2)
        h.seen.append(start)
        total += h.r.pos - start
    return total


@no_inline
def in_register_owner(msg: Int) -> Int:
    var p = Pair(msg)
    var n = p.r.u16()
    p.r.end = p.r.pos + n
    p.k = 1
    var total = 0
    while p.r.pos < p.r.end:
        var start = p.r.pos
        _ = p.r.u16()
        _ = p.r.sub(2)
        total += p.r.pos - start
    return total * p.k


@no_inline
def two_field_stores(msg: Int) -> Int:
    var r = Reader(msg, 0, 1 << 16)
    var n = r.u16()
    r.end = r.pos + n
    r.ok = True
    var total = 0
    while r.pos < r.end:
        var start = r.pos
        _ = r.u16()
        _ = r.sub(2)
        total += r.pos - start
    return total


@no_inline
def store_in_branch(msg: Int, narrow: Bool) -> Int:
    var r = Reader(msg, 0, 1 << 16)
    var n = r.u16()
    if narrow:
        r.end = r.pos + n
    var total = 0
    while r.pos < r.end:
        var start = r.pos
        _ = r.u16()
        _ = r.sub(2)
        total += r.pos - start
    return total


@no_inline
def store_in_loop(msg: Int) -> Int:
    var r = Reader(msg, 0, 1 << 16)
    var n = r.u16()
    r.end = r.pos + n
    var total = 0
    var steps = 0
    while r.pos < r.end and steps < 8:
        var start = r.pos
        _ = r.u16()
        var s = r.sub(2)
        r.ok = s.ok
        total += r.pos - start
        steps += 1
    return total


def report(name: String, got: Int):
    print(name, got, "(expect 10) ->", "OK" if got == 10 else "BROKEN")


def main():
    var data: List[UInt8] = [0, 10, 0, 46, 0, 0, 0, 21, 0, 2, 7, 7]
    var m = Int(data.unsafe_ptr())
    report("in a Movable owner       :", in_movable_owner(m))
    report("in a register owner      :", in_register_owner(m))
    report("two field stores         :", two_field_stores(m))
    report("field store in a branch  :", store_in_branch(m, True))
    report("field store in the loop  :", store_in_loop(m))
    _ = data^
