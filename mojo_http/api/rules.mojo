"""What the API layer's inputs, models and schemas share: defaults and
constraints (FastAPI's and Pydantic's, for inputs and `Field`), enums
(`Enum`, `OneOf`, `IntEnum`, `IntOneOf`) and string-keyed objects (`Map`)."""

from std.collections import Dict
from std.collections.string.string_span import get_static_string
from std.ffi import _Global

from mojo_http.regex import Regex, compile_regex

comptime NO_PATTERN = "\x00no pattern"
"""A `pattern` that isn't one (`pattern=""` is one: it matches everything)."""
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
    """A string's `pattern`: Pydantic's regular expressions, searched for
    (`matches`). `pattern=""` is a pattern too, matching everything."""
    comptime schema_format: StaticString = ""
    """A form field's `format` in the document (`"password"`)."""


def _compile[p: StaticString]() -> Regex:
    return compile_regex(p)


def matches[pattern: StaticString](text: StringSpan) -> Bool:
    """Whether `text` matches `pattern` as Pydantic's engine does: a
    search (mojo_http/regex/engine.mojo). The pattern is compiled once per
    process, then shared (each pattern its own global)."""
    comptime G = _Global[get_static_string["mojo_http.regex:", pattern](), _compile[pattern]]
    try:
        return G.get_or_create_ptr()[].search(text)
    except:
        return False


def pattern_refusal[pattern: StaticString]() -> String:
    """Why Pydantic would refuse `pattern` at schema build (and so does
    this layer, when the route is added), or ""."""
    comptime G = _Global[get_static_string["mojo_http.regex:", pattern](), _compile[pattern]]
    try:
        ref r = G.get_or_create_ptr()[]
        if r.ok:
            return String()
        return String("too large for this engine: " if r.size else "", r.message)
    except:
        return String("can't compile it")


trait ModelField(Checked):
    """A model's field with a default or constraints: `Field`."""

    comptime Value: Copyable & Deinitable


struct Field[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = LOW, gt: Int = LOW,
    le: Int = HIGH, lt: Int = HIGH, min_length: Int = -1, max_length: Int = -1, pattern: StaticString = NO_PATTERN,
](Copyable, ModelField):
    """A model's field with Pydantic's `Field(...)`: a default, constraints,
    or both. Mojo's struct fields can't have defaults, so the field's type
    carries them:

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

    def __getitem__(ref self) -> ref [self.value] Self.T:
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
    """Python's `class Color(str, Enum)`, as a type:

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


def expected[T: Choice]() -> String:
    """T's values as Pydantic lists them: 'a', 'b' or 'c'."""
    var out = String()
    var n = T.count()
    for i in range(n):
        if i > 0:
            out += " or " if i == n - 1 else ", "
        out += String("'", T.choice(i), "'")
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
    """Python's `class Priority(IntEnum)`, as a type:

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

    def __getitem__(ref self, key: String) raises -> ref [self.items[key]] Self.V:
        """The value of `key`, in place (`m["tags"].append(t)`)."""
        return self.items[key]

    def __setitem__(mut self, var key: String, var value: Self.V):
        self.items[key^] = value^

    def __contains__(self, key: String) -> Bool:
        return key in self.items

    def __len__(self) -> Int:
        return len(self.items)
