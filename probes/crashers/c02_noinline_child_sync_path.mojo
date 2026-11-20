# EXPECT: build failure "cannot guarantee tail call due to mismatched return types"
# FIXED: c02 result 42 (expect 42) -> OK
# A non-inlined awaited child with a path that completes without suspending:
# its hot ramp (returns ptr) musttail-calls the parent's resume (returns void).
from std.builtin._coroutine import _coro_resume_fn


@no_inline
__async def child_sync(x: Int) -> Int:
    return x + 1


__async def parent(n: Int) -> Int:
    return __await child_sync(n)


def main():
    var result = 0
    var coro = parent(41)
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    coro^._unsafe_force_deinit()
    print("c02 result", result, "(expect 42) ->", "OK" if result == 42 else "BROKEN")
