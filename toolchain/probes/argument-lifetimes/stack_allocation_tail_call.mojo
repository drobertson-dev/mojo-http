"""Adapted from modular/modular#7241; Updated pointer/allocator spellings and heap cleanup."""
from std.memory import stack_allocation
from std.memory.alloc import unsafe_alloc


@no_inline
def c_untracked(v: Pointer[Int, MutUntrackedOrigin]) -> Int:
    return v[unsafe_offset=0] + v[unsafe_offset=1]


@no_inline
def c_generic[o: MutOrigin](v: Pointer[Int, o]) -> Int:
    return v[unsafe_offset=0] + v[unsafe_offset=1]


@no_inline
def c_fill(v: Pointer[Int, MutUntrackedOrigin]):
    v[unsafe_offset=0] = 40
    v[unsafe_offset=1] = 2


def main():
    var a = stack_allocation[2, Int]()
    a[unsafe_offset=0] = 40
    a[unsafe_offset=1] = 2
    print("A stack_allocation -> untracked callee:", c_untracked(a))
    var b = stack_allocation[2, Int]()
    b[unsafe_offset=0] = 40
    b[unsafe_offset=1] = 2
    print("B stack_allocation -> generic callee:  ", c_generic(b))
    var d = stack_allocation[2, Int]()
    c_fill(d)
    print(
        "D callee writes into stack buffer:     ",
        d[unsafe_offset=0] + d[unsafe_offset=1],
    )
    var h = unsafe_alloc[Int](2)
    h[unsafe_offset=0] = 40
    h[unsafe_offset=1] = 2
    print("E heap -> untracked callee:            ", c_untracked(h))
    h.unsafe_free()
