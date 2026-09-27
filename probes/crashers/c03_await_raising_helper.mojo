# EXPECT: build failure "'pop.cast_from_builtin' op cannot convert to scalar dtype bool"
# Awaiting any `async def ... raises`, even an @always_inline one.
from std.builtin._coroutine import _coro_resume_fn


@always_inline
async def helper(x: Int) raises -> Int:
    if x > 1:
        raise Error("no")
    return x


async def root() raises -> Int:
    return await helper(1)


def main():
    var coro = root()
    _ = coro^._take_handle()
