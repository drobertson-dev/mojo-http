"""Coroutine bridge: the only module that touches Mojo's private coroutine API.

Everything here depends on Mojo 1.1.0/1.2.0 internals from `std.builtin._coroutine`.
The behaviour relied on is pinned by `probes/` (see `probes/README.md`):

- Calling an `__async def` returns an unstarted frame. We install a result slot
  and a completion context `(callback, payload)`; on completion the frame
  writes its result and calls `callback(payload)`.
- `_suspend_async(body)` runs `body(handle)` with the innermost suspended frame
  and then returns control to whoever resumed the coroutine.
- `co.destroy` frees the frame without running destructors of live values, so
  frames are only destroyed after they complete.

Frames are passed around as plain `Int` addresses so the rest of the runtime
never sees `!co.routine`.
"""

from std.builtin._coroutine import (
    AnyCoroutine,
    Coroutine,
    RaisingCoroutine,
    _suspend_async,
    _coro_resume_fn,
)

comptime CompletionFn = def(Int) thin -> None
"""Completion callback installed in root frames; receives the payload."""

comptime NoOrigins = origin_of()._mlir_origin
"""The empty origin set. A coroutine typed `Coroutine[T, NoOrigins]` borrows
nothing from its caller (all arguments were passed by value), so it may
outlive the caller's frame. `spawn` requires this; see docs/ASYNC-ENVELOPE.md."""


struct _Ctx(TrivialRegisterPassable):
    """Layout of a frame's 16-byte completion context."""

    var cb: CompletionFn
    var payload: Int


@always_inline
def _addr_of(h: AnyCoroutine) -> Int:
    var cell = h
    return Pointer(to=cell).unsafe_bitcast[Int]()[]


@always_inline
def _handle_of(addr: Int) -> AnyCoroutine:
    var cell = addr
    return Pointer(to=cell).unsafe_bitcast[AnyCoroutine]()[]


@always_inline
def resume_frame(frame: Int):
    """Resume a suspended (or unstarted) frame until it next suspends or ends.
    """
    _coro_resume_fn(_handle_of(frame))


@always_inline
def destroy_frame(frame: Int):
    """Free a completed frame. Never call this on a frame holding live values.
    """
    __mlir_op.`co.destroy`(_handle_of(frame))


@always_inline
def frame_raised(frame: Int) -> Bool:
    """For a completed raising root: whether it finished by raising."""
    return Bool(
        __mlir_op.`co.get_results`[_type=__mlir_type.i1](_handle_of(frame))
    )


def adopt(
    var coro: Coroutine[...], result_slot: Int, cb: CompletionFn, payload: Int
) -> Int:
    """Take ownership of an unstarted coroutine as a root frame.

    Args:
        coro: The coroutine returned by calling an `__async def`.
        result_slot: Address of uninitialized storage for `coro.type`.
        cb: Called with `payload` when the coroutine completes.
        payload: Opaque value handed to `cb` (the task record address).

    Returns:
        The frame address. The frame has not run yet.
    """
    coro._set_result_slot(
        Pointer[coro.type, MutUntrackedOrigin](unsafe_from_address=result_slot)
    )
    var ctx = coro._get_ctx[_Ctx]()
    ctx[].cb = cb
    ctx[].payload = payload
    return _addr_of(coro^._take_handle())


def adopt_raising(
    var coro: RaisingCoroutine[...],
    result_slot: Int,
    error_slot: Int,
    cb: CompletionFn,
    payload: Int,
) -> Int:
    """Like `adopt`, for `__async def ... raises`. On error the frame writes the
    `Error` to `error_slot` instead of a result; check with `frame_raised`.
    """
    coro._set_result_slot(
        Pointer[coro.type, MutUntrackedOrigin](unsafe_from_address=result_slot),
        Pointer[Error, MutUntrackedOrigin](unsafe_from_address=error_slot),
    )
    var ctx = coro._get_ctx[_Ctx]()
    ctx[].cb = cb
    ctx[].payload = payload
    return _addr_of(coro^._take_handle())


@always_inline
def suspend_into(slot: Pointer[Int, MutUntrackedOrigin]):
    """Suspend the running coroutine, storing its frame address in `slot`.

    Must be (transitively) inlined into a coroutine body; call it from an
    `@always_inline def __await__`. All bookkeeping for the wait has to be done
    before calling this: only the frame address is recorded at suspension.
    """

    @always_inline
    def body(hdl: AnyCoroutine) {var}:
        slot[] = _addr_of(hdl)

    _suspend_async(body)
