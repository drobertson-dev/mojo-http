# Probe 08: nested non-inlined awaits re-enter the same state forever.
#
#   root -> middle (@no_inline) -> leaf (@no_inline)
#
# `middle` suspends first, then awaits `leaf` twice. In 1.1.0, middle's resume
# function calls leaf's hot ramp from state 1 and from state 2 WITHOUT first
# storing the next state index. When leaf completes it resumes middle, which
# is still in state 1, so it awaits leaf again: a runaway loop (bounded here).
# Inspect with: mojo build --emit llvm probes/p08_nested_noinline_loop.mojo
#
# Shape matters: this builds only with a capture-free suspension body (the
# parked handle is recorded in a process global). Capturing a slot pointer in
# the body instead crashes the compiler (crashers/c04).

from std.builtin._coroutine import AnyCoroutine, Coroutine, _suspend_async, _coro_resume_fn
from std.ffi import _Global


@always_inline
def _addr(h: AnyCoroutine) -> Int:
    var cell = h
    return Pointer(to=cell).unsafe_bitcast[Int]()[]


@always_inline
def _handle(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


def _init_slot() -> Int:
    return 0


# Capture-free suspension body: the parked handle goes to a process global.
comptime PARKED = _Global["mojo_http_p08_parked", _init_slot]


@no_inline
def record(hdl: AnyCoroutine):
    try:
        PARKED.get_or_create_ptr()[] = _addr(hdl)
    except:
        pass


@fieldwise_init
struct Suspend:
    @always_inline
    def __await__(self):
        @always_inline
        def body(hdl: AnyCoroutine):
            record(hdl)

        _suspend_async(body)


@no_inline
__async def leaf(x: Int) -> Int:
    __await Suspend()
    return x + 1


@no_inline
__async def middle(x: Int) -> Int:
    __await Suspend()
    var a = __await leaf(x)
    var b = __await leaf(a)
    return b


__async def root() -> Int:
    return __await middle(1)


def main() raises:
    var s = PARKED.get_or_create_ptr()
    var result = -1
    var coro = root()
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while s[] != 0 and resumes < 1000:
        var h = s[]
        s[] = 0
        _coro_resume_fn(_handle(h))
        resumes += 1
    print("result", result, "(correct: 3)  resumes", resumes, "(correct: 3; 1000 = runaway loop)")
    # Frames of the runaway loop are leaked on purpose; the process exits.
    _ = coro^._take_handle()
