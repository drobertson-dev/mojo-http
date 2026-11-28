"""No-coroutine sanitizer link and clean allocation control."""
from std.memory.alloc import alloc, dealloc, Layout

@no_inline
def read(p: Pointer[Int, ...], index: Int) -> Int:
    return p[unsafe_offset=index]

def main():
    var block = alloc(Layout[Int].single())
    block.unsafe_ptr()[] = 42
    print(read(block.unsafe_ptr(), 0))
    dealloc(block^)
