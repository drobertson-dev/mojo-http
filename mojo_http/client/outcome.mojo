"""An outbound call's result: a value, a failure (a code and a message), or
cancellation."""

from std.os import abort


struct RuntimeError(ImplicitlyCopyable):
    var code: Int
    var message: String

    def __init__(out self, code: Int = 0, var message: String = ""):
        self.code = code
        self.message = message^


struct TaskOutcome[T: Movable & Deinitable](Movable):
    """`is_success()`, then `take_value()`; otherwise `kind` is FAILED (see
    `error`) or CANCELLED (compare with the named constants)."""

    comptime SUCCESS = 0
    comptime FAILED = 1
    comptime CANCELLED = 2

    var kind: Int
    var error: RuntimeError
    var _value: Optional[Self.T]

    def __init__(out self, kind: Int, var error: RuntimeError):
        self.kind = kind
        self.error = error^
        self._value = None

    @staticmethod
    def success(var value: Self.T) -> Self:
        var out = Self(Self.SUCCESS, RuntimeError())
        out._value = Optional(value^)
        return out^

    @staticmethod
    def failed(code: Int, var message: String) -> Self:
        return Self(Self.FAILED, RuntimeError(code, message^))

    @staticmethod
    def cancelled() -> Self:
        return Self(Self.CANCELLED, RuntimeError())

    def is_success(self) -> Bool:
        return self.kind == Self.SUCCESS

    def take_value(mut self) -> Self.T:
        """The value of a successful outcome, once (aborts otherwise)."""
        if not self._value:
            abort("TaskOutcome: no value to take")
        return self._value.take()
