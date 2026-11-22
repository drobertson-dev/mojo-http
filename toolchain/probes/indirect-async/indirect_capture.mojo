"""A captured runtime handler and borrowed text survive a suspending call."""
from std.runtime._asyncrt import _run, create_task
from std.testing import assert_equal

comptime Handler = __async def(String) thin -> Int

@no_inline
__async def one() -> Int:
    return 1

@no_inline
__async def measure(text: String) -> Int:
    _ = __await create_task(one())
    return text.byte_length()

@no_inline
__async def call(h: Handler, text: String) -> Int:
    return __await h(text)

def main() raises:
    var text = String("captured")
    var h: Handler = measure
    __async def child() {imm text, imm h} -> Int:
        return __await call(h, text)
    assert_equal(_run(child()), 8)
    print("PASS indirect captured value")
