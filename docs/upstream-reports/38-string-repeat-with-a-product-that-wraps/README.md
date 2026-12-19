# [BUG] `String * n` with a product that wraps writes past an inline string

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker.

**Reproduction:** [string_repeat_wraps.mojo](string_repeat_wraps.mojo) · **Fix:** [0072-string-repeat-checks-its-byte-count.patch](0072-string-repeat-checks-its-byte-count.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

`n * length` is not checked. A product that wraps below zero makes
`String(unsafe_uninit_length=)` build an inline string whose length field
keeps the low five bits of the negative number: up to 31 bytes in a 23-byte
buffer.

```mojo
# StringSlice.__mul__ / String.__mul__ (std/collections/string/string_span.mojo:960):
# `n * length` is not checked. When the product wraps to a negative number,
# String(unsafe_uninit_length=negative) makes an inline string whose length field is
# (negative & 31), up to 31 bytes in a 23-byte inline buffer.
# usage: prog N UNIT   ("abcdef"[:UNIT] * N), or  prog uninit N
from std.sys import argv


def main() raises:
    var a = argv()
    if String(a[1]) == "uninit":
        var s = String(unsafe_uninit_length=Int(a[2]))
        print("byte_length", s.byte_length(), "capacity", s.capacity_bytes(), flush=True)
        return
    var n = Int(a[1])
    var unit = String(String("abcdef")[byte=0 : Int(a[2])])
    var guard_before = 0x1111111111111111
    var r = unit * n
    var guard_after = 0x2222222222222222
    print("byte_length", r.byte_length(), "capacity", r.capacity_bytes(), hex(guard_before), hex(guard_after))
```

```
$ ./string_repeat_wraps 6148914691236517205 3
Assert Error: slice end index 33 is out of bounds, valid range is 0 to 31
```

The slice check stops the program, but only after the copies have been
written past the buffer: built with `--sanitize address -g1`, 1.2.0, 1.3.0rc1 and the nightly of 14 December all
report a stack-buffer-overflow write first.

This project's patch 0072 checks the product, and has `String(unsafe_uninit_length=)` refuse a negative length.

### Expected behavior

The product is checked before any byte is written.

### Steps to reproduce

```sh
mojo build string_repeat_wraps.mojo
./string_repeat_wraps 6148914691236517205 3
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
