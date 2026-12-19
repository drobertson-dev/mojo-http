# [BUG] `swap_elements` and `copy_from` checked only by a plain `assert`

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker.

**Reproduction:** [swap_and_copy_from.mojo](swap_and_copy_from.mojo) · **Fix:** [0058-span-reverse-every-length-and-swaps-checked.patch](0058-span-reverse-every-length-and-swaps-checked.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

`Span.swap_elements` refuses an index above the length but accepts one equal
to it, and every negative one. `List.swap_elements` and `Span.copy_from` check
with a plain `assert`, which a default build drops.

```mojo
# Span.swap_elements, List.swap_elements, Span.copy_from: what the default build does.
#   ./swap_and_copy_from swap I         Span(l).swap_elements(I, 0), len 8    (I = 8 and I = -1 are taken)
#   ./swap_and_copy_from lswap I        l.swap_elements(I, 0), len 8          (any I is taken: the check is a plain `assert`)
#   ./swap_and_copy_from copy_from N    a 64-byte span copy_from an N-byte one (no length check in the default build)
from std.sys import argv

def show(s: Span[UInt8, _]) -> String:
    var o = String("")
    for i in range(len(s)):
        o += String(Int(s[i])) + " "
    return o

def main() raises:
    var a = argv()
    var mode = String(a[1])
    var n = Int(String(a[2]))
    if mode == "rev":
        var l = List[UInt8](capacity=n)
        for i in range(n):
            l.append(UInt8(i + 1))
        Span(l).reverse()
        print("n", n, "->", show(Span(l)))
    elif mode == "swap":
        var l = List[UInt8](capacity=8)
        for i in range(8):
            l.append(UInt8(i + 1))
        var s = Span(l)
        s.swap_elements(n, 0)
        print("swap", n, "0 ->", show(Span(l)))
    elif mode == "lswap":
        var l = List[UInt8](capacity=8)
        for i in range(8):
            l.append(UInt8(i + 1))
        l.swap_elements(n, 0)
        print("lswap", n, "0 ->", show(Span(l)))
    elif mode == "copy_from":
        var x = List[UInt8](length=64, fill=1)
        var y = List[UInt8](length=n, fill=2)
        Span(x).copy_from(Span(y))      # lengths differ: 64 bytes read from an n-byte allocation
        print("copy_from done, x[63] =", x[63])
    elif mode == "stride":
        var l = List[UInt8](capacity=8)
        for i in range(8):
            l.append(UInt8(i + 1))
        var st = Int(String(a[3]))
        var en = Int(String(a[4]))
        var r = l[n:en:st]
        print("stride ->", show(Span(r)))
```

```
$ ./swap_and_copy_from swap 8          # index 8 of an 8-element span
swap 8 0 -> 0 2 3 4 5 6 7 8
$ ./swap_and_copy_from lswap 8
lswap 8 0 -> 0 2 3 4 5 6 7 8
$ ./swap_and_copy_from copy_from 8     # 64 bytes copied out of an 8-byte list
copy_from done, x[63] = 0
```

This project's patch 0058 checks the indices of `swap_elements` and the lengths of `copy_from` in every build.

### Expected behavior

Each call refuses the index or the length in every build, as indexing does.

### Steps to reproduce

```sh
mojo build swap_and_copy_from.mojo
./swap_and_copy_from swap 8
./swap_and_copy_from lswap 8
./swap_and_copy_from copy_from 8
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
