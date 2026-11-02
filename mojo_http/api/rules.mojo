"""Defaults and constraints, FastAPI's and Pydantic's, for inputs (`Query`,
`Header`, ...) and for a model's fields (`Field`): what they share."""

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


trait ModelField(Checked):
    """A model's field with a default or constraints: `Field`."""

    comptime Value: Copyable & Deinitable


struct Field[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = LOW, gt: Int = LOW,
    le: Int = HIGH, lt: Int = HIGH, min_length: Int = -1, max_length: Int = -1,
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
    var value: Self.T

    @implicit
    def __init__(out self, var value: Self.T):
        self.value = value^

    def __getitem__(ref self) -> ref [self.value] Self.T:
        return self.value
