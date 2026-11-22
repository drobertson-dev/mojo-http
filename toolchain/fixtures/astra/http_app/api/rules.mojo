# Adapted from mojo-http 5b955c8d4228e6ace001458de6dfb45508b38d9c (mojo_http/api/rules.mojo).
# Choice additions adapted from mojo-http efc4a99; integer choices and maps from a7df516.
# Apache-2.0 WITH LLVM-exception; see licenses/mojo-http.txt.
"""Defaults and constraints, FastAPI's and Pydantic's, for inputs (`Query`,
`Header`, ...) and for a model's fields (`Field`): what they share."""

from std.collections import Dict
from std.ffi import _Global
from std.os import abort

from .regex import Regex

comptime NO_PATTERN = "\x00no pattern"

comptime NO_DEFAULT = "\x00no default"
"""A `default` that isn't one: then the value is required, unless it is an
`Optional` (None)."""
comptime LOW = Int.MIN
"""A lower bound that isn't one."""
comptime HIGH = Int.MAX
"""An upper bound that isn't one."""


trait Checked:
    """A value with FastAPI's `default` and constraints, as its parameters
    say (`Query[Int, default="10", ge=1, le=100]`, `Field[Float64, gt=0]`):
    `ge`, `gt`, `le`, `lt` (integers) for a number; `min_length`,
    `max_length` for a string, in characters. A value that breaks one gets
    Pydantic's error. A default is text, read as the value's type (a
    list's or a model's as JSON)."""

    comptime fallback: StaticString
    comptime at_least: Int
    comptime above: Int
    comptime at_most: Int
    comptime below: Int
    comptime shortest: Int
    comptime longest: Int

    comptime matching: StaticString = NO_PATTERN
    """A string pattern, searched using the native Rust-compatible engine."""
    comptime schema_format: StaticString = ""
    """A form field's `format` in the document (`"password"`)."""


struct _CompiledPattern(Movable):
    var value: Optional[Regex]
    var problem: String

    def __init__(out self, pattern: StringSpan):
        self.value = None
        self.problem = String()
        try:
            self.value = Regex(pattern)
        except e:
            self.problem = String(e)


def _compile_pattern[pattern: StaticString]() -> _CompiledPattern:
    return _CompiledPattern(pattern)


def pattern_refusal[pattern: StaticString]() -> String:
    """Cache the immutable program at route/schema registration, including errors.

    The compiler runtime owns the global until process teardown. Its atomic
    publication makes concurrent first use safe; a losing initializer is
    reclaimed. No caller mutates the published program or keeps mutable state
    there. Search queues belong to the individual invocation.
    """
    comptime G = _Global[
        "http_app.api.regex:" + pattern, _compile_pattern[pattern]
    ]
    try:
        return G.get_or_create_ptr()[].problem.copy()
    except e:
        return String(e)


def matches[pattern: StaticString](text: StringSpan) -> Bool:
    comptime G = _Global[
        "http_app.api.regex:" + pattern, _compile_pattern[pattern]
    ]
    try:
        ref compiled = G.get_or_create_ptr()[]
        if not compiled.value:
            abort(String("http_app.api: invalid pattern: ", compiled.problem))
        return compiled.value.value().search(text)
    except e:
        abort(String("http_app.api: pattern initialization failed: ", e))


def supported_pattern(pattern: StringSpan) -> Bool:
    try:
        _ = Regex(pattern)
        return True
    except:
        return False


def matches(pattern: StringSpan, text: StringSpan) -> Bool:
    """Dynamic-pattern convenience; typed API constraints use the cached overload.
    """
    try:
        return Regex(pattern).search(text)
    except e:
        abort(String("http_app.api: invalid pattern: ", e))


trait ModelField(Checked):
    """A model's field with a default or constraints: `Field`."""

    comptime Value: Copyable & Deinitable


struct Field[
    T: Copyable & Deinitable,
    *,
    default: StaticString = NO_DEFAULT,
    ge: Int = LOW,
    gt: Int = LOW,
    le: Int = HIGH,
    lt: Int = HIGH,
    min_length: Int = -1,
    max_length: Int = -1,
    pattern: StaticString = NO_PATTERN,
](Copyable, ModelField):
    """A model's field with Pydantic's `Field(...)`: a default, constraints,
    or both. Mojo's struct fields can't have defaults, so the field's type
    carries them.

        @fieldwise_init
        struct Product(Copyable):
            var name: Field[String, min_length=1]
            var price: Field[Float64, gt=0]
            var tags: Field[List[String], default="[]"]

    A `Field` is made from its value (`Product("pen", 1.5, tags^)`), and
    the value is `.value`, or `[]`: `p.price[]`. In JSON and the document
    it is the value itself."""

    comptime Value = Self.T
    comptime fallback = Self.default
    comptime at_least = Self.ge
    comptime above = Self.gt
    comptime at_most = Self.le
    comptime below = Self.lt
    comptime shortest = Self.min_length
    comptime longest = Self.max_length
    comptime matching = Self.pattern
    var value: Self.T

    @implicit
    def __init__(out self, var value: Self.T):
        self.value = value^

    def __getitem__(ref self) -> ref[self.value] Self.T:
        return self.value


