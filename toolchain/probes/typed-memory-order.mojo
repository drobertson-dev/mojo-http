from std.memory import unsafe_memcmp
from std.testing import assert_equal


def main() raises:
    var left = List[UInt64](length=9, fill=0)
    var right = List[UInt64](length=9, fill=0)
    var a = left.unsafe_ptr()
    var b = right.unsafe_ptr()
    var left_bytes = a.unsafe_bitcast[UInt8]()
    var right_bytes = b.unsafe_bitcast[UInt8]()
    for word in range(len(left)):
        left_bytes[unsafe_offset=8 * word] = 1
        right_bytes[unsafe_offset=8 * word + 1] = 1
        assert_equal(unsafe_memcmp(a, b, word), 0)
        assert_equal(unsafe_memcmp(a, b, word + 1), 1)
        assert_equal(unsafe_memcmp(b, a, len(left)), -1)
        left_bytes[unsafe_offset=8 * word] = 0
        right_bytes[unsafe_offset=8 * word + 1] = 0
