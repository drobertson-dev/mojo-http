from std.sys import argv


@fieldwise_init
struct Pair(Copyable):
    var a: Int
    var b: Int


def main():
    var n = len(argv()) << 60           # 2**60 when run without arguments
    var l = List[Pair]()
    for i in range(64):
        l.append(Pair(i, i))
    l.reserve(n)                        # 16 bytes * 2**60 == 2**64: 0 bytes
    print("capacity", l.capacity(), "len", len(l), "l[63].a", l[63].a)
    for i in range(4096):
        l.append(Pair(0x4141414141414141, 0x4141414141414141))
    print("appended 4096 more without a reallocation")
