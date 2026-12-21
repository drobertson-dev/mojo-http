# [BUG] `List.extend(vector, count=)` takes any count

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. Not on Modular's tracker.

**Reproduction:** [list_extend_count.mojo](list_extend_count.mojo) · **Fix:** [0071-list-extend-by-a-vector-checks-its-count.patch](0071-list-extend-by-a-vector-checks-its-count.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

The only check on `count` is a plain `assert count <= value.length`, dropped
by a default build, and there is no lower bound:

```mojo
# List.extend(SIMD, count=): the only check on `count` is a plain `assert`
# (std/collections/list.mojo:1072), which a default build does not keep.
#   count < 0            -> the list loses elements, or its length goes below zero;
#                           after that every index passes the bounds check
#   count > value.length -> elements are copied from past the end of the vector (stack)
# usage: prog COUNT
from std.sys import argv


def main() raises:
    var count = Int(argv()[1])
    var l: List[Int64] = [1, 2]
    l.extend(SIMD[DType.int64, 4](3, 4, 5, 6), count=count)
    print("len", len(l), "capacity", l.capacity(), flush=True)
    if len(l) < 0:
        # a 2-element list
        print("l[3] =", l[3], "(index 3 of a list that had 2 elements: accepted)", flush=True)
    else:
        for i in range(len(l)):
            print(i, hex(Int(l[i])))
```

```
$ ./list_extend_count -1
len 1 capacity 2         # the list silently lost an element
$ ./list_extend_count 9
len 11 capacity 11       # 5 values copied from past the vector, off the stack
```

A count far enough below zero leaves the list with a negative length, after
which every index passes the bounds check (the audit's runs; not repeated
here).

This project's patch 0071 ends the program unless `0 <= count <= value.length`.

### Expected behavior

A `count` below 0 or above `value.length` is refused in every build.

### Steps to reproduce

```sh
mojo build list_extend_count.mojo
./list_extend_count -1
./list_extend_count 9
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
