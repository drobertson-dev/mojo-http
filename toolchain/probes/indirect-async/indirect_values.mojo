"""Runtime function values survive returned structs and nested async results."""
from std.runtime._asyncrt import _run, create_task
from std.testing import assert_equal
from std.sys import argv

comptime Handler = __async def(Int) thin -> Int
comptime RaisingHandler = __async def(Int) thin raises -> Int

@no_inline
__async def add[N: Int](value: Int) -> Int:
    return value + N

@no_inline
__async def delayed(value: Int) -> Int:
    return __await create_task(add[2](value))

@fieldwise_init
struct Entry(Copyable, Movable):
    var handler: Handler

@no_inline
def choose(pick: Bool) -> Entry:
    return Entry(add[1] if pick else delayed)

@no_inline
__async def choose_async(pick: Bool) -> Handler:
    _ = __await create_task(add[0](1))
    return choose(pick).handler

@no_inline
__async def raising_now(value: Int) raises -> Int:
    if value < 0:
        raise Error("indirect raised")
    return value + 3

@no_inline
__async def raising_later(value: Int) raises -> Int:
    _ = __await create_task(add[0](1))
    if value < 0:
        raise Error("indirect raised")
    return value + 4

@no_inline
__async def check_raise(h: RaisingHandler, value: Int) -> Int:
    try:
        return __await h(value)
    except error:
        return -10 if String(error) == "indirect raised" else -1000

@no_inline
__async def nothing() -> None:
    _ = __await create_task(add[0](1))

@no_inline
__async def call_nothing(h: __async def() thin -> None) -> Int:
    __await h()
    return 7

@no_inline
__async def test(pick: Bool) -> Int:
    var h = __await choose_async(pick)
    return __await h(40)

def main() raises:
    # The choice comes from process input; both outcomes run in the harness.
    assert_equal(_run(call_nothing(nothing)), 7)
    var pick = len(argv()) == 1
    assert_equal(_run(test(pick)), 41 if pick else 42)
    var handlers = List[RaisingHandler]()
    handlers.append(raising_now)
    handlers.append(raising_later)
    for i in range(2):
        assert_equal(_run(check_raise(handlers.unsafe_get(i), 39)), 42 + i)
        assert_equal(_run(check_raise(handlers.unsafe_get(i), -1)), -10)
        assert_equal(_run(check_raise(handlers.unsafe_get(i), 39)), 42 + i)
    print("PASS indirect returned values and raising calls", Int(pick))