trait Choice(Copyable):
    """A string from a fixed set: `Enum` (named, as a Python `str` Enum
    class) or `OneOf` (as `Literal`). Another value gets Pydantic's error,
    `enum` or `literal_error`."""

    comptime choice_name: StaticString
    """The document's component name, or "" for an inline one (`OneOf`)."""

    def __init__(out self, var value: String):
        ...

    @staticmethod
    def count() -> Int:
        ...

    @staticmethod
    def choice(i: Int) -> StaticString:
        ...


struct Enum[name: StaticString, *values: StaticString](Choice, Copyable):
    """Python's `class Color(str, Enum)`, as a type.

        comptime Color = Enum["Color", "red", "green", "blue"]

    Its value is `.value`, compared as `color == "red"`. The document has a
    `Color` component listing the values."""

    comptime choice_name = Self.name
    var value: String

    @implicit
    def __init__(out self, var value: String):
        self.value = value^

    @staticmethod
    def count() -> Int:
        comptime assert (
            len(Self.values) > 0
        ), "a string choice needs at least one value"
        return len(Self.values)

    @staticmethod
    def choice(i: Int) -> StaticString:
        comptime for k in range(len(Self.values)):
            if i == k:
                return Self.values[k]
        return ""

    def __eq__(self, other: StringSpan) -> Bool:
        return self.value == other

    def __ne__(self, other: StringSpan) -> Bool:
        return self.value != other


struct OneOf[*values: StaticString](Choice, Copyable):
    """Python's `Literal["s", "m", "l"]` of strings, as a type:
    `var size: OneOf["s", "m", "l"]`. Its value is `.value`, compared as
    `size == "m"`; the document lists the values inline."""

    comptime choice_name = ""
    var value: String

    @implicit
    def __init__(out self, var value: String):
        self.value = value^

    @staticmethod
    def count() -> Int:
        comptime assert (
            len(Self.values) > 0
        ), "a string choice needs at least one value"
        return len(Self.values)

    @staticmethod
    def choice(i: Int) -> StaticString:
        comptime for k in range(len(Self.values)):
            if i == k:
                return Self.values[k]
        return ""

    def __eq__(self, other: StringSpan) -> Bool:
        return self.value == other

    def __ne__(self, other: StringSpan) -> Bool:
        return self.value != other


def is_choice[T: Choice](s: StringSpan) -> Bool:
    """Whether `s` is one of T's values."""
    for i in range(T.count()):
        if s == T.choice(i):
            return True
    return False


def _choice_repr(s: StringSpan) -> String:
    """Quoted display for validation errors, preserving UTF-8 and ASCII escapes.
    """
    var delimiter = '"' if "'" in s and '"' not in s else "'"
    var out = String(delimiter)
    var run = 0
    var p = s.unsafe_ptr()
    comptime HEX = "0123456789abcdef"
    for i in range(s.byte_length()):
        var c = Int(p[unsafe_offset=i])
        if (
            c != 92
            and c != Int(delimiter.unsafe_ptr()[])
            and c >= 32
            and c != 127
        ):
            continue
        out += s[byte=run:i]
        if c == 92 or c == Int(delimiter.unsafe_ptr()[]):
            out += "\\"
            out += s[byte = i : i + 1]
        elif c == 9:
            out += "\\t"
        elif c == 10:
            out += "\\n"
        elif c == 13:
            out += "\\r"
        else:
            out += "\\x"
            out += HEX[byte = c >> 4 : (c >> 4) + 1]
            out += HEX[byte = c & 15 : (c & 15) + 1]
        run = i + 1
    out += s[byte=run:]
    out += delimiter
    return out^


def expected[T: Choice]() -> String:
    """T's values as Pydantic lists them: 'a', 'b' or 'c'."""
    var out = String()
    var n = T.count()
    for i in range(n):
        if i > 0:
            out += " or " if i == n - 1 else ", "
        out += _choice_repr(T.choice(i))
    return out^


