"""Version-pinned coroutine boundary. No bundled task scheduler is used.

NativeRoot serves the structured executor; the scoped driver remains a probe
harness. All private coroutine imports and operations belong in this file.
"""

from std.builtin._coroutine import (
    AnyCoroutine,
    Coroutine,
    RaisingCoroutine,
    _coro_resume_fn,
    _coro_destroy_fn,
    _suspend_async,
)
from std.collections import Optional
from std.os import abort
from std.memory.alloc import alloc, dealloc, Layout, Allocation


struct CoroutineControl:
    """Must stay at a fixed address until the root is reclaimed."""

    var continuation: Optional[Continuation]
    var completed: Bool
    var cancelled: Bool

    def __init__(out self):
        self.continuation = None
        self.completed = False
        self.cancelled = False


comptime ControlPtr = Pointer[CoroutineControl, MutUntrackedOrigin]


struct _TaskCompletion(ImplicitlyCopyable):
    var callback: def(ControlPtr) thin -> None
    var control: ControlPtr

    def __init__(out self, control: ControlPtr):
        self.callback = Self.finish
        self.control = control

    @staticmethod
    def finish(control: ControlPtr):
        # Never reclaim here: this runs inside the active resume call.
        control[].completed = True


struct ResultSlot[T: Movable & Deinitable](Movable):
    """Uninitialized storage becomes a live value only after completion."""

    var _storage: Allocation[Self.T]
    var initialized: Bool

    def __init__(out self):
        self._storage = alloc(Layout[Self.T].single())
        self.initialized = False

    def pointer(mut self) -> Pointer[Self.T, MutUntrackedOrigin]:
        return self._storage.unsafe_ptr().unsafe_origin_cast[
            MutUntrackedOrigin
        ]()

    def take(mut self) -> Self.T:
        if not self.initialized:
            abort("result is not initialized or has already been consumed")
        self.initialized = False
        return self._storage.unsafe_ptr().unsafe_take_pointee()

    def __deinit__(deinit self):
        if self.initialized:
            _ = self._storage.unsafe_ptr().unsafe_take_pointee()
        dealloc(self._storage^)


struct NativeRoot(Movable):
    """Unique root owner. The executor must finish it before destruction."""

    var _handle: AnyCoroutine
    var _control: ControlPtr

    def __init__[
        T: Movable & Deinitable
    ](
        out self,
        var coroutine: Coroutine[T, ...],
        control: ControlPtr,
        result: Pointer[T, MutUntrackedOrigin],
    ):
        # Internal unsafe boundary: caller owns ALL captured storage at fixed
        # addresses through completion. The executor accepts owned job objects,
        # puts them on the heap, and only then creates their coroutine.
        coroutine._set_result_slot(result)
        coroutine._get_ctx[_TaskCompletion]()[] = _TaskCompletion(control)
        self._handle = coroutine^._take_handle()
        self._control = control
        control[].continuation = Continuation(self._handle)

    def __deinit__(deinit self):
        if not self._control[].completed:
            abort("attempted to destroy a live coroutine root")
        _coro_destroy_fn(self._handle)


struct NativeAwait:
    """A minimal awaitable for direct bridge probes."""

    var control: ControlPtr
    var should_suspend: Bool

    def __init__(out self, control: ControlPtr, should_suspend: Bool = True):
        self.control = control
        self.should_suspend = should_suspend

    @always_inline
    def __await__(self) -> Bool:
        var control = self.control
        if self.should_suspend:

            def park(handle: AnyCoroutine) {var}:
                if control[].continuation:
                    abort("continuation already registered")
                control[].continuation = Continuation(handle)

            _suspend_async(park)
        return not control[].cancelled


@always_inline
def suspend(control: ControlPtr):
    """Suspend inside a runtime awaitable's always-inlined __await__ method."""
    _ = NativeAwait(control).__await__()


def resume(control: ControlPtr):
    """The caller may reclaim a completed root only after this returns."""
    if control[].completed or not control[].continuation:
        abort("attempted to resume a task that is not suspended")
    var next = control[].continuation.take()
    _coro_resume_fn(next.handle)


