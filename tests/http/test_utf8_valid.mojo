"""utf8_valid against RFC 3629's rule written plainly, byte by byte, on
random text: runs of ASCII long and short, every length of sequence,
overlong forms, surrogates, code points past U+10FFFF, stray continuation
bytes and sequences cut short, at every alignment."""

from std.testing import assert_equal, TestSuite

from mojo_http.http.parser import utf8_valid


def reference(b: List[UInt8]) -> Bool:
    var n = len(b)
    var i = 0
    while i < n:
        var c = Int(b[i])
        if c < 0x80:
            i += 1
            continue
        var need: Int
        var lo = 0x80
        var hi = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            need = 1
        elif c >= 0xE0 and c <= 0xEF:
            need = 2
            if c == 0xE0:
                lo = 0xA0
            elif c == 0xED:
                hi = 0x9F
        elif c >= 0xF0 and c <= 0xF4:
            need = 3
            if c == 0xF0:
                lo = 0x90
            elif c == 0xF4:
                hi = 0x8F
        else:
            return False
        if i + need >= n:
            return False
        for k in range(1, need + 1):
            var d = Int(b[i + k])
            if k == 1 and (d < lo or d > hi):
                return False
            if k > 1 and (d < 0x80 or d > 0xBF):
                return False
        i += need + 1
    return True


struct Rng:
    var s: UInt64

    def __init__(out self, seed: UInt64):
        self.s = seed

    def below(mut self, n: Int) -> Int:
        self.s ^= self.s << 13
        self.s ^= self.s >> 7
        self.s ^= self.s << 17
        return Int(self.s & 0x7FFFFFFF) % n


def piece(mut rng: Rng, mut b: List[UInt8]):
    var r = rng.below(12)
    if r < 4:
        for _ in range(rng.below(40)):
            b.append(UInt8(0x20 + rng.below(95)))
    elif r == 4:
        b.append(UInt8(0xC2 + rng.below(30)))  # two bytes
        b.append(UInt8(0x80 + rng.below(64)))
    elif r == 5:
        var c = 0xE0 + rng.below(16)  # three bytes, surrogates and overlongs included
        b.append(UInt8(c))
        b.append(UInt8(0x80 + rng.below(64)))
        b.append(UInt8(0x80 + rng.below(64)))
    elif r == 6:
        b.append(UInt8(0xF0 + rng.below(5)))  # four bytes, past U+10FFFF included
        b.append(UInt8(0x80 + rng.below(64)))
        b.append(UInt8(0x80 + rng.below(64)))
        b.append(UInt8(0x80 + rng.below(64)))
    elif r == 7:
        b.append(UInt8(0xF0))  # U+1F600, an emoji
        b.append(UInt8(0x9F))
        b.append(UInt8(0x98))
        b.append(UInt8(0x80))
    elif r == 8:
        b.append(UInt8(0xC3))  # é
        b.append(UInt8(0xA9))
    elif r == 9 and rng.below(8) == 0:
        b.append(UInt8(rng.below(256)))  # anything
    elif r == 10 and rng.below(8) == 0:
        b.append(UInt8(0xE2))  # cut short
        b.append(UInt8(0x82))
    elif r == 11 and rng.below(8) == 0:
        b.append(UInt8(0x80 + rng.below(64)))  # a stray continuation byte


def test_against_the_rule() raises:
    var rng = Rng(0x5EED)
    var valid = 0
    for trial in range(50000):
        var b = List[UInt8]()
        for _ in range(1 + rng.below(12)):
            piece(rng, b)
        var start = rng.below(4)  # every alignment of the eight-byte steps
        var tail = List[UInt8]()
        for k in range(start, len(b)):
            tail.append(b[k])
        var want = reference(tail)
        valid += Int(want)
        assert_equal(utf8_valid(Int(tail.unsafe_ptr()), len(tail)), want, String("trial ", trial))
        _ = tail^
    # Both outcomes well represented.
    assert_equal(valid > 10000 and valid < 40000, True, String(valid, " valid of 50000"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
