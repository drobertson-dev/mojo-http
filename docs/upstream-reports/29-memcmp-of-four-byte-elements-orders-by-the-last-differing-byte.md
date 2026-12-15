# [BUG] `unsafe_memcmp` of elements whose size is a multiple of four orders by the last differing byte of a word, not the first

**Status, 14 December 2026:** Still present in 1.3.0rc1 and the nightly 1.4.0.dev2026121417. The case of issue #6859 is fixed; this one is not.

Suggested labels: `mojo`, `mojo-stdlib`.

### Bug description

### Actual behavior

```mojo
# Bytes 01 00 00 00 against 00 01 00 00.
var left = List[UInt32](length=1, fill=0x00000001)
var right = List[UInt32](length=1, fill=0x00000100)
print(
    unsafe_memcmp(left.unsafe_ptr(), right.unsafe_ptr(), 1),
    unsafe_memcmp(
        left.unsafe_ptr().unsafe_bitcast[UInt8](),
        right.unsafe_ptr().unsafe_bitcast[UInt8](),
        4,
    ),
)
```

prints `-1 1`: the same eight bytes compare one way as `UInt32` and the
other way as bytes. The first byte that differs is larger on the left, so
by the function's own documentation ("The comparison is performed by the
first different byte in the byte strings") the answer is 1 both times. The
same for `UInt64` and any other element whose size is a multiple of four.

Issue #6859, closed in August, was the signed form of this (a word with its
top bit set compared as negative). Its case is right now: the first line of
the reproduction prints `1 1`.

**The likely cause.** For such an element size `unsafe_memcmp` compares the
buffers four bytes at a time, as `UInt32` values
(`std/memory/memory.mojo`). On a little-endian machine a word's value is
decided by the last of its bytes in memory, so whenever two words differ in
more than one byte, the last one that differs decides.

This project's patch 0033 drops the four-byte shortcut: the buffers are
compared as bytes whatever the element type.

### Expected behavior

The reproduction prints `1 1`, then `1 1`, then `-1 -1`.

### Steps to reproduce

```sh
pixi run mojo run docs/upstream-reports/repros/memcmp_word_order.mojo
```

### System information

Mojo 1.2.0, 1.3.0rc1 and the nightly 1.4.0.dev2026121417, Linux x86-64.
