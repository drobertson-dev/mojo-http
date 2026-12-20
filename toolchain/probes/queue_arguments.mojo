"""Read and update a few words of a queue passed to an internal function."""

from std.sys import argv


struct Window(Movable):
    var slots: Array[UInt64, 16]
    var cursor: Int
    var count: UInt64

    def __init__(out self):
        self.slots = Array[UInt64, 16](fill=0)
        self.cursor = 0
        self.count = 0

    @no_inline
    def push(mut self, v: UInt64) -> UInt64:
        var old = self.slots[self.cursor]
        self.slots[self.cursor] = v
        self.count = self.count + v - old
        self.cursor = (self.cursor + 1) & 15
        return old

    @no_inline
    def oldest(self) -> UInt64:
        return self.slots[self.cursor]


def main() raises:
    var args = argv()
    var n = Int(String(args[1])) if len(args) > 1 else 65536
    if n < 0 or n > 1000000000:
        raise Error("count out of range")
    var w = Window()
    var total = UInt64(0)
    for i in range(n):
        var before = w.oldest()
        var old = w.push(UInt64(i + 1))
        if old != before:
            raise Error("read and write disagree")
        total += old
    var used = min(n, 16)
    var expected = UInt64(used * (2 * n - used + 1) // 2)
    if w.count != expected or total + expected != UInt64(n * (n + 1) // 2):
        raise Error("wrong sum")
    print(w.cursor, w.count, total)
