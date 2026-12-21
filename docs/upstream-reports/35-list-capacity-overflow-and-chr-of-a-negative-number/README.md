# [BUG] `List` capacity overflow, and `chr` of a negative number

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. On Modular's tracker: [#7860](https://github.com/modular/modular/issues/7860), open. The issue is about `chr`; #8021, also open, is a neighbour (a negative `List` length).

**Reproduction:** [list_capacity_overflow.mojo](list_capacity_overflow.mojo), [chr_negative.mojo](chr_negative.mojo) · **Fix:** [0059-list-lengths-and-capacities-checked-chr-in-range.patch](0059-list-lengths-and-capacities-checked-chr-in-range.patch), [0073-unsafe-alloc-refuses-a-count-below-zero.patch](0073-unsafe-alloc-refuses-a-count-below-zero.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

`reserve(n)` and `List(capacity=n)` multiply `n` by the element size without
an overflow check:

```mojo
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
```

```
capacity 1152921504606846976 len 64 l[63].a 63
appended 4096 more without a reallocation
```

The byte count is 16 × 2^60 = 2^64, which wraps to 0: 64 elements are moved
into a zero-byte allocation and 4,096 more are appended to it.
(`unsafe_alloc[T](count)` has the same product.)

`chr(c)` accepts a negative `c` and returns the single byte `UInt8(c)` (your
open issue #7860):
`c <= 127` is tested signed, so the checks that refuse other bad values are
never reached. `chr(-16)` is the byte 0xF0, a lead byte with nothing after
it, in a `String` whose methods assume valid UTF-8:

```mojo
from std.sys import argv


def main():
    var n = -15 - len(argv())          # -16 without arguments
    var s = String("abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk")
    s += chr(n)
    var t = s.lower()
    print(s.byte_length(), t.byte_length())
```

The default build prints `64 64`. Built with `--sanitize address -g1`, all
three print `64 67`: `lower()` returned three bytes from beyond the text's end.

This project's patches 0059 and 0073 check the product before it is used (`reserve`, `List(capacity=)` and `unsafe_alloc` end the program with a message), and have `chr` refuse a value that is no codepoint.

### Expected behavior

A capacity whose byte count cannot be represented is refused before anything is moved, and `chr` refuses a negative value as it refuses the other values that are no codepoint.

### Steps to reproduce

```sh
mojo build list_capacity_overflow.mojo && ./list_capacity_overflow
mojo build chr_negative.mojo && ./chr_negative
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
