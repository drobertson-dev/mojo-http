"""Positive control for reader writeback with a List output.

This smaller shape prints 46 and [99, 46] at O0 and O3 on the selected
nineteen-patch compiler. The separate Packet-output reproducer fails at O3.
"""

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

    @always_inline
    def byte(self, i: Int) -> Int:
        return Int(
            Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=self.base + i
            )[]
        )

    def take(mut self, n: Int) -> Int:
        if not self.ok or n < 0 or self.end - self.pos < n:
            self.ok = False
            return -1
        var at = self.pos
        self.pos += n
        return at

    def u16(mut self) -> Int:
        var at = self.take(2)
        return (self.byte(at) << 8 | self.byte(at + 1)) if at >= 0 else 0

    def sub(mut self) -> Reader:
        var n = self.u16()
        var at = self.take(n)
        var r = Reader(
            self.base,
            at if at >= 0 else self.pos,
            at + n if at >= 0 else self.pos,
        )
        r.ok = self.ok
        return r


@no_inline
def inspect(address: Int, mut out: List[Int]) -> Int:
    out.append(99)
    var cursor = Reader(address, 0, 64)
    var n = cursor.u16()
    cursor.end = cursor.pos + n
    var total = 0
    while cursor.pos < cursor.end:
        var value = cursor.u16()
        total += value
        out.append(value)
        _ = cursor.sub()
    return total


def main():
    # A four-byte extension: kind 46, empty payload.
    var data: List[UInt8] = [0, 4, 0, 46, 0, 0]
    var out = List[Int]()
    print(inspect(Int(data.unsafe_ptr()), out))
    print(out)
    _ = data^
