# [BUG] The default hasher has one fixed key: chosen `Dict` keys cost quadratic time

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. Not on Modular's tracker.

**Reproduction:** [default_hasher_fixed_key.mojo](default_hasher_fixed_key.mojo) · **Fix:** [0075-the-default-hasher-has-a-key-of-the-processs-own.patch](0075-the-default-hasher-has-a-key-of-the-processs-own.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

The default hasher (`default_hasher` in 1.2.0, `DefaultHasher` since) is AHash keyed with constants, so a text hashes the same in
every process, and the table probes forward from the hash's low bits. Keys
picked offline with the library's own `hash()` all land in one small window.
Any program that puts outside keys in a `Dict` or `Set` (JSON object fields,
headers, query parameters) can be made to spend quadratic time. In this project's server
a 1 MiB JSON body of 80,000 chosen names held a worker for about 0.4 s,
against a few milliseconds for ordinary names.

```mojo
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
```

Built with `-O3`, two runs (on the nightly):

```
hash('abcdefgh') = 8535989005055392797
10000 keys: ordinary 0 ms, chosen 7 ms
20000 keys: ordinary 1 ms, chosen 30 ms
40000 keys: ordinary 2 ms, chosen 126 ms
hash('abcdefgh') = 8535989005055392797
```

Each doubling of the chosen keys costs about four times more, while the
ordinary keys stay linear. The `HasherBuilder` added on 4 December looks like
a natural place for a per-process or per-table key.

This project's patch 0075 gives the default hasher a key drawn once for the process. What the compiler hashes at compile time keeps the fixed key, and a table built then is rekeyed when the program first uses it. It is one way to do it: `HasherBuilder` may suit Modular better, which is why this report is with the ones that are ours by design.

### Expected behavior

Keys chosen against one process do not collide in another: the chosen keys cost what ordinary keys cost.

### Steps to reproduce

```sh
mojo build -O3 default_hasher_fixed_key.mojo
./default_hasher_fixed_key; ./default_hasher_fixed_key
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
