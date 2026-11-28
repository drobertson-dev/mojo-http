"""Project-owned completion values; independent of fallible coroutine syntax."""

from std.collections import Optional
from std.os import abort


struct RuntimeError(ImplicitlyCopyable):
    var code: Int
    var message: String

    def __init__(out self, code: Int = 0, var message: String = ""):
        self.code = code
        self.message = message^


struct TaskOutcome[T: Movable & Deinitable](Movable):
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
    @no_inline
    def success(var value: Self.T) -> Self:
        var result = Self(Self.SUCCESS, RuntimeError())
        result._value = value^
        return result^

    @staticmethod
    @no_inline
    def failed(code: Int, var message: String) -> Self:
        return Self(Self.FAILED, RuntimeError(code, message^))

    @staticmethod
    @no_inline
    def cancelled() -> Self:
        return Self(Self.CANCELLED, RuntimeError())

    @no_inline
    def is_success(self) -> Bool:
        return self.kind == Self.SUCCESS

    @no_inline
    def take_value(mut self) -> Self.T:
        if not self.is_success() or not self._value:
            abort("TaskOutcome has no unconsumed success value")
        return self._value.take()
