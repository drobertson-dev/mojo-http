"""An outbound call's result: a value, a failure (a code and a message), or
cancellation. The names are mojo-native-http's (`runtime/outcome.mojo`), so
application code reads the same on both cores (handoff 55)."""

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort


struct RuntimeError(ImplicitlyCopyable):
    var code: Int
    var message: String

    def __init__(out self, code: Int = 0, var message: String = ""):
        self.code = code
        self.message = message^


struct TaskOutcome[T: Movable & Deinitable](Movable):
    """`is_success()`, then `take_value()`; otherwise `kind` is FAILED (see
    `error`) or CANCELLED.

    The value lives on the heap, behind an `Int`, not in an `Optional`: a
    raising coroutine that awaits one, checks it and raises (`if not
    result.is_success(): raise ...`) doesn't build on Mojo 1.2 when the
    value is a union (examples/outbound_app.mojo's handler)."""

    comptime SUCCESS = 0
    comptime FAILED = 1
    comptime CANCELLED = 2

    var kind: Int
    var error: RuntimeError
    var _value: Int
    """The value's address, or 0."""

    def __init__(out self, kind: Int, var error: RuntimeError):
        self.kind = kind
        self.error = error^
        self._value = 0

    def __init__(out self, *, deinit take: Self):
        self.kind = take.kind
        self.error = take.error^
        self._value = take._value

    def __deinit__(deinit self):
        if self._value != 0:
            var p = Pointer[Self.T, MutUntrackedOrigin](unsafe_from_address=self._value)
            p.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Self.T].single()))

    @staticmethod
    def success(var value: Self.T) -> Self:
        var out = Self(Self.SUCCESS, RuntimeError())
        var p = unsafe_alloc[Self.T](1)
        p.unsafe_write(value^)
        out._value = Int(p)
        return out^

    @staticmethod
    def failed(code: Int, var message: String) -> Self:
        return Self(Self.FAILED, RuntimeError(code, message^))

    @staticmethod
    def cancelled() -> Self:
        return Self(Self.CANCELLED, RuntimeError())

    def is_success(self) -> Bool:
        return self.kind == Self.SUCCESS

    def is_cancelled(self) -> Bool:
        return self.kind == Self.CANCELLED

    def take_value(mut self) -> Self.T:
        """The value of a successful outcome, once (aborts otherwise)."""
        if self._value == 0:
            abort("TaskOutcome: no value to take")
        var p = Pointer[Self.T, MutUntrackedOrigin](unsafe_from_address=self._value)
        var v = p.unsafe_take_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Self.T].single()))
        self._value = 0
        return v^
