from std.hash import hash
from std.time import perf_counter_ns


def key_of(x0: UInt64) -> String:
    # eight lower-case letters
    var x = x0
    var s = String()
    for _ in range(8):
        s += chr(Int(97 + (x % 26)))
        x //= 26
    return s


def make_keys(n: Int, chosen: Bool) -> List[String]:
    # chosen: keep only keys whose hash() has bits 8 to 15 zero, so that the
    # home slots of all of them fall in one 256-slot window of a table of up
    # to 65536 slots. No secret is needed: hash() is the library's own.
    var keys = List[String]()
    var x: UInt64 = 88172645463325252
    while len(keys) < n:
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        var k = key_of(x)
        if chosen and (hash(k) & 0xFF00) != 0:
            continue
        keys.append(k^)
    return keys^


def insert_ms(keys: List[String]) -> Int:
    var d = Dict[String, Int]()
    var t0 = perf_counter_ns()
    for k in keys:
        d[k.copy()] = 1
    var t1 = perf_counter_ns()
    return (t1 - t0) // 1000000


def main():
    # the same value in every run of every program
    print("hash('abcdefgh') =", hash(String("abcdefgh")))
    for n in [10000, 20000, 40000]:
        var ordinary = make_keys(n, False)
        var chosen = make_keys(n, True)
        print(n, "keys: ordinary", insert_ms(ordinary), "ms, chosen", insert_ms(chosen), "ms")
