from std.sys import masked_load, masked_store
from std.testing import assert_equal


def main() raises:
    var data: List[Int32] = [1, 2, 3, 4]
    var ptr = data.unsafe_ptr()
    var mask = SIMD[.bool, 4](True, False, True, False)
    var indices = SIMD[.int32, 4](3, 2, 1, 0)
    var zero = SIMD[.int32, 4](0)
    var loaded = masked_load[4, 4](ptr, mask, zero)
    assert_equal(loaded, SIMD[.int32, 4](1, 0, 3, 0))
    var gathered = ptr.unsafe_gather(indices, mask, zero)
    assert_equal(gathered, SIMD[.int32, 4](4, 0, 2, 0))
    masked_store[4, 4](gathered, ptr, mask)
    var stored: List[Int32] = [4, 2, 2, 4]
    assert_equal(data, stored)
    ptr.unsafe_scatter(indices, loaded, mask)
    var scattered: List[Int32] = [4, 3, 2, 1]
    assert_equal(data, scattered)
