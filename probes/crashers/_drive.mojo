# Shared scaffolding for the crashers that run a coroutine to its end by
# hand: `Park` (from _common) leaves the suspended frame's handle in a slot,
# and `drive` resumes what is parked there until nothing is.
from std.builtin._coroutine import AnyCoroutine, Coroutine, _coro_resume_fn

from _common import Slot


@always_inline
def _handle(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


def resume_parked(s: Slot) -> Int:
    """Resume whatever is parked in `s` until nothing is; how many resumes."""
    var resumes = 0
    while s[] != 0 and resumes < 1000:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    return resumes


def drive(var coro: Coroutine[Int, ...], s: Slot, name: StaticString):
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = resume_parked(s)
    coro^._unsafe_force_deinit()
    print(name, "result", result, "resumes", resumes)
