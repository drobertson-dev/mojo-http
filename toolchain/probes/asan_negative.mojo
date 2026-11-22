"""DELIBERATELY INVALID: one-past-allocation read; sanitizer must reject it.

Run only as the explicit sanitizer negative control, never as a runtime test.
"""
from std.memory.alloc import alloc, dealloc, Layout

@no_inline
def read(p: Pointer[Int, ...], index: Int) -> Int:
    return p[unsafe_offset=index]

def main():
    var block = alloc(Layout[Int].single())
    block.unsafe_ptr()[] = 42
    print(read(block.unsafe_ptr(), 1))
    dealloc(block^)
