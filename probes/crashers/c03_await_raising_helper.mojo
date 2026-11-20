# EXPECT: build failure "'pop.cast_from_builtin' op cannot convert to scalar dtype bool"
# FIXED: c03 value 1 raised True (expect 1, True) -> OK
# Awaiting any `__async def ... raises`, even an @always_inline one, from a
# raising root that is actually run (an earlier version never resumed the
# coroutine and started building on 1.2.0 without being fixed). Same failure
# as modular/modular#7257. Needs -I <repo root>.
from mojo_http.runtime import Runtime


@always_inline
__async def helper(x: Int) raises -> Int:
    if x > 1:
        raise Error("no")
    return x


__async def root(x: Int) raises -> Int:
    return __await helper(x)


def main() raises:
    var rt = Runtime()
    var ok = rt.block_on_raising(root(1))
    var raised = False
    try:
        _ = rt.block_on_raising(root(5))
    except:
        raised = True
    print("c03 value", ok, "raised", raised, "(expect 1, True) ->", "OK" if ok == 1 and raised else "BROKEN")
