# List.extend(SIMD, count=): the only check on `count` is a plain `assert`
# (std/collections/list.mojo:1072), which a default build does not keep.
#   count < 0            -> the list loses elements, or its length goes below zero;
#                           after that every index passes the bounds check
#   count > value.length -> elements are copied from past the end of the vector (stack)
# usage: list_extend_count COUNT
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
