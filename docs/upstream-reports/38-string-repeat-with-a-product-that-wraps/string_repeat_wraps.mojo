# StringSlice.__mul__ / String.__mul__ (std/collections/string/string_span.mojo:960):
# `n * length` is not checked. When the product wraps to a negative number,
# String(unsafe_uninit_length=negative) makes an inline string whose length field is
# (negative & 31), up to 31 bytes in a 23-byte inline buffer.
# usage: string_repeat_wraps N UNIT   ("abcdef"[:UNIT] * N), or  prog uninit N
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
