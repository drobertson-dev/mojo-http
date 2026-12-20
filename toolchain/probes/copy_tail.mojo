"""Exercise every tail length of a variable, unaligned copy."""

from std.memory import alloc, unsafe_memcpy, unsafe_memset_zero


@no_inline
def copy_bytes(dst: MutPointer[Byte, _], src: ImmPointer[Byte, _], n: Int):
    unsafe_memcpy(dest=dst, src=src, count=n)


def main() raises:
    var a = alloc[UInt8]({length = 291}).into_managed()
    var b = alloc[UInt8]({length = 291}).into_managed()
    var src = a.unsafe_ptr()
    var dst = b.unsafe_ptr()
    for i in range(291):
        src.unsafe_offset(i)[] = UInt8(i % 251 + 1)
    for n in range(258):
        var first = 1 + n % 31
        var offset = 32 - first
        unsafe_memset_zero(dst, 291)
        copy_bytes(dst.unsafe_offset(first), src.unsafe_offset(offset), n)
        for i in range(291):
            var expected = UInt8(0)
            if first <= i and i < first + n:
                expected = UInt8((offset + i - first) % 251 + 1)
            if dst.unsafe_offset(i)[] != expected:
                raise Error("wrong byte in or around copied range")
    _ = a^
    _ = b^
    print("OK")
