# Report 29: `unsafe_memcmp` of elements whose size is a multiple of four
# compares four bytes at a time as numbers, so on a little-endian machine the
# LAST byte that differs in a word decides, not the first.
#
# The first line is the case of upstream issue #6859, which is fixed.
# Expected: 1 1, then 1 1, then -1 -1.
from std.memory import unsafe_memcmp


def main():
    # Issue #6859's case: the words differ in their top bit only.
    var high = List[UInt32](length=1, fill=0x80000001)
    var low = List[UInt32](length=1, fill=0x00000001)
    print(
        unsafe_memcmp(high.unsafe_ptr(), low.unsafe_ptr(), 1),
        unsafe_memcmp(
            high.unsafe_ptr().unsafe_bitcast[UInt8](),
            low.unsafe_ptr().unsafe_bitcast[UInt8](),
            4,
        ),
    )

    # Bytes 01 00 00 00 against 00 01 00 00: the first byte that differs is
    # larger on the left, so the left buffer is the greater one.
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
    print(
        unsafe_memcmp(right.unsafe_ptr(), left.unsafe_ptr(), 1),
        unsafe_memcmp(
            right.unsafe_ptr().unsafe_bitcast[UInt8](),
            left.unsafe_ptr().unsafe_bitcast[UInt8](),
            4,
        ),
    )
