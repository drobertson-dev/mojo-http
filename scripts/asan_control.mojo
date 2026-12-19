# Negative control for the AddressSanitizer lane (scripts/sanitize.sh): reads
# one byte past a 16-byte allocation. ASAN must report heap-buffer-overflow;
# if it doesn't, the lane is not actually instrumented. The offset comes from
# argv so the optimizer cannot see (and exploit) the out-of-bounds access.
from std.memory import alloc, dealloc, Layout
from std.sys import argv


@no_inline
def read_at(p: Int, i: Int) -> Int:
    return Int(Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p + i)[])


def main():
    var a = alloc(Layout[UInt8](length=16))
    var n = 15 + len(argv())  # 16 at runtime: one past the end
    print(read_at(Int(a.unsafe_ptr()), n))
    dealloc(a^)
