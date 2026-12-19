from std.memory import stack_allocation
from std.memory.alloc import unsafe_alloc

@no_inline
def c_untracked(v: Pointer[Int, MutUntrackedOrigin]) -> Int:
    return v[0] + v[1]

@no_inline
def c_generic[o: MutOrigin](v: Pointer[Int, o]) -> Int:
    return v[0] + v[1]

@no_inline
def c_fill(v: Pointer[Int, MutUntrackedOrigin]):
    v[0] = 40
    v[1] = 2

def main():
    var a = stack_allocation[2, Int]()
    a[0] = 40; a[1] = 2
    print("A stack_allocation -> untracked callee:", c_untracked(a))
    var b = stack_allocation[2, Int]()
    b[0] = 40; b[1] = 2
    print("B stack_allocation -> generic callee:  ", c_generic(b))
    var d = stack_allocation[2, Int]()
    c_fill(d)
    print("D callee writes into stack buffer:     ", d[0] + d[1])
    var h = unsafe_alloc[Int](2)
    h[0] = 40; h[1] = 2
    print("E heap -> untracked callee:            ", c_untracked(h))