trait IntChoice(Copyable):
    """An integer from a fixed set: `IntEnum` (named, as Python's IntEnum)
    or `IntOneOf` (as an integer `Literal`). It is read as an `Int` input
    is (lax: "2", 2.0, true), then must be one of the values; else
    Pydantic's `enum` or `literal_error`."""

    comptime choice_name: StaticString
    """The document's component name, or "" for an inline one (`IntOneOf`)."""

    def __init__(out self, value: Int):
        ...

    @staticmethod
    def count() -> Int:
        ...

    @staticmethod
    def choice(i: Int) -> Int:
        ...


struct IntEnum[name: StaticString, *values: Int](Copyable, IntChoice):
    """Python's `class Priority(IntEnum)`, as a type.

        comptime Priority = IntEnum["Priority", 1, 2, 3]

    Its value is `.value`, compared as `priority == 2`. The document has a
    `Priority` component listing the values."""

    comptime choice_name = Self.name
    var value: Int

    @implicit
    def __init__(out self, value: Int):
        self.value = value

    @staticmethod
    def count() -> Int:
        comptime assert (
            len(Self.values) > 0
        ), "an integer choice needs at least one value"
        return len(Self.values)

    @staticmethod
    def choice(i: Int) -> Int:
        comptime for k in range(len(Self.values)):
            if i == k:
                return Self.values[k]
        return 0

    def __eq__(self, other: Int) -> Bool:
        return self.value == other

    def __ne__(self, other: Int) -> Bool:
        return self.value != other


struct IntOneOf[*values: Int](Copyable, IntChoice):
    """Python's `Literal[1, 2, 3]` of integers, as a type:
    `var level: IntOneOf[1, 2, 3]`. Its value is `.value`; the document
    lists the values inline. Unlike FastAPI's, it takes "2" from a query
    string: Pydantic compares a Literal's string input with its integers,
    so no query string could ever match."""

    comptime choice_name = ""
    var value: Int

    @implicit
    def __init__(out self, value: Int):
        self.value = value

    @staticmethod
    def count() -> Int:
        comptime assert (
            len(Self.values) > 0
        ), "an integer choice needs at least one value"
        return len(Self.values)

    @staticmethod
    def choice(i: Int) -> Int:
        comptime for k in range(len(Self.values)):
            if i == k:
                return Self.values[k]
        return 0

    def __eq__(self, other: Int) -> Bool:
        return self.value == other

    def __ne__(self, other: Int) -> Bool:
        return self.value != other


def is_int_choice[T: IntChoice](v: Int) -> Bool:
    """Whether `v` is one of T's values."""
    for i in range(T.count()):
        if v == T.choice(i):
            return True
    return False


def expected_ints[T: IntChoice]() -> String:
    """T's values as Pydantic lists them: 1, 2 or 3."""
    var out = String()
    var n = T.count()
    for i in range(n):
        if i > 0:
            out += " or " if i == n - 1 else ", "
        out += String(T.choice(i))
    return out^


trait StrMap(Copyable):
    """A JSON object of string keys: `Map`, the one type the JSON codec
    reads as one (it checks, at compile time)."""

    comptime Value: Copyable & Deinitable

    def __init__(out self):
        ...


struct Map[V: Copyable & Deinitable](Copyable, Sized, StrMap):
    """Pydantic's `dict[str, V]`: a JSON object, its values all `V`.

        var scores: Map[Int]
        var tags: Field[Map[List[String]], default="{}"]

    It holds a `Dict[String, V]` (`.items`), with `m["a"]` (the value in
    place, as `Dict`'s; `.copy()` for a copy), `"a" in m` and `len(m)` on
    it, and converts from one. Why not `Dict` itself: Mojo's
    `Dict` doesn't expose its value type to generic code, so the layer
    couldn't decode one without reaching into the standard library's
    internals; `Map` names it. A repeated key keeps its last value; the
    keys keep their order."""

    comptime Value = Self.V
    var items: Dict[String, Self.V]

    def __init__(out self):
        self.items = Dict[String, Self.V]()

    @implicit
    def __init__(out self, var items: Dict[String, Self.V]):
        self.items = items^

    def __getitem__(
        ref self, key: String
    ) raises -> ref[self.items[key]] Self.V:
        """The value of `key`, in place (`m["tags"].append(t)`)."""
        return self.items[key]

    def __setitem__(mut self, var key: String, var value: Self.V):
        self.items[key^] = value^

    def __contains__(self, key: String) -> Bool:
        return key in self.items

    def __len__(self) -> Int:
        return len(self.items)
