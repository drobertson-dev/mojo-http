# Probe 34: many awaits through a function value, each done at once (this
# project's toolchain before its patch 0052; found 2026-11-29).
# STOCK: no build
# LEVELS: -O0 -O3
#
# An `__await child(k)` by name is a tail transfer: the awaiting coroutine's
# resume function jumps into the child, and a child that finishes without
# suspending jumps back. An `__await h(k)` through a value of an async
# function type was written as a plain call instead. The child's completion
# then resumed its awaiter on top of that call, which had not returned: one
# native frame for every such await, until the awaiter next really suspended.
# A handler that dispatches through a table and loops over operations that
# finish at once ran out of stack.
#
# LLVM sometimes makes the call a sibling call by itself: not at -O0, and
# not at -O3 when the awaiting function has a local whose address escapes
# (a `String` alive in the loop is enough). Two million awaits:
#   with a String in the loop:  stack overflow at -O0 and at -O3
#   without:                    stack overflow at -O0
#
# Modular's 1.2.0 does not build a call of an `async def` through a value.

from std.builtin._coroutine import _coro_resume_fn

comptime H = __async def(Int) thin -> Int
comptime COUNT = 2000000


@no_inline
__async def child(k: Int) -> Int:
    return k & 3


__async def with_a_string(n: Int) -> Int:
    var acc = 0
    var k = 0
    var h: H = child
    while k < n:
        var text = String("a-string-on-the-heap-for-each-pass-") + String(k)
        acc += __await h(k) + text.byte_length()
        k += 1
    return acc


__async def plain(n: Int) -> Int:
    var acc = 0
    var k = 0
    var h: H = child
    while k < n:
        acc += __await h(k)
        k += 1
    return acc


def main():
    var first = -1
    var a = with_a_string(COUNT)
    a._set_result_slot(Pointer(to=first))
    a._set_noop_callback()
    _coro_resume_fn(a._handle)
    a^._unsafe_force_deinit()
    print("with a String in the loop:", first, "(expect 85888890)")

    var second = -1
    var b = plain(COUNT)
    b._set_result_slot(Pointer(to=second))
    b._set_noop_callback()
    _coro_resume_fn(b._handle)
    b^._unsafe_force_deinit()
    print("without:", second, "(expect 3000000)")

    if first == 85888890 and second == 3000000:
        print("two million awaits through a value -> OK")
    else:
        print("two million awaits through a value -> BROKEN")
