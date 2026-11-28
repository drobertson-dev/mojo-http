# EXPECT: compiler crash (Mojo 1.1.0 and 1.2.0)
# FIXED: c01 result 102 resumes 1 (expect 102, 1) -> OK
# An awaited child that creates *and destroys* a destructible value before its
# first suspension point crashes the compiler while generating its hot ramp.
# The same code after the first `await`, or moved into a plain `def`, works.
# When it builds, main drives the chain to completion and checks the result
# (the string length computed before the suspension must survive it).
from _common import Park, Slot
from std.builtin._coroutine import AnyCoroutine, _coro_resume_fn
from std.memory import alloc, dealloc, Layout


@always_inline
def _handle(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


__async def child(x: Int, s: Slot) -> Int:
    var n = 0
    var t = String("a") + String(x)
    n = t.byte_length()  # last use of `t`: destroyed before the suspension
    __await Park(s)
    return x * 100 + n


__async def parent(n: Int, s: Slot) -> Int:
    return __await child(n, s)


def main():
    # Heap slot: a stack local reached only through an untracked pointer may
    # be destroyed early (see probes/README.md, harness pitfalls).
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    var coro = parent(1, s)
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while s[] != 0 and resumes < 10:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    coro^._unsafe_force_deinit()
    var ok = result == 102 and resumes == 1
    print("c01 result", result, "resumes", resumes, "(expect 102, 1) ->", "OK" if ok else "BROKEN")
    dealloc(cell^)