struct Continuation(ImplicitlyCopyable):
    var handle: AnyCoroutine

    def __init__(out self, handle: AnyCoroutine):
        self.handle = handle


struct DriverState:
    var next: Optional[Continuation]
    var done: Bool
    var cancelled: Bool
    var suspensions: Int
    var resumes: Int

    def __init__(out self):
        self.next = None
        self.done = False
        self.cancelled = False
        self.suspensions = 0
        self.resumes = 0


struct _Completion(ImplicitlyCopyable):
    var callback: def(Pointer[DriverState, MutUntrackedOrigin]) thin -> None
    var state: Pointer[DriverState, MutUntrackedOrigin]

    def __init__(out self, state: Pointer[DriverState, MutUntrackedOrigin]):
        self.callback = Self.finish
        self.state = state

    @staticmethod
    def finish(state: Pointer[DriverState, MutUntrackedOrigin]):
        state[].done = True


struct Checkpoint:
    """Yield to the driver; the captured handle may be a nested coroutine."""

    var state: Pointer[DriverState, MutUntrackedOrigin]

    def __init__(out self, state: Pointer[DriverState, MutUntrackedOrigin]):
        self.state = state

    @always_inline
    def __await__(self) -> Bool:
        var state = self.state

        def park(handle: AnyCoroutine) {var}:
            if state[].next:
                abort("two continuations parked in the single-task driver")
            state[].next = Continuation(handle)
            state[].suspensions += 1

        _suspend_async(park)
        return not state[].cancelled


def drive(
    var coroutine: Coroutine[Int, ...],
    mut state: DriverState,
    cancel_after: Int = -1,
) -> Int:
    """Run a borrowed coroutine to completion on the calling thread.

    Pass a fresh DriverState. State and result addresses remain stable for this
    call. Cancellation is observed by Checkpoint; it never destroys a suspended
    coroutine. The body must cooperate and use only this suspension protocol.
    """
    var result = 0
    state.done = False
    coroutine._set_result_slot(Pointer(to=result))
    coroutine._get_ctx[_Completion]()[] = _Completion(
        Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    )
    state.next = Continuation(coroutine._handle)
    while not state.done:
        if not state.next:
            abort("coroutine suspended outside the driver protocol")
        if cancel_after >= 0 and state.suspensions >= cancel_after:
            state.cancelled = True
        var next = state.next.value()
        state.next = None
        state.resumes += 1
        _coro_resume_fn(next.handle)
    # Only the completed root is reclaimed here. Await owns nested frames.
    coroutine^._unsafe_force_deinit()
    return result


def drive_raising(
    var coroutine: RaisingCoroutine[Int, ...], mut state: DriverState
) raises -> Int:
    """Probe direct raising roots without the broken 1.1 nested raising await.

    Exactly one of the result/error slots is initialized by the compiler. Take
    only that slot, then free both allocations. Never destruct an empty slot.
    """
    var result_slot = alloc(Layout[Int].single())
    var error_slot = alloc(Layout[Error].single())
    coroutine._set_result_slot(
        result_slot.unsafe_ptr(), error_slot.unsafe_ptr()
    )
    coroutine._get_ctx[_Completion]()[] = _Completion(
        Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    )
    state.done = False
    state.next = Continuation(coroutine._handle)
    while not state.done:
        if not state.next:
            abort("raising coroutine suspended outside the driver protocol")
        var next = state.next.value()
        state.next = None
        state.resumes += 1
        _coro_resume_fn(next.handle)
    var failed: Bool = __mlir_op.`co.get_results`[_type=__mlir_type.i1](
        coroutine._handle
    )
    coroutine^._unsafe_force_deinit()
    if failed:
        var error = error_slot.unsafe_ptr().unsafe_take_pointee()
        dealloc(error_slot^)
        dealloc(result_slot^)
        raise error^
    var result = result_slot.unsafe_ptr().unsafe_take_pointee()
    dealloc(error_slot^)
    dealloc(result_slot^)
    return result
