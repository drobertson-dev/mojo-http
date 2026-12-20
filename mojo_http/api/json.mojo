"""JSON for the API layer, by compile-time reflection: no schema to write,
no per-type code.

    @fieldwise_init
    struct Item(Copyable):
        var name: String
        var price: Float64
        var tags: List[String]
        var note: Optional[String]

    var s = to_json(item)              # {"name":"pen","price":1.5,"tags":[],"note":null}
    var it = from_json[Item](s)        # raises with FastAPI-style errors

Supported types: `String`, `Int`, `Float64`, `Bool`, `List[T]`,
`Optional[T]`, and structs whose fields are supported types ("models", at
most 64 fields each). `NoneType` encodes as `null`. Anything else is a
compile-time error.

Decoding follows Pydantic's lax mode, as FastAPI's validation does: an
`Int` accepts an integral number, a float with no fractional part, a
numeric string or a boolean; a `Float64` a number, a numeric string or a
boolean; a `Bool` `true`/`false`, 0 or 1, or a string such as "yes" or
"off"; a `String` only a string. A missing `Optional` field is `None`; any
other missing field is an error. Unknown fields are ignored, and when a
field appears twice the last one wins. Every error is collected with its
location (`["body", "tags", 2]`), Pydantic's type and message, and the
input; malformed JSON is one `json_invalid` error at the byte offset.

What a 422 holds is bounded whatever the body's size, since each error
repeats what the client sent: an input longer than `MAX_ECHO` is left out
of its error (the error has no `input`, as Pydantic's without
`include_input`), a Map's key in a location is cut at `MAX_LOC_KEY`, and
`detail_json` writes the errors, in order, that fit in `MAX_DETAIL`.
What is held while a body is decoded is bounded by the same rule
(`JsonReader.room`): of one value's errors, those that would fit if they
came first, and the one after them; past that a list's or a Map's items
are read without their errors or their values being kept.

Encoding is compact (`{"a":1}`), keeps non-ASCII text as UTF-8, and writes
a non-finite float as `null`, so the output is always valid JSON. It
writes bytes (`encode_bytes`, into a `ByteBuf`), not a String: `send_json`
puts a value straight into a response's body, `to_json` copies the bytes
into a String once.

Decoding recurses once per level of the type, and Mojo 1.2 refuses a
model that contains itself (`List[Self]`), so the input can't drive the
recursion deeper than the type. `MAX_DEPTH` guards it should that change:
past it, the input is refused as malformed. Skipped values (unknown
fields) are skipped without recursion.
"""

from std.memory.alloc import unsafe_alloc
from std.memory import pack_bits, unsafe_memcpy
from std.bit import count_trailing_zeros

from mojo_http.http.buffer import ByteBuf, _decimal, _INT_ROOM
from mojo_http.http.server import Response
from std.builtin._format_float import _to_decimal
from std.collections import Array
from std.math import floor
from std.utils.numerics import FPUtils
from std.os import abort
from std.sys import size_of

from .rules import (
    HIGH,
    LOW,
    NO_DEFAULT,
    Choice,
    IntChoice,
    ModelField,
    Map,
    StrMap,
    expected,
    expected_ints,
    is_choice,
    is_int_choice,
    NO_PATTERN,
    matches,
)
from .types import (
    Date,
    DateTime,
    Invalid,
    Time,
    TimeDelta,
    UUID,
    date_from_float,
    date_from_int,
    date_from_text,
    date_past_64_bits,
    datetime_from_float,
    datetime_from_int,
    datetime_from_text,
    datetime_past_64_bits,
    time_from_float,
    time_from_int,
    time_from_text,
    time_past_64_bits,
    timedelta_from_float,
    timedelta_from_int,
    timedelta_from_text,
    timedelta_past_64_bits,
    uuid_from_text,
)

comptime K_OTHER = 0
comptime K_STRING = 1
comptime K_INT = 2
comptime K_FLOAT = 3
comptime K_BOOL = 4
comptime K_LIST = 5
comptime K_OPTIONAL = 6
comptime K_NONE = 7
comptime K_MODEL = 8
comptime K_FIELD = 9
comptime K_CHOICE = 10
comptime K_INT_CHOICE = 11
comptime K_MAP = 12
comptime K_DATE = 13
comptime K_DATETIME = 14
comptime K_UUID = 15
comptime K_WRITABLE = 16
comptime K_FLATTEN = 17
comptime K_TIME = 18
comptime K_TIMEDELTA = 19
comptime K_DICT = 20
"""A `Dict[String, V]` itself: read and written as `Map[V]` is."""

comptime MAX_DEPTH = 256
"""Nesting levels `decode` follows (Python's own JSON decoder stops near
1000)."""

comptime MAX_ECHO = 4096
"""The bytes of input an error repeats: a longer input is left out of its
error. (A missing field's input is the whole object, once per field.)"""

comptime MAX_LOC_KEY = 256
"""The bytes of a Map's key a location shows; a longer key is cut there,
with `...` after it."""

comptime MAX_DETAIL = 256 * 1024
"""The bytes of a 422's body: the errors that fit, in order. Without it a
body of small bad items was answered with forty times its size."""


comptime _DictEntries[T: Iterable] = reflect[T.IteratorType[ImmAnyOrigin]].field_types()[0]
"""For a `Dict`, the iterator over its entries. The standard library gives
generic code no name for a Dict's value type, so the codec finds it where the
Dict keeps it: the iterator over its keys (what `Iterable` names) holds the
iterator over its entries, and an entry's fields are its hash, its key and
its value. Every use ends in a comparison of the Dict with
`Dict[String, V]` for the type found (`_string_dict`, which `kind` asserts),
so a standard library laid out otherwise fails to compile; it cannot read
the wrong type."""


def _string_dict[T: Iterable]() -> Bool:
    """Whether `T` is `Dict[String, V]` with the default hasher, for a `V`
    the codec can hold; evaluated at compile time."""
    comptime EI = _DictEntries[T]
    comptime if conforms_to(EI, Iterator):
        comptime V = reflect[EI.Element].field_types()[2]
        comptime if conforms_to(V, Copyable & Deinitable):
            return T == Dict[String, V]
    return False


def kind[T: AnyType]() -> Int:
    """How the API layer treats `T` (one of the `K_*` values); evaluated at
    compile time."""
    comptime name = reflect[T].name()
    comptime base = reflect[T].base_name()
    comptime if name == "String":
        return K_STRING
    elif name == "SIMD[DType.int, 1]":
        return K_INT
    elif name == "SIMD[DType.float64, 1]":
        return K_FLOAT
    elif name == "Bool":
        return K_BOOL
    elif name == "std.builtin.none.NoneType":
        return K_NONE
    elif conforms_to(T, JsonWritable):
        return K_WRITABLE
    elif conforms_to(T, Flattened):
        return K_FLATTEN
    elif base == "List" and conforms_to(T, Iterable):
        return K_LIST
    elif base == "Optional" and conforms_to(T, Iterable):
        return K_OPTIONAL
    elif conforms_to(T, ModelField):
        return K_FIELD
    elif conforms_to(T, Choice):
        return K_CHOICE
    elif conforms_to(T, IntChoice):
        return K_INT_CHOICE
    elif name == reflect[Date].name():
        return K_DATE
    elif name == reflect[DateTime].name():
        return K_DATETIME
    elif name == reflect[UUID].name():
        return K_UUID
    elif name == reflect[Time].name():
        return K_TIME
    elif name == reflect[TimeDelta].name():
        return K_TIMEDELTA
    elif conforms_to(T, StrMap):
        # The codec reads and writes a Map's own layout: the trait names the
        # value type, but another StrMap could be laid out otherwise.
        comptime assert T == Map[T.Value], "mojo_http.api: Map is the one StrMap the JSON codec reads"
        return K_MAP
    elif base == "Dict" and conforms_to(T, Iterable):
        comptime assert _string_dict[T](), "mojo_http.api: a Dict the JSON codec reads is Dict[String, V] (string keys, the default hasher, V Copyable)"
        return K_DICT
    elif reflect[T].is_struct() and not name.startswith("SIMD["):
        return K_MODEL
    return K_OTHER


# ------------------------------------------------------------- raw memory


@always_inline
def _digit_at(p: Int, n: Int, i: Int) -> Bool:
    return i < n and _b(p, i) >= 0x30 and _b(p, i) <= 0x39


def _b(addr: Int, i: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[unsafe_offset=i])


@always_inline
def span(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    """A view of `n` bytes at `addr` (valid UTF-8, the caller's word)."""
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
            length=n,
        )
    )


@always_inline
def put[T: Movable](addr: Int, var v: T):
    """Initialize the T at `addr` (uninitialized memory) with `v`."""
    Pointer[T, MutUntrackedOrigin](unsafe_from_address=addr).unsafe_write(v^)


def drop[T: AnyType](addr: Int):
    """Destroy the T at `addr`, leaving the memory uninitialized."""
    comptime if conforms_to(T, Deinitable):
        Pointer[T, MutUntrackedOrigin](unsafe_from_address=addr).unsafe_deinit_pointee()


def zero[T: AnyType](addr: Int):
    """Initialize the T at `addr` with its empty value: "", 0, False, an
    empty list, None, or a model of empty values."""
    comptime K = kind[T]()
    comptime if K == K_STRING:
        put(addr, String())
    elif K == K_INT:
        put(addr, 0)
    elif K == K_FLOAT:
        put(addr, Float64(0))
    elif K == K_BOOL:
        put(addr, False)
    elif K == K_NONE:
        put(addr, None)
    elif K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            put(addr, List[E]())
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            put(addr, Optional[E](None))
    elif K == K_FIELD and conforms_to(T, ModelField):
        zero[T.Value](addr + reflect[T].field_offset[index=0]())
    elif K == K_CHOICE and conforms_to(T, Choice):
        put(addr, T(String()))
    elif K == K_INT_CHOICE and conforms_to(T, IntChoice):
        put(addr, T(0))
    elif K == K_MAP and conforms_to(T, StrMap):
        put(addr, T())
    elif K == K_DICT and conforms_to(T, Iterable):
        comptime EI = _DictEntries[T]
        comptime if conforms_to(EI, Iterator):
            comptime V = reflect[EI.Element].field_types()[2]
            comptime if conforms_to(V, Copyable & Deinitable):
                put(addr, Dict[String, V]())
    elif K == K_DATE:
        put(addr, Date(1970, 1, 1))
    elif K == K_DATETIME:
        put(addr, DateTime(1970, 1, 1))
    elif K == K_UUID:
        put(addr, UUID(0, 0))
    elif K == K_TIME:
        put(addr, Time(0, 0))
    elif K == K_TIMEDELTA:
        put(addr, TimeDelta())
    elif K == K_MODEL:
        comptime types = reflect[T].field_types()
        comptime for f in range(reflect[T].field_count()):
            zero[types[f]](addr + reflect[T].field_offset[index=f]())
    else:
        comptime assert False, "mojo_http.api: unsupported type (String, Int, Float64, Bool, Date, DateTime, Time, TimeDelta, UUID, List, Optional or a model)"


# --------------------------------------------------------------- encoding


def write_string(s: StringSpan, mut out: String):
    """`s` as a JSON string: quotes, backslashes and control characters
    escaped, everything else as is (UTF-8)."""
    var p = Int(s.unsafe_ptr())
    var n = s.byte_length()
    out += '"'
    var run = 0
    for i in range(n):
        var c = _b(p, i)
        if c >= 0x20 and c != 0x22 and c != 0x5C:
            continue
        out += span(p + run, i - run)
        if c == 0x22:
            out += '\\"'
        elif c == 0x5C:
            out += "\\\\"
        elif c == 0x0A:
            out += "\\n"
        elif c == 0x0D:
            out += "\\r"
        elif c == 0x09:
            out += "\\t"
        elif c == 0x08:
            out += "\\b"
        elif c == 0x0C:
            out += "\\f"
        else:
            out += "\\u00"
            out += chr((c >> 4) + 0x30)
            out += chr((c & 15) + (0x30 if (c & 15) < 10 else 0x57))
        run = i + 1
    out += span(p + run, n - run)
    out += '"'


def quote(s: StringSpan) -> String:
    var out = String()
    write_string(s, out)
    return out^


trait JsonWritable:
    """A type that writes its own JSON (encoding only), as serde's custom
    `Serialize` or Pydantic's model serializer: for output built from data
    held elsewhere, without copying it into a model first. `encode_bytes`
    and `encode_fields_bytes` help write it."""

    def write_json(self, mut out: ByteBuf):
        ...


trait Flattened:
    """What `encode_fields_bytes` looks for in a model's fields: `Flatten`."""

    comptime Fields: AnyType

    def fields_addr(self) -> Int:
        ...


struct Flatten[T: AnyType](Flattened, ImplicitlyCopyable, Movable):
    """A model's fields written in among those of the model holding this, under no name
    of their own (serde's `#[serde(flatten)]`), from where the model is: a response that
    is an item and a computed field copies nothing of the item. Encoding only. It refers to
    the model by address, which keeps nothing alive: Mojo destroys a local after its last
    use, so one needs a use after the encoding (`_ = model^`)."""

    comptime Fields = Self.T

    var addr: Int

    def __init__(out self, ref model: Self.T):
        self.addr = Int(Pointer(to=model))

    def fields_addr(self) -> Int:
        return self.addr


struct RawJson(ImplicitlyCopyable, JsonWritable, Movable):
    """Text that is already JSON, written as it is: a Postgres `jsonb` or `numeric` column
    as the server sent it, say. Nothing checks it, so it isn't for text a client sent. It
    refers to the text by address, which keeps nothing alive: what holds the text needs a
    use after the encoding (`_ = rows^`)."""

    var addr: Int
    var len: Int

    def __init__(out self, text: StringSpan):
        self.addr = Int(text.unsafe_ptr())
        self.len = text.byte_length()

    def write_json(self, mut out: ByteBuf):
        out.append(self.addr, self.len)


@always_inline
def _specials(w: UInt64) -> UInt64:
    """The top bit of each of the eight bytes of `w` that is a control byte,
    " or \\ (the zero-byte test for the two, the less-than test for the
    rest; bytes from 0x80 have their top bit set and pass). A byte above
    one that is flagged may be flagged too, by the borrow; the lowest
    flagged is the first such byte."""
    comptime ONES: UInt64 = 0x0101010101010101
    comptime HIGH: UInt64 = 0x8080808080808080
    var q = w ^ (ONES * 0x22)
    var b = w ^ (ONES * 0x5C)
    var hit = ((q - ONES) & ~q) | ((b - ONES) & ~b) | ((w - ONES * 0x20) & ~w)
    return hit & HIGH


@always_inline
def _load64(addr: Int) -> UInt64:
    return Pointer[UInt64, ImmUntrackedOrigin](unsafe_from_address=addr)[]


@always_inline
def _store8(addr: Int, v: Int):
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)[] = UInt8(v)


@always_inline
def _plain_pair[width: Int](s: StringSpan, d: MutPointer[UInt8, ...]) -> Bool:
    """For width <= n <= 2 * width, check and copy as two possibly
    overlapping loads. Even a substring at the end of a page is safe."""
    var last = s.byte_length() - width
    var a = s.unsafe_ptr().unsafe_load[width=width]()
    var b = s.unsafe_ptr().unsafe_load[width=width](last)
    var v = a.join(b)
    if (v.lt(32) | v.eq(34) | v.eq(92)).reduce_or():
        return False
    d.unsafe_store(1, a)
    d.unsafe_store(1 + last, b)
    return True


comptime _SHORT = 16


@always_inline
def _quoted(s: StringSpan, d: MutPointer[UInt8, ...]) -> Bool:
    """Write a string of at most 16 bytes in quotes into n + 2 bytes
    of space. On an escape leave the space untouched."""
    var n = s.byte_length()
    if n >= 8:
        if not _plain_pair[8](s, d):
            return False
    elif n >= 4:
        if not _plain_pair[4](s, d):
            return False
    elif n >= 2:
        if not _plain_pair[2](s, d):
            return False
    elif n == 1:
        var c = s.unsafe_ptr()[]
        if c < 32 or c == 34 or c == 92:
            return False
        d[unsafe_offset=1] = c
    d[] = 34
    d[unsafe_offset=n + 1] = 34
    return True


@always_inline
def write_string_bytes(s: StringSpan, mut out: ByteBuf):
    """Append a JSON string. Short plain strings need only one check
    for special characters, in line at the call site."""
    if s.byte_length() <= _SHORT:
        out.reserve(s.byte_length() + 2)
    _emit_string[0](s, out)


@always_inline
def _emit_string[suffix: Int](s: StringSpan, mut out: ByteBuf):
    """For a short string the caller has reserved n + 2 bytes, followed
    by `suffix` bytes for any more fields in the same run. A longer string
    or an escape may eat into that room or move the buffer altogether."""
    if s.byte_length() <= _SHORT and _quoted(s, out.unsafe_tail()):
        out.end += s.byte_length() + 2
        return
    _write_string_rest(s, out)
    comptime if suffix > 0:
        out.reserve(suffix)


@always_inline
def _escape(c: UInt8, mut out: ByteBuf):
    """An escape takes two or six bytes. The caller reserves six."""
    var q = out.unsafe_tail()
    q[] = 0x5C
    if c == 0x22 or c == 0x5C:
        q[unsafe_offset=1] = c
    elif c == 0x0A:
        q[unsafe_offset=1] = 0x6E  # n
    elif c == 0x0D:
        q[unsafe_offset=1] = 0x72  # r
    elif c == 0x09:
        q[unsafe_offset=1] = 0x74  # t
    elif c == 0x08:
        q[unsafe_offset=1] = 0x62  # b
    elif c == 0x0C:
        q[unsafe_offset=1] = 0x66  # f
    else:
        q[unsafe_offset=1] = 0x75  # u00xx
        q[unsafe_offset=2] = 0x30
        q[unsafe_offset=3] = 0x30
        q[unsafe_offset=4] = (c >> 4) + 0x30
        q[unsafe_offset=5] = (c & 15) + UInt8(0x30 if (c & 15) < 10 else 0x57)
        out.end += 6
        return
    out.end += 2


@no_inline
def _write_string_rest(s: StringSpan, mut out: ByteBuf):
    """A longer string or one known to need escaping. Keep room for the
    remaining input and the closing quote. A special byte can add up to
    five more bytes, so only then can the buffer need to grow again."""
    var n = s.byte_length()
    out.reserve(n + 2)
    out.unsafe_tail()[] = 0x22
    out.end += 1
    var i = 0
    while i < n:
        if n - i >= 16:
            var v = s.unsafe_ptr().unsafe_load[width=16](i)
            var hit = Int(pack_bits(v.lt(32) | v.eq(34) | v.eq(92)))
            # Publish only the plain prefix. A following escape overwrites
            # the first special byte, and any bytes past it are still free.
            out.unsafe_tail().unsafe_store(v)
            if hit == 0:
                # A partial last block can overlap this clean block.
                var take = 16
                if n - i > 16 and n - i < 32:
                    take = n - i - 16
                i += take
                out.end += take
                continue
            var prefix = Int(count_trailing_zeros(hit))
            i += prefix
            out.end += prefix
        var c = s.unsafe_ptr()[unsafe_offset=i]
        if c < 32 or c == 34 or c == 92:
            out.reserve(n - i + 6)
            _escape(c, out)
        else:
            out.unsafe_tail()[] = c
            out.end += 1
        i += 1
    out.unsafe_tail()[] = 0x22
    out.end += 1


def _append_text[V: Writable](v: V, mut out: ByteBuf):
    """`v`'s text, in quotes: a date, a time or a UUID has nothing to escape."""
    out.append_str(String('"', v, '"'))


def _encode_dict[V: Copyable & Deinitable](ref d: Dict[String, V], mut out: ByteBuf):
    """A `Map`'s or a `Dict`'s entries as a JSON object, in the order they
    were put in."""
    out.append_byte(0x7B)  # {
    var first = True
    for entry in d.items():
        if not first:
            out.append_byte(0x2C)  # ,
        first = False
        write_string_bytes(entry.key, out)
        out.append_byte(0x3A)  # :
        encode_bytes(entry.value, out)
    out.append_byte(0x7D)  # }


@always_inline
def _emit_bool(v: Bool, mut out: ByteBuf):
    """Write into five bytes of reserved space."""
    # Both spellings fit the same store. Leave the extra space after
    # true for the next byte of output.
    var p = "falsetrue ".ptr()
    unsafe_memcpy(dest=out.unsafe_tail(), src=p.unsafe_offset(5 * Int(v)), count=5)
    out.end += 5 - Int(v)


@always_inline
def encode_bytes[T: AnyType](ref v: T, mut out: ByteBuf):
    """Append `v` as JSON to `out`.

    A string, an integer and a Bool are written here, where they're asked for. Every
    other type has a function of its own (`_encode_value`), so a model costs one call
    and its plain fields none: `out` goes to a function field by field and comes back
    the same way, which is most of what a short string or a number would cost."""
    comptime K = kind[T]()
    comptime if K == K_STRING:
        write_string_bytes(rebind[String](v), out)
    elif K == K_INT:
        out.append_int(rebind[Int](v))
    elif K == K_BOOL:
        out.reserve(5)
        _emit_bool(rebind[Bool](v), out)
    else:
        _encode_value(v, out)


@always_inline
def _string_list[suffix: Int](ref lst: List[String], mut out: ByteBuf):
    """Write each short string and its separator with one space check.
    Leave room for the closing bracket and the caller's remaining fields,
    including after the general writer grows or compacts the buffer."""
    var lead: UInt8 = 0x5B  # [
    if not lst:
        out.reserve(2 + suffix)
        out.unsafe_tail()[] = lead
        out.end += 1
    for s in lst:
        var n = s.byte_length()
        # The opening bracket takes the first comma's place.
        if n <= _SHORT and out.writable() >= n + 4 + suffix and _quoted(s, out.unsafe_tail().unsafe_offset(1)):
            out.unsafe_tail()[] = lead
            out.end += n + 3
        else:
            out.append_byte(lead)
            _write_string_rest(s, out)
            out.reserve(1 + suffix)
        lead = 0x2C  # ,
    out.unsafe_tail()[] = 0x5D  # ]
    out.end += 1


def _encode_value[T: AnyType](ref v: T, mut out: ByteBuf):
    """`encode_bytes` for the types it doesn't write in place."""
    comptime K = kind[T]()
    var a = Int(Pointer(to=v))
    comptime if K == K_FLOAT:
        var f = Pointer[Float64, ImmUntrackedOrigin](unsafe_from_address=a)[]
        if f == f and f - f == 0:
            if f == floor(f) and f > -1e15 and f < 1e15 and (f != 0.0 or 1.0 / f > 0.0):
                # Integral: Python's repr is the integer and ".0".
                out.append_int(Int(f))
                out.append_str(".0")
            else:
                out.reserve(32)
                out.end += _float_chars(f, out.ptr() + out.end)
        else:
            out.append_str("null")  # NaN and the infinities have no JSON form
    elif K == K_NONE:
        out.append_str("null")
    elif T == List[String]:
        _string_list[0](rebind[List[String]](v), out)
    elif K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            ref lst = rebind[List[E]](v)
            out.append_byte(0x5B)  # [
            for i in range(len(lst)):
                if i > 0:
                    out.append_byte(0x2C)  # ,
                encode_bytes(lst[i], out)
            out.append_byte(0x5D)  # ]
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var o = Pointer[Optional[E], ImmUntrackedOrigin](unsafe_from_address=a)
            if o[]:
                encode_bytes(o[].value(), out)
            else:
                out.append_str("null")
    elif K == K_WRITABLE and conforms_to(T, JsonWritable):
        v.write_json(out)
    elif K == K_FLATTEN and conforms_to(T, Flattened):
        out.append_byte(0x7B)  # {
        encode_fields_bytes(Pointer[T.Fields, ImmUntrackedOrigin](unsafe_from_address=v.fields_addr())[], out)
        out.append_byte(0x7D)  # }
    elif K == K_FIELD and conforms_to(T, ModelField):
        encode_bytes(reflect[T].field_ref[0](v), out)
    elif K == K_CHOICE and conforms_to(T, Choice):
        encode_bytes(reflect[T].field_ref[0](v), out)
    elif K == K_INT_CHOICE and conforms_to(T, IntChoice):
        encode_bytes(reflect[T].field_ref[0](v), out)
    elif K == K_DATE:
        _append_text(Pointer[Date, ImmUntrackedOrigin](unsafe_from_address=a)[], out)
    elif K == K_DATETIME:
        _append_text(Pointer[DateTime, ImmUntrackedOrigin](unsafe_from_address=a)[], out)
    elif K == K_UUID:
        _append_text(Pointer[UUID, ImmUntrackedOrigin](unsafe_from_address=a)[], out)
    elif K == K_TIME:
        _append_text(Pointer[Time, ImmUntrackedOrigin](unsafe_from_address=a)[], out)
    elif K == K_TIMEDELTA:
        _append_text(Pointer[TimeDelta, ImmUntrackedOrigin](unsafe_from_address=a)[], out)
    elif K == K_MAP and conforms_to(T, StrMap):
        # T is Map[T.Value] (`kind` checks it).
        _encode_dict(Pointer[Map[T.Value], ImmUntrackedOrigin](unsafe_from_address=a)[].items, out)
    elif K == K_DICT and conforms_to(T, Iterable):
        comptime EI = _DictEntries[T]
        comptime if conforms_to(EI, Iterator):
            comptime V = reflect[EI.Element].field_types()[2]
            comptime if conforms_to(V, Copyable & Deinitable):
                _encode_dict(Pointer[Dict[String, V], ImmUntrackedOrigin](unsafe_from_address=a)[], out)
    elif K == K_MODEL:
        out.reserve(2 + _fields_room[T, 0]())
        _object[T, 0](v, out)
    else:
        comptime assert False, "mojo_http.api: unsupported type (String, Int, Float64, Bool, Date, DateTime, Time, TimeDelta, UUID, List, Optional or a model)"


def _key_room[first: Bool, name: StaticString]() -> Int:
    """The identifier with its quotes, a colon and any leading comma."""
    return name.byte_length() + (3 if first else 4)


def _value_room[T: AnyType]() -> Int:
    """Count scalar and nested model bytes. Unbounded fields will
    reserve their own space and restore the suffix before returning."""
    comptime K = kind[T]()
    comptime if K == K_INT:
        return _INT_ROOM
    elif K == K_BOOL:
        return 5
    elif K == K_STRING:
        return _SHORT + 2
    elif K == K_MODEL:
        return 2 + _fields_room[T, 0]()
    elif conforms_to(T, Flattened):
        # A flattened member contributes its fields even if the wrapper
        # also has a standalone JsonWritable implementation.
        comptime assert kind[T.Fields]() == K_MODEL, "mojo_http.api: encode_fields_bytes takes a model"
        comptime assert reflect[T.Fields].field_count() > 0, "mojo_http.api: Flatten of a model with no fields"
        return _fields_room[T.Fields, 0]()
    else:
        return 0


def _fields_room[T: AnyType, f: Int]() -> Int:
    comptime if f >= reflect[T].field_count():
        return 0
    else:
        comptime names = reflect[T].field_names()
        comptime FT = reflect[T].field_types()[f]
        comptime key = Int(f > 0) if conforms_to(FT, Flattened) else _key_room[f == 0, names[f]]()
        return key + _value_room[FT]() + _fields_room[T, f + 1]()


def _key[first: Bool, name: StaticString, width: Int]() -> Array[UInt8, width]:
    comptime n = _key_room[first, name]()
    comptime lead = 1 if first else 2
    comptime assert width >= n
    # The punctuation around a member name is fixed by the model.
    # Build the whole token at compile time.
    var key = Array[UInt8, width](fill=0)
    comptime if not first:
        key[0] = 0x2C
    key[lead - 1] = 0x22
    for i in range(name.byte_length()):
        key[lead + i] = name.as_bytes()[i]
    key[n - 2] = 0x22
    key[n - 1] = 0x3A
    return key^


@always_inline
def _append_key[first: Bool, name: StaticString, reserved: Bool = False, tail: Int = 0](mut out: ByteBuf):
    comptime n = _key_room[first, name]()
    comptime if not reserved:
        out.reserve(n)
    # Round a short key up to one store only if its value and any
    # following fields have that much room reserved. The next writer
    # overwrites the padding, which is never committed.
    comptime end = 8 if n <= 8 else (16 if n <= 16 else n)
    comptime width = end if reserved and n + tail >= end else n
    var key = materialize[_key[first, name, width]()]()
    unsafe_memcpy(dest=out.unsafe_tail(), src=key.unsafe_ptr(), count=width)
    out.end += n


@always_inline
def _object[T: AnyType, suffix: Int](ref v: T, mut out: ByteBuf):
    out.unsafe_tail()[] = 0x7B
    out.end += 1
    _members[T, suffix + 1](v, out)
    out.unsafe_tail()[] = 0x7D
    out.end += 1


@always_inline
def _members[T: AnyType, suffix: Int](ref v: T, mut out: ByteBuf):
    """The caller reserved _fields_room[T, 0]() + suffix bytes. Carry
    the room for all following fields and closing braces across calls
    that can grow or compact the buffer."""
    comptime names = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    comptime for f in range(reflect[T].field_count()):
        comptime FT = types[f]
        comptime tail = suffix + _fields_room[T, f + 1]()
        comptime K = kind[FT]()
        ref field = reflect[T].field_ref[f](v)
        comptime if conforms_to(FT, Flattened):
            comptime if f > 0:
                out.unsafe_tail()[] = 0x2C  # ,
                out.end += 1
            _members[FT.Fields, tail](Pointer[FT.Fields, ImmUntrackedOrigin](unsafe_from_address=field.fields_addr())[], out)
        else:
            _append_key[f == 0, names[f], True, _value_room[FT]() + tail](out)
            comptime if K == K_INT:
                var n = _decimal(out.unsafe_tail(), rebind[Int](field))
                out.end += n
            elif K == K_STRING:
                _emit_string[tail](rebind[String](field), out)
            elif K == K_BOOL:
                _emit_bool(rebind[Bool](field), out)
            elif K == K_MODEL:
                _object[FT, tail](field, out)
            elif FT == List[String]:
                _string_list[tail](rebind[List[String]](field), out)
            else:
                encode_bytes(field, out)
                comptime if tail > 0:
                    out.reserve(tail)


@always_inline
def encode_fields_bytes[T: AnyType](ref v: T, mut out: ByteBuf):
    """A model's fields as `encode_bytes` writes them, without the braces
    (`"a":1,"b":2`) for a `JsonWritable` that adds fields of its own."""
    comptime assert kind[T]() == K_MODEL, "mojo_http.api: encode_fields_bytes takes a model"
    comptime room = _fields_room[T, 0]()
    comptime if room > 0:
        out.reserve(room)
    _members[T, 0](v, out)


struct Unfiltered(Copyable):
    """A route's `ResponseModel` when it has none: what `handle` returns is
    what is sent."""

    def __init__(out self):
        pass


def encode_as[To: AnyType, From: AnyType](ref v: From, mut out: ByteBuf):
    """Append `v` as JSON in the shape of `To` (FastAPI's `response_model`):
    `To`'s fields, each from `From`'s field of the same name, so what
    `From` has beyond them is left out. A model inside is narrowed the same
    way, in a list or an Optional too; any other field has the same type
    on both sides. `model_gap` says, when the route is added, what `From`
    lacks."""
    comptime KT = kind[To]()
    comptime KF = kind[From]()
    comptime if reflect[To].name() == reflect[From].name():
        encode_bytes(v, out)
    elif KF == K_FIELD and conforms_to(From, ModelField):
        comptime inner = reflect[From].field_types()
        encode_as[To, inner[0]](reflect[From].field_ref[0](v), out)
    elif KT == K_FIELD and conforms_to(To, ModelField):
        encode_as[To.Value, From](v, out)
    elif KT == K_LIST and KF == K_LIST and conforms_to(To, Iterable) and conforms_to(From, Iterable):
        comptime ET = To.IteratorType[ImmAnyOrigin].Element
        comptime EF = From.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(EF, Copyable):
            var lst = Pointer[List[EF], ImmUntrackedOrigin](unsafe_from_address=Int(Pointer(to=v)))
            out.append_byte(0x5B)  # [
            for i in range(len(lst[])):
                if i > 0:
                    out.append_byte(0x2C)  # ,
                encode_as[ET, EF](lst[][i], out)
            out.append_byte(0x5D)  # ]
    elif KT == K_OPTIONAL and KF == K_OPTIONAL and conforms_to(To, Iterable) and conforms_to(From, Iterable):
        comptime ET = To.IteratorType[ImmAnyOrigin].Element
        comptime EF = From.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(EF, Copyable):
            var o = Pointer[Optional[EF], ImmUntrackedOrigin](unsafe_from_address=Int(Pointer(to=v)))
            if o[]:
                encode_as[ET, EF](o[].value(), out)
            else:
                out.append_str("null")
    elif KT == K_OPTIONAL and conforms_to(To, Iterable):
        # The model allows None where the value always is one.
        encode_as[To.IteratorType[ImmAnyOrigin].Element, From](v, out)
    elif KT == K_MODEL and KF == K_MODEL:
        comptime tnames = reflect[To].field_names()
        comptime ttypes = reflect[To].field_types()
        comptime fnames = reflect[From].field_names()
        comptime ftypes = reflect[From].field_types()
        out.append_byte(0x7B)  # {
        comptime for t in range(reflect[To].field_count()):
            comptime assert not conforms_to(ttypes[t], Flattened), "mojo_http.api: a response model has no Flatten field"
            comptime for f in range(reflect[From].field_count()):
                comptime if tnames[t] == fnames[f]:
                    _append_key[t == 0, tnames[t]](out)
                    encode_as[ttypes[t], ftypes[f]](reflect[From].field_ref[f](v), out)
        out.append_byte(0x7D)  # }
    else:
        comptime assert False, "mojo_http.api: a response model's field has its source's type, or narrows a model (in a List or an Optional too)"


def model_gap[To: AnyType, From: AnyType](mut why: String, at: StringSpan = ""):
    """What a response model asks for that the value doesn't have: `why`
    gets the first field of `To` (its path, `address.city`) that `From` has
    none of that name for. Empty: none."""
    comptime KT = kind[To]()
    comptime KF = kind[From]()
    comptime if reflect[To].name() == reflect[From].name():
        pass
    elif KF == K_FIELD and conforms_to(From, ModelField):
        model_gap[To, From.Value](why, at)
    elif KT == K_FIELD and conforms_to(To, ModelField):
        model_gap[To.Value, From](why, at)
    elif (KT == K_LIST and KF == K_LIST or KT == K_OPTIONAL and KF == K_OPTIONAL) and conforms_to(To, Iterable) and conforms_to(From, Iterable):
        model_gap[To.IteratorType[ImmAnyOrigin].Element, From.IteratorType[ImmAnyOrigin].Element](why, at)
    elif KT == K_OPTIONAL and conforms_to(To, Iterable):
        model_gap[To.IteratorType[ImmAnyOrigin].Element, From](why, at)
    elif KT == K_MODEL and KF == K_MODEL:
        comptime tnames = reflect[To].field_names()
        comptime ttypes = reflect[To].field_types()
        comptime fnames = reflect[From].field_names()
        comptime ftypes = reflect[From].field_types()
        comptime for t in range(reflect[To].field_count()):
            var name = materialize[tnames[t]]()
            var path = String(at, "." if at.byte_length() > 0 else "", name)
            var found = False
            comptime for f in range(reflect[From].field_count()):
                comptime if tnames[t] == fnames[f]:
                    found = True
                    if why.byte_length() == 0:
                        model_gap[ttypes[t], ftypes[f]](why, path)
            if not found and why.byte_length() == 0:
                why = path.copy()


def send_json_as[To: AnyType, From: AnyType](res: Response, ref v: From):
    """`send_json`, in the shape of `To` (`encode_as`)."""
    res.header("Content-Type", "application/json")
    var b = res._body_buffer()
    if b == 0:
        return
    var body = Pointer[ByteBuf, MutUntrackedOrigin](unsafe_from_address=b)
    body[].clear()
    encode_as[To, From](v, body[])
    res._body_written()


def send_json[T: AnyType](res: Response, ref v: T):
    """Answer with `v` as JSON (Content-Type application/json), encoded
    straight into the response's body: no String, no copy."""
    res.header("Content-Type", "application/json")
    var b = res._body_buffer()
    if b == 0:
        return
    var body = Pointer[ByteBuf, MutUntrackedOrigin](unsafe_from_address=b)
    body[].clear()
    encode_bytes(v, body[])
    res._body_written()


def encode[T: AnyType](ref v: T, mut out: String):
    """Append `v` as JSON to `out`: `encode_bytes`, as text."""
    var b = ByteBuf(256)
    encode_bytes(v, b)
    out += span(b.read_ptr(), b.readable())
    _ = b^  # alive until copied (rule 8)


def write_float(f: Float64, mut out: String):
    """`f` (finite) as Python's repr writes it: `_float_chars`, as text."""
    var room = Array[UInt8, 32](uninitialized=True)
    var p = Int(room.unsafe_ptr())
    out += span(p, _float_chars(f, p))
    _ = room^  # alive until copied (rule 8)


def _float_chars(f: Float64, d: Int) -> Int:
    """`f` (finite) as Python's repr writes it, at `d`, which has room for
    32 bytes; the bytes written. The digits are the standard library's
    (Dragonbox: the shortest that read back as `f`, the closest of them
    when several do, the even one of two as close; the toolchain's patch
    0026 makes its ties right), laid out as repr does: positional from
    10^-4 to under 10^16, with ".0" at least, else d.ddde±XX."""
    var sig = FPUtils.get_mantissa_uint(f)
    var exp = FPUtils.get_exponent_biased(f)
    var k = 0
    if FPUtils.get_sign(f):
        _store8(d, 0x2D)  # -
        k = 1
    if sig == 0 and exp == 0:
        _store8(d + k, 0x30)  # 0.0
        _store8(d + k + 1, 0x2E)
        _store8(d + k + 2, 0x30)
        return k + 3
    _to_decimal[DType.float64](sig, exp)
    while sig % 10 == 0:
        sig //= 10
        exp += 1
    var n = 0
    var t = sig
    while t != 0:
        t //= 10
        n += 1
    var x = exp + n - 1  # the power of ten of the first digit
    var scientific = x < -4 or x >= 16
    var at = k  # where the first digit goes
    var split = n  # the digits before a point among them (n: none)
    if scientific:
        split = 1 if n > 1 else n
    elif x < 0:
        _store8(d + k, 0x30)  # 0.
        _store8(d + k + 1, 0x2E)
        for z in range(-x - 1):
            _store8(d + k + 2 + z, 0x30)
        at = k + 1 - x
    elif n > x + 1:
        split = x + 1
    # The digits, last first, one place further on after the point.
    var v = sig
    var i = n - 1
    while i >= 0:
        _store8(d + at + i + (1 if i >= split else 0), 0x30 + Int(v % 10))
        v //= 10
        i -= 1
    var end = at + n
    if split < n:
        _store8(d + at + split, 0x2E)
        end += 1
    if scientific:
        var ax = -x if x < 0 else x
        _store8(d + end, 0x65)  # e
        _store8(d + end + 1, 0x2D if x < 0 else 0x2B)
        end += 2
        if ax >= 100:
            _store8(d + end, 0x30 + ax // 100)
            end += 1
        _store8(d + end, 0x30 + (ax // 10) % 10)
        _store8(d + end + 1, 0x30 + ax % 10)
        end += 2
    elif x >= 0 and n <= x + 1:
        for z in range(x + 1 - n):
            _store8(d + end + z, 0x30)
        end += x + 1 - n
        _store8(d + end, 0x2E)  # .0
        _store8(d + end + 1, 0x30)
        end += 2
    return end


def to_json[T: AnyType](ref v: T) -> String:
    var b = ByteBuf(256)
    encode_bytes(v, b)
    var out = String(span(b.read_ptr(), b.readable()))
    _ = b^  # alive until copied: its address is all the String had (rule 8)
    return out^


# --------------------------------------------------------------- decoding


def error_json(type: StringSpan, loc: StringSpan, msg: StringSpan, input: StringSpan) -> String:
    """One validation error, as FastAPI writes it; without its input when
    that is longer than MAX_ECHO."""
    if input.byte_length() > MAX_ECHO:
        return String('{"type":"', type, '","loc":[', loc, '],"msg":"', msg, '"}')
    return String('{"type":"', type, '","loc":[', loc, '],"msg":"', msg, '","input":', input, "}")


def error_ctx(type: StringSpan, loc: StringSpan, msg: StringSpan, input: StringSpan, ctx: StringSpan) -> String:
    """One validation error with its context (a constraint's bound)."""
    if input.byte_length() > MAX_ECHO:
        return String('{"type":"', type, '","loc":[', loc, '],"msg":"', msg, '","ctx":{', ctx, "}}")
    return String('{"type":"', type, '","loc":[', loc, '],"msg":"', msg, '","input":', input, ',"ctx":{', ctx, "}}")


def bound_error(type: StringSpan, words: StringSpan, key: StringSpan, b: Int, float: Bool, loc: StringSpan, input: StringSpan) -> String:
    """A number past one of its bounds: Pydantic's error (the bound as an
    integer in the message, as the value's type in the context)."""
    var shown = String(Float64(b)) if float else String(b)
    return error_ctx(type, loc, String("Input should be ", words, " ", b), input, String('"', key, '":', shown))


def length_error(short: Bool, n: Int, loc: StringSpan, input: StringSpan) -> String:
    """A string shorter or longer than its bounds: Pydantic's error."""
    var s = "" if n == 1 else "s"
    if short:
        return error_ctx("string_too_short", loc, String("String should have at least ", n, " character", s), input, String('"min_length":', n))
    return error_ctx("string_too_long", loc, String("String should have at most ", n, " character", s), input, String('"max_length":', n))


def pattern_error(pattern: StringSpan, loc: StringSpan, input: StringSpan) -> String:
    """A string that doesn't match its pattern: Pydantic's error."""
    var msg = quote(String("String should match pattern '", pattern, "'"))
    return error_ctx("string_pattern_mismatch", loc, msg[byte = 1 : msg.byte_length() - 1], input, String('"pattern":', quote(pattern)))


def choice_error[T: Choice](loc: StringSpan, input: StringSpan) -> String:
    """A value that isn't one of T's: Pydantic's `enum` error for a named
    choice (an Enum class), `literal_error` for an inline one (Literal)."""
    var want = expected[T]()
    var type: StaticString = "enum" if T.choice_name.byte_length() > 0 else "literal_error"
    return error_ctx(type, loc, String("Input should be ", want), input, String('"expected":', quote(want)))


def int_choice_error[T: IntChoice](loc: StringSpan, input: StringSpan) -> String:
    """A value that isn't one of T's integers: `enum` for an IntEnum,
    `literal_error` for an IntOneOf."""
    var want = expected_ints[T]()
    var type: StaticString = "enum" if T.choice_name.byte_length() > 0 else "literal_error"
    return error_ctx(type, loc, String("Input should be ", want), input, String('"expected":', quote(want)))


def invalid_error(why: Invalid, loc: StringSpan, input: StringSpan) -> String:
    """A date's, datetime's, time's, timedelta's or UUID's error: a parsing
    error has the parser's words as its context."""
    if why.detail.byte_length() > 0:
        var msg = quote(why.message())
        return error_ctx(why.type, loc, msg[byte = 1 : msg.byte_length() - 1], input, String('"error":', quote(why.detail)))
    return error_json(why.type, loc, why.message(), input)


def list_length_error(short: Bool, bound: Int, actual: Int, loc: StringSpan, input: StringSpan) -> String:
    """A list shorter or longer than its bounds: Pydantic's error."""
    var s = "" if bound == 1 else "s"
    if short:
        return error_ctx(
            "too_short", loc, String("List should have at least ", bound, " item", s, " after validation, not ", actual), input,
            String('"field_type":"List","min_length":', bound, ',"actual_length":', actual),
        )
    return error_ctx(
        "too_long", loc, String("List should have at most ", bound, " item", s, " after validation, not ", actual), input,
        String('"field_type":"List","max_length":', bound, ',"actual_length":', actual),
    )


def chars(s: StringSpan) -> Int:
    """The characters (code points) of UTF-8 text."""
    var n = 0
    for b in s.as_bytes():
        if (b & 0xC0) != 0x80:
            n += 1
    return n


def _check_field[FT: ModelField, V: AnyType](mut r: JsonReader, addr: Int, start: Int):
    """FT's constraints on the V just decoded, without an error, at `addr`
    from the input at `start`."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            ref o = Pointer[Optional[E], ImmUntrackedOrigin](unsafe_from_address=addr)[]
            if o:
                _check_field[FT, E](r, Int(Pointer(to=o.value())), start)
    elif K == K_INT or K == K_FLOAT:
        comptime float = K == K_FLOAT
        var f = Pointer[Float64, ImmUntrackedOrigin](unsafe_from_address=addr)[] if float else Float64(0)
        var i = 0 if float else Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=addr)[]
        var loc = r.loc()
        var input = r.raw(start)
        comptime if FT.above != LOW:
            if (f <= Float64(FT.above)) if float else (i <= FT.above):
                r.keep(bound_error("greater_than", "greater than", "gt", FT.above, float, loc, input))
                return
        comptime if FT.at_least != LOW:
            if (f < Float64(FT.at_least)) if float else (i < FT.at_least):
                r.keep(bound_error("greater_than_equal", "greater than or equal to", "ge", FT.at_least, float, loc, input))
                return
        comptime if FT.below != HIGH:
            if (f >= Float64(FT.below)) if float else (i >= FT.below):
                r.keep(bound_error("less_than", "less than", "lt", FT.below, float, loc, input))
                return
        comptime if FT.at_most != HIGH:
            if (f > Float64(FT.at_most)) if float else (i > FT.at_most):
                r.keep(bound_error("less_than_equal", "less than or equal to", "le", FT.at_most, float, loc, input))
                return
    elif K == K_STRING:
        var n = chars(Pointer[String, ImmUntrackedOrigin](unsafe_from_address=addr)[])
        comptime if FT.shortest >= 0:
            if n < FT.shortest:
                r.keep(length_error(True, FT.shortest, r.loc(), r.raw(start)))
                return
        comptime if FT.longest >= 0:
            if n > FT.longest:
                r.keep(length_error(False, FT.longest, r.loc(), r.raw(start)))
                return
        comptime if FT.matching != NO_PATTERN:
            if not matches[FT.matching](Pointer[String, ImmUntrackedOrigin](unsafe_from_address=addr)[]):
                r.keep(pattern_error(FT.matching, r.loc(), r.raw(start)))
    elif K == K_LIST and conforms_to(V, Iterable):
        # A list's `min_length` and `max_length` count its items.
        comptime E = V.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var n = len(Pointer[List[E], ImmUntrackedOrigin](unsafe_from_address=addr)[])
            comptime if FT.shortest >= 0:
                if n < FT.shortest:
                    r.keep(list_length_error(True, FT.shortest, n, r.loc(), r.raw(start)))
                    return
            comptime if FT.longest >= 0:
                if n > FT.longest:
                    r.keep(list_length_error(False, FT.longest, n, r.loc(), r.raw(start)))


def _list_over[FT: ModelField, V: AnyType](addr: Int, unkept: Int) -> Int:
    """The length of the list at `addr` (an Optional's, if it has one)
    when it is past FT's `max_length`, else -1. `unkept`: items of it that
    were read and not kept (`JsonReader.unkept`)."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            ref o = Pointer[Optional[E], ImmUntrackedOrigin](unsafe_from_address=addr)[]
            if o:
                return _list_over[FT, E](Int(Pointer(to=o.value())), unkept)
        return -1
    elif K == K_LIST and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var n = len(Pointer[List[E], ImmUntrackedOrigin](unsafe_from_address=addr)[]) + unkept
            return n if n > FT.longest else -1
        return -1
    else:
        return -1


def _field_default[FT: ModelField](addr: Int):
    """Initialize a Field with its default: a string field's is the string
    itself, any other's is JSON. One that doesn't decode is a mistake in the
    program, which stops."""
    comptime V = FT.Value
    var va = addr + reflect[FT].field_offset[index=0]()
    comptime if kind[V]() == K_STRING:
        put(va, String(FT.fallback))
    else:
        var r = JsonReader(FT.fallback)
        decode[V](r, va)
        r.finish()
        if r.fatal or len(r.errors) > 0:
            abort(String("mojo_http.api: a Field's default isn't a valid ", reflect[V].name(), " in JSON: ", FT.fallback))


def detail_json(errors: List[String], room: Int = MAX_DETAIL) -> String:
    """The 422 body: `{"detail":[...]}`, of at most MAX_DETAIL bytes: the
    errors that fit, in order. (What `JsonReader` holds while it decodes
    is worked out from this rule: `JsonReader.room`. `room` is for the
    tests that compare the two.)"""
    var out = String('{"detail":[')
    for i in range(len(errors)):
        if out.byte_length() + errors[i].byte_length() + 3 > room:
            break
        if i > 0:
            out += ","
        out += errors[i]
    out += "]}"
    return out^


def parse_int(s: StringSpan) -> Optional[Int]:
    """A decimal integer with an optional sign, nothing else; None if
    malformed or beyond 64 bits."""
    var p = Int(s.unsafe_ptr())
    var n = s.byte_length()
    var i = 0
    var neg = False
    if n > 0 and (_b(p, 0) == 0x2D or _b(p, 0) == 0x2B):
        neg = _b(p, 0) == 0x2D
        i = 1
    if i >= n:
        return None
    var limit = UInt64(9223372036854775807) + UInt64(1 if neg else 0)
    var v = UInt64(0)
    while i < n:
        var d = _b(p, i) - 0x30
        if d < 0 or d > 9:
            return None
        if v > (limit - UInt64(d)) // 10:
            return None
        v = v * 10 + UInt64(d)
        i += 1
    if neg:
        if v == UInt64(9223372036854775807) + 1:
            return -9223372036854775807 - 1
        return -Int(v)
    return Int(v)


comptime INT_OK = 0
comptime INT_PARSING = 1
comptime INT_SIZE = 2


def _trim(s: StringSpan) -> StringSpan[s.origin]:
    """`s` without the whitespace around it, as Rust's `trim` (Unicode's
    White_Space; not U+001C-U+001F) and so Pydantic strip it."""
    var b = s.as_bytes()
    var i = 0
    var j = len(b)
    while i < j:
        var w = _white(b, i)
        if w == 0:
            break
        i += w
    while j > i:
        var k = j - 1
        while k > i and b[k] >= 0x80 and b[k] < 0xC0:
            k -= 1
        if _white(b, k) != j - k:
            break
        j = k
    return s[byte=i:j]


def _white(b: Span[UInt8, _], i: Int) -> Int:
    """The length of the white space character at `i`, or 0."""
    var c = Int(b[i])
    if c == 0x20 or (c >= 0x09 and c <= 0x0D):
        return 1
    if c == 0xC2 and i + 1 < len(b) and (b[i + 1] == 0x85 or b[i + 1] == 0xA0):
        return 2
    if c == 0xE1 and i + 2 < len(b) and b[i + 1] == 0x9A and b[i + 2] == 0x80:
        return 3  # U+1680
    if c == 0xE2 and i + 2 < len(b):
        var d = Int(b[i + 1])
        var e = Int(b[i + 2])
        if d == 0x80 and ((e >= 0x80 and e <= 0x8A) or e == 0xA8 or e == 0xA9 or e == 0xAF):
            return 3  # U+2000-200A, U+2028, U+2029, U+202F
        if d == 0x81 and e == 0x9F:
            return 3  # U+205F
    if c == 0xE3 and i + 2 < len(b) and b[i + 1] == 0x80 and b[i + 2] == 0x80:
        return 3  # U+3000
    return 0


def _digits_underscored(b: Span[UInt8, _], mut out: String) -> Bool:
    """ASCII digits, single underscores between them (Pydantic's rule), into
    `out` without the underscores."""
    if len(b) == 0 or b[0] == 0x5F or b[len(b) - 1] == 0x5F:
        return False
    for k in range(len(b)):
        var c = b[k]
        if c == 0x5F:
            if b[k - 1] == 0x5F:
                return False
            continue
        if c < 0x30 or c > 0x39:
            return False
        out += chr(Int(c))
    return True


def int_text(s: StringSpan, mut v: Int) -> Int:
    """An integer from text, as Pydantic reads one: white space around it, a
    sign, ASCII digits with single underscores between them, and maybe a
    "." and zeros (no underscores there). INT_OK, INT_PARSING, or INT_SIZE
    past 64 bits (Pydantic's integers are unbounded: past 4300 digits)."""
    var t = _trim(s)
    var b = t.as_bytes()
    var end = len(b)
    for k in range(len(b)):
        if b[k] == 0x2E:
            if k + 1 >= len(b):
                return INT_PARSING  # "2."
            for j in range(k + 1, len(b)):
                if b[j] != 0x30:
                    return INT_PARSING
            end = k
            break
    var i = 0
    var sign = String()
    if end > 0 and (b[0] == 0x2D or b[0] == 0x2B):
        sign = "-" if b[0] == 0x2D else ""
        i = 1
    var digits = String()
    if not _digits_underscored(b[i:end], digits):
        return INT_PARSING
    var n = parse_int(String(sign, digits))
    if not n:
        return INT_SIZE
    v = n.value()
    return INT_OK


def _rust_float(t: StringSpan) -> Optional[Float64]:
    """Rust's `f64::from_str`: a sign, inf, infinity or nan in any case, or
    digits, a fraction and an exponent (one digit at least before it). No
    white space, no underscores."""
    var b = t.as_bytes()
    var i = 0
    var neg = False
    if len(b) > 0 and (b[0] == 0x2D or b[0] == 0x2B):
        neg = b[0] == 0x2D
        i = 1
    var word = String(t[byte=i:]).lower()
    if word == "inf" or word == "infinity":
        return -Float64.max * 10 if neg else Float64.max * 10
    if word == "nan":
        return Float64(0) / Float64(0)
    var digits = 0
    while i < len(b) and b[i] >= 0x30 and b[i] <= 0x39:
        i += 1
        digits += 1
    if i < len(b) and b[i] == 0x2E:
        i += 1
        while i < len(b) and b[i] >= 0x30 and b[i] <= 0x39:
            i += 1
            digits += 1
    if digits == 0:
        return None
    if i < len(b) and (b[i] == 0x65 or b[i] == 0x45):
        i += 1
        if i < len(b) and (b[i] == 0x2B or b[i] == 0x2D):
            i += 1
        var e = 0
        while i < len(b) and b[i] >= 0x30 and b[i] <= 0x39:
            i += 1
            e += 1
        if e == 0:
            return None
    if i != len(b):
        return None
    return parse_float(t)


def float_text(s: StringSpan) -> Optional[Float64]:
    """A number from text, as Pydantic reads one (pydantic-core's
    `str_as_float`): Rust's float syntax, white space around it allowed;
    else the text with its underscores taken out (none first or last, no
    two together), and then no white space."""
    var f = _rust_float(_trim(s))
    if f:
        return f
    var b = s.as_bytes()
    if len(b) == 0 or b[0] == 0x5F or b[len(b) - 1] == 0x5F or "_" not in s or "__" in s:
        return None
    return _rust_float(String(s).replace("_", ""))


def int_of_float(f: Float64, mut v: Int) -> Int:
    """A JSON float as Pydantic makes it an integer: 0, or 1 for a fraction
    (int_from_float), 2 past 64 bits (int_parsing_size), 3 not finite
    (finite_number)."""
    if f != f or f - f != f - f:
        return 3
    if f != floor(f):
        return 1
    if f >= 9.2233720368547758e18 or f <= -9.2233720368547758e18:
        return 2
    v = Int(f)
    return 0


def is_integer_text(s: StringSpan) -> Bool:
    """A sign and digits only: an integer, if one too large for 64 bits."""
    var b = s.as_bytes()
    var i = 1 if len(b) > 1 and (b[0] == 0x2D or b[0] == 0x2B) else 0
    if i >= len(b):
        return False
    while i < len(b):
        if b[i] < 0x30 or b[i] > 0x39:
            return False
        i += 1
    return True


def parse_float(s: StringSpan) -> Optional[Float64]:
    if s.byte_length() == 0:
        return None
    try:
        return atof(s)
    except:
        return None


def parse_bool(s: StringSpan) -> Optional[Bool]:
    """Pydantic's words: 1/0, true/false, t/f, yes/no, y/n, on/off (any
    case)."""
    var l = String(s).lower()
    if l == "1" or l == "true" or l == "t" or l == "yes" or l == "y" or l == "on":
        return True
    if l == "0" or l == "false" or l == "f" or l == "no" or l == "n" or l == "off":
        return False
    return None


struct JsonReader(Movable):
    """A cursor over JSON text, with the location stack and the errors
    found so far. `decode` reads values through it."""

    var _p: Int
    var _n: Int
    var i: Int
    var fatal: Bool
    """Malformed JSON: decoding stops, and only `json_invalid` is reported."""
    var fatal_at: Int
    var reason: String
    var errors: List[String]
    var _loc: List[Int]
    """The location, two ints per part: a name's address and length (field
    names are static strings), or -1 and an index. Turned into JSON only
    for an error."""
    var depth: Int
    var steps: Int
    """What forgetting a repeated key's errors and putting a model's errors
    in field order has cost: errors looked at. A count for the tests: it
    follows the errors, not their square."""
    var room: Int
    """The bytes of errors worth holding for one value: what a 422 has
    room for (MAX_DETAIL). `detail_json` writes the errors that fit, in
    order, and stops at the first that doesn't; so of the errors of one
    value (a list's, a Map's, a model's), which stay together and in their
    order whatever happens around them, only those that would fit if they
    came first can be written, and the first that wouldn't is where the
    writing stops at the latest. Those are kept and the rest are not:
    the answer is the same, and what is held while a body is decoded
    follows its type, not its size. (A test may set it higher.)"""
    var quiet: Bool
    """A list or a Map being decoded has all the errors worth holding:
    what its remaining items say is not recorded (they are still read: the
    JSON may yet be malformed)."""
    var unkept: Int
    """Items of the list decoded last that were read while `quiet`, and so
    not kept: a value read then is never used (its request fails, or the
    value goes with the errors that made the reader quiet), but a list's
    length is, by the error for one past its `max_length`."""
    var aside: Int
    """Errors a Map being decoded holds outside `errors`, by key."""
    var most: Int
    """The most errors held at once while decoding. A count for the tests:
    it has a bound that the body's size doesn't move."""

    def __init__(out self, text: StringSpan, root: StaticString = ""):
        """`root`: the first part of every location ("body"), if any."""
        self._p = Int(text.unsafe_ptr())
        self._n = text.byte_length()
        self.i = 0
        self.fatal = False
        self.fatal_at = 0
        self.reason = String()
        self.errors = List[String]()
        self._loc = List[Int]()
        self.depth = 0
        self.steps = 0
        self.room = MAX_DETAIL
        self.quiet = False
        self.unkept = 0
        self.aside = 0
        self.most = 0
        if root.byte_length() > 0:
            self.push(root)

    # ------------------------------------------------------- positions

    @always_inline
    def peek(self) -> Int:
        return _b(self._p, self.i) if self.i < self._n else -1

    @always_inline
    def ws(mut self):
        while self.i < self._n:
            var c = _b(self._p, self.i)
            if c != 0x20 and c != 0x0A and c != 0x0D and c != 0x09:
                return
            self.i += 1

    def raw(self, start: Int) -> StringSpan[ImmUntrackedOrigin]:
        """The text from `start` to the cursor: the input of an error."""
        return span(self._p + start, self.i - start)

    def fail(mut self, reason: StringSpan):
        if not self.fatal:
            self.fatal = True
            self.fatal_at = self.i
            self.reason = String(reason)

    def finish(mut self):
        """After the top-level value: only whitespace may follow."""
        self.ws()
        if self.i < self._n:
            self.fail("Extra data")

    # ---------------------------------------------------------- errors

    @always_inline
    def push(mut self, name: StaticString):
        self._loc.append(Int(name.unsafe_ptr()))
        self._loc.append(name.byte_length())

    @always_inline
    def push_key(mut self, addr: Int, n: Int):
        """An object's key (a Map's): its text must outlive the push."""
        self._loc.append(addr)
        self._loc.append(n)

    @always_inline
    def push(mut self, index: Int):
        self._loc.append(-1)
        self._loc.append(index)

    @always_inline
    def pop(mut self):
        self._loc.resize(len(self._loc) - 2, 0)

    def loc(self) -> String:
        var out = String()
        for k in range(0, len(self._loc), 2):
            if k > 0:
                out += ","
            if self._loc[k] < 0:
                out += String(self._loc[k + 1])
            elif self._loc[k + 1] <= MAX_LOC_KEY:
                write_string(span(self._loc[k], self._loc[k + 1]), out)
            else:
                # A Map's key, as long as the client likes and repeated in
                # every error under it: its first characters.
                var n = MAX_LOC_KEY
                while n > 0 and _b(self._loc[k], n) & 0xC0 == 0x80:
                    n -= 1
                write_string(String(span(self._loc[k], n), "..."), out)
        return out^

    def keep(mut self, var e: String):
        """Record an error, unless nothing more is being recorded."""
        if not self.quiet:
            self.errors.append(e^)
            if len(self.errors) + self.aside > self.most:
                self.most = len(self.errors) + self.aside

    def fits(self, before: Int, n: Int) -> Bool:
        """Whether an error of `n` bytes can be written after `before`
        bytes of errors (`detail_json`'s own test, without the commas)."""
        return 11 + before + n + 3 <= self.room

    def settle(mut self, start: Int, before: Int) -> Int:
        """The errors from `start` on follow `before` bytes of errors of the
        same value. Those that fit are counted (the new total is returned);
        the first that doesn't is kept, since it is where the answer stops,
        the ones after it go, and the reader is `quiet` from here."""
        var sum = before
        for k in range(start, len(self.errors)):
            var n = self.errors[k].byte_length()
            if not self.fits(sum, n):
                self.errors.shrink(k + 1)
                self.quiet = True
                return sum
            sum += n
        return sum

    def trim(mut self, start: Int):
        """A value's errors, from `start`, are complete and in their order:
        those that can't be written are let go (`settle`, without going
        quiet: what comes next may belong before them)."""
        if self.quiet:
            return
        _ = self.settle(start, 0)
        self.quiet = False

    def error(mut self, type: StringSpan, msg: StringSpan, start: Int):
        """A value from `start` to the cursor has the wrong type."""
        if not self.fatal and not self.quiet:
            self.keep(error_json(type, self.loc(), msg, self.raw(start)))

    def missing(mut self, name: StringSpan, start: Int):
        """The object from `start` to the cursor lacks field `name`."""
        if not self.fatal and not self.quiet:
            var loc = self.loc()
            if loc.byte_length() > 0:
                loc += ","
            loc += quote(name)
            self.keep(error_json("missing", loc, "Field required", self.raw(start)))

    def invalid(self) -> String:
        """The one error of malformed JSON (after `fail`), as FastAPI
        reports it: the location ends with the byte offset."""
        var loc = self.loc()
        if loc.byte_length() > 0:
            loc += ","
        # Python's position counts characters, not bytes.
        var chars = 0
        for k in range(self.fatal_at):
            var c = _b(self._p, k)
            if c < 0x80 or c >= 0xC0:
                chars += 1
        loc += String(chars)
        var e = String('{"type":"json_invalid","loc":[', loc, '],"msg":"JSON decode error","input":{},"ctx":{"error":')
        e += quote(self.reason)
        e += "}}"
        return e^

    def detail(self) -> String:
        """All the errors, as the 422 body."""
        if self.fatal:
            var one = List[String]()
            one.append(self.invalid())
            return detail_json(one)
        return detail_json(self.errors)

    # ---------------------------------------------------------- tokens

    def word(mut self, w: StringSpan) -> Bool:
        """Consume the literal `w` (true, false, null) if it is next."""
        var n = w.byte_length()
        if self.i + n > self._n:
            return False
        var q = Int(w.unsafe_ptr())
        for k in range(n):
            if _b(self._p, self.i + k) != _b(q, k):
                return False
        self.i += n
        return True

    def number(mut self) -> Int:
        """Consume a number: 1 if integral in form, 2 with a fraction or an
        exponent, 0 (and fail) if malformed."""
        var start = self.i
        if self.peek() == 0x2D:
            self.i += 1
        var c = self.peek()
        if c == 0x30:
            self.i += 1
        elif c >= 0x31 and c <= 0x39:
            while self.peek() >= 0x30 and self.peek() <= 0x39:
                self.i += 1
        else:
            self.i = start
            self.fail("Expecting value")
            return 0
        # Python's NUMBER_RE: a fraction or an exponent only when whole ("1."
        # is the number 1, and then a "." where a delimiter should be).
        var form = 1
        if self.peek() == 0x2E and _digit_at(self._p, self._n, self.i + 1):
            self.i += 1
            while self.peek() >= 0x30 and self.peek() <= 0x39:
                self.i += 1
            form = 2
        if self.peek() == 0x65 or self.peek() == 0x45:
            var e = self.i + 1
            if e < self._n and (_b(self._p, e) == 0x2B or _b(self._p, e) == 0x2D):
                e += 1
            if _digit_at(self._p, self._n, e):
                self.i = e
                while self.peek() >= 0x30 and self.peek() <= 0x39:
                    self.i += 1
                form = 2
        return form

    def _hex4(mut self) -> Int:
        """Four hex digits after `\\u`; -1 if malformed."""
        if self.i + 4 > self._n:
            return -1
        var v = 0
        for k in range(4):
            var c = _b(self._p, self.i + k)
            var d: Int
            if c >= 0x30 and c <= 0x39:
                d = c - 0x30
            elif c >= 0x61 and c <= 0x66:
                d = c - 0x61 + 10
            elif c >= 0x41 and c <= 0x46:
                d = c - 0x41 + 10
            else:
                return -1
            v = v * 16 + d
        self.i += 4
        return v

    def escape(mut self) -> Int:
        """At a backslash inside a string: the code point it stands for (an
        unpaired surrogate as U+FFFD), past it; -1, failed, if malformed."""
        var at = self.i
        self.i += 1
        var c = self.peek()
        self.i += 1
        if c == 0x22 or c == 0x5C or c == 0x2F:
            return c
        if c == 0x62:
            return 0x08
        if c == 0x66:
            return 0x0C
        if c == 0x6E:
            return 0x0A
        if c == 0x72:
            return 0x0D
        if c == 0x74:
            return 0x09
        if c == 0x75:
            var cp = self._hex4()
            if cp < 0:
                self.i = at + 1  # (Python's position: the "u")
                self.fail("Invalid \\uXXXX escape")
                return -1
            if cp >= 0xD800 and cp <= 0xDBFF:
                # A high surrogate: a low one should follow.
                var back = self.i
                if self.word("\\u"):
                    var lo = self._hex4()
                    if lo >= 0xDC00 and lo <= 0xDFFF:
                        return 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                    self.i = back
                return 0xFFFD
            if cp >= 0xDC00 and cp <= 0xDFFF:
                return 0xFFFD  # a lone low surrogate has no UTF-8 form
            return cp
        self.i = at
        self.fail("Invalid \\escape")
        return -1

    def _escape(mut self, mut out: String) -> Bool:
        """At a backslash inside a string: append what it stands for."""
        var cp = self.escape()
        if cp < 0:
            return False
        out += chr(cp)
        return True

    def string(mut self) -> String:
        """At a quote: the decoded string ("" and failed if malformed)."""
        var start = self.i
        self.i += 1
        var run = self.i
        var out = String()
        while self.i < self._n:
            var c = _b(self._p, self.i)
            if c == 0x22:
                out += span(self._p + run, self.i - run)
                self.i += 1
                return out^
            if c == 0x5C:
                out += span(self._p + run, self.i - run)
                if self.i + 1 >= self._n:
                    break  # a backslash last: unterminated, as Python says
                if not self._escape(out):
                    return String()
                run = self.i
                continue
            if c < 0x20:
                self.fail("Invalid control character at")
                return String()
            self.i += 1
        self.i = start
        self.fail("Unterminated string starting at")
        return String()

    def _skip_string(mut self) -> Bool:
        var start = self.i
        self.i += 1
        while self.i < self._n:
            var c = _b(self._p, self.i)
            if c == 0x22:
                self.i += 1
                return True
            if c == 0x5C:
                if self.i + 1 >= self._n:
                    break  # a backslash last: unterminated, as Python says
                var sink = String()
                if not self._escape(sink):
                    return False
                continue
            if c < 0x20:
                self.fail("Invalid control character at")
                return False
            self.i += 1
        self.i = start
        self.fail("Unterminated string starting at")
        return False

    def _key(mut self) -> Bool:
        """After `{` or `,` in an object: a key and its colon."""
        self.ws()
        if self.peek() != 0x22:
            self.fail("Expecting property name enclosed in double quotes")
            return False
        if not self._skip_string():
            return False
        self.ws()
        if self.peek() != 0x3A:
            self.fail("Expecting ':' delimiter")
            return False
        self.i += 1
        return True

    def skip(mut self):
        """Consume one value of any shape, checking its syntax. Iterative,
        so deep nesting can't exhaust the stack."""
        var open = List[UInt8]()  # the containers we are in: '{' or '['
        while True:
            # A value is next.
            self.ws()
            var c = self.peek()
            if c == 0x7B or c == 0x5B:
                self.i += 1
                self.ws()
                var close = 0x7D if c == 0x7B else 0x5D
                if self.peek() == close:
                    self.i += 1
                else:
                    open.append(UInt8(c))
                    if c == 0x7B and not self._key():
                        return
                    continue
            elif c == 0x22:
                if not self._skip_string():
                    return
            elif c == 0x74:
                if not self.word("true"):
                    self.fail("Expecting value")
                    return
            elif c == 0x66:
                if not self.word("false"):
                    self.fail("Expecting value")
                    return
            elif c == 0x6E:
                if not self.word("null"):
                    self.fail("Expecting value")
                    return
            elif self.number() == 0:
                return
            # After a value: close containers until one continues.
            while len(open) > 0:
                self.ws()
                var d = self.peek()
                var top = Int(open[len(open) - 1])
                if d == 0x2C:
                    if self._trailing_comma(0x7D if top == 0x7B else 0x5D):
                        return
                    self.i += 1
                    if top == 0x7B and not self._key():
                        return
                    break
                if (top == 0x7B and d == 0x7D) or (top == 0x5B and d == 0x5D):
                    self.i += 1
                    _ = open.pop()
                    continue
                self.fail("Expecting ',' delimiter")
                return
            if len(open) == 0:
                return

    def next_item(mut self, close: Int) -> Int:
        """After an element of an array or object: 1 if another follows
        (comma consumed), 0 at the end (closer consumed), -1 failed."""
        self.ws()
        var c = self.peek()
        if c == 0x2C:
            if self._trailing_comma(close):
                return -1
            self.i += 1
            return 1
        if c == close:
            self.i += 1
            return 0
        self.fail("Expecting ',' delimiter")
        return -1

    def member_at(mut self, name: StringSpan) -> Int:
        """At the start of a JSON text: where its top-level object's member
        `name` starts (the last, if the key repeats, as Python's json keeps
        it), or -1 if it has none or the text isn't an object. The whole
        text is checked: malformed, it fails (`fatal`) and -1."""
        self.ws()
        if self.peek() != 0x7B:
            self.skip()
            self.finish()
            return -1
        self.i += 1
        self.ws()
        var at = -1
        if self.peek() == 0x7D:
            self.i += 1
            self.finish()
            return -1
        while True:
            self.ws()
            if self.peek() != 0x22:
                self.fail("Expecting property name enclosed in double quotes")
                return -1
            var key = self.string()
            if self.fatal:
                return -1
            self.ws()
            if self.peek() != 0x3A:
                self.fail("Expecting ':' delimiter")
                return -1
            self.i += 1
            self.ws()
            if key == name:
                at = self.i
            self.skip()
            if self.fatal:
                return -1
            self.ws()
            var c = self.peek()
            if c == 0x2C:
                if self._trailing_comma(0x7D):
                    return -1
                self.i += 1
                continue
            if c == 0x7D:
                self.i += 1
                break
            self.fail("Expecting ',' delimiter")
            return -1
        self.finish()
        return -1 if self.fatal else at

    def _trailing_comma(mut self, close: Int) -> Bool:
        """At a comma: fail if only white space and `close` follow it (Python
        3.13's message, at the comma)."""
        var j = self.i + 1
        while j < self._n:
            var d = _b(self._p, j)
            if d != 0x20 and d != 0x0A and d != 0x0D and d != 0x09:
                break
            j += 1
        if j < self._n and _b(self._p, j) == close:
            self.fail("Illegal trailing comma before end of object" if close == 0x7D else "Illegal trailing comma before end of array")
            return True
        return False


def _forget(mut r: JsonReader, first: Int, mut runs: List[Int], f: Int) -> Int:
    """Forget the errors of field `f` (its value is being replaced). A
    field's errors lie together, from `runs[2 * f]` to `runs[2 * f + 1]`
    after `first`: if they are the last, they go now; if other fields'
    errors lie after them their places stay, emptied and no longer the
    field's, and how many is returned, for `_by_field` to leave them out.
    Either way the cost is what is forgotten, not what is held (a pop from
    the middle per error cost the square of the errors a request can
    carry; a pass over all of them per repeated key, the errors times the
    repeats)."""
    if len(runs) == 0:
        return 0
    var b = runs[2 * f]
    var e = runs[2 * f + 1]
    runs[2 * f] = 0
    runs[2 * f + 1] = 0
    if e == b:
        return 0
    r.steps += e - b
    if e == len(r.errors) - first:
        r.errors.shrink(first + b)
        return 0
    for k in range(b, e):
        r.errors[first + k] = String()
    return e - b


@always_inline
def _note(r: JsonReader, first: Int, mut runs: List[Int], fields: Int, f: Int, b: Int, mut last: Int) -> Bool:
    """Field `f`'s errors are those from `b` after `first` to the end, if
    any. True if a later field's errors are before them (`last` is the
    last field that had any)."""
    var e = len(r.errors) - first
    if e == b:
        return False
    if len(runs) == 0:
        runs.resize(2 * fields, 0)
    runs[2 * f] = b
    runs[2 * f + 1] = e
    if f < last:
        return True
    last = f
    return False


def _by_field(mut r: JsonReader, first: Int, mut runs: List[Int]) -> Int:
    """Put the errors since `first` in field order, each field's own in the
    order they came, and leave out those forgotten: one pass. `runs` then
    says where they are now; the last field that has any is returned."""
    var sorted = List[String]()
    var last = -1
    for f in range(len(runs) // 2):
        var b = len(sorted)
        for k in range(runs[2 * f], runs[2 * f + 1]):
            sorted.append(r.errors[first + k].copy())
        runs[2 * f] = b
        runs[2 * f + 1] = len(sorted)
        if len(sorted) > b:
            last = f
    r.steps += len(r.errors) - first
    r.errors.shrink(first)
    r.errors.extend(sorted^)
    return last


@always_inline
def _decode_string[T: AnyType](mut r: JsonReader, addr: Int, start: Int, c: Int):
    if c == 0x22:
        put(addr, r.string())
        return
    r.skip()
    r.error("string_type", "Input should be a valid string", start)
    put(addr, String())


@always_inline
def _decode_int[T: AnyType](mut r: JsonReader, addr: Int, start: Int, c: Int):
    var v = Optional[Int](None)
    var type: StaticString = "int_type"
    var msg: StaticString = "Input should be a valid integer"
    if c == 0x2D or (c >= 0x30 and c <= 0x39):
        var form = r.number()
        if form == 1:
            v = parse_int(r.raw(start))
            if not v:
                type = "int_parsing_size"
                msg = "Unable to parse input string as an integer, exceeded maximum size"
        elif form == 2:
            var f = parse_float(r.raw(start))
            var n = 0
            var how = int_of_float(f.or_else(0), n)
            if f and how == 0:
                v = n
            elif how == 2:
                type = "int_parsing_size"
                msg = "Unable to parse input string as an integer, exceeded maximum size"
            elif how == 3:
                type = "finite_number"
                msg = "Input should be a finite number"
            else:
                type = "int_from_float"
                msg = "Input should be a valid integer, got a number with a fractional part"
    elif c == 0x22:
        var s = r.string()
        var n = 0
        var how = int_text(s, n)
        if how == INT_OK:
            v = n
        elif how == INT_SIZE:
            type = "int_parsing_size"
            msg = "Unable to parse input string as an integer, exceeded maximum size"
        else:
            type = "int_parsing"
            msg = "Input should be a valid integer, unable to parse string as an integer"
    elif r.word("true"):
        v = 1
    elif r.word("false"):
        v = 0
    else:
        r.skip()
    if not v:
        r.error(type, msg, start)
    put(addr, v.or_else(0))


@always_inline
def _decode_float[T: AnyType](mut r: JsonReader, addr: Int, start: Int, c: Int):
    var v = Optional[Float64](None)
    var type: StaticString = "float_type"
    var msg: StaticString = "Input should be a valid number"
    if c == 0x2D or (c >= 0x30 and c <= 0x39):
        if r.number() > 0:
            v = parse_float(r.raw(start))
    elif c == 0x22:
        var s = r.string()
        v = float_text(s)
        type = "float_parsing"
        msg = "Input should be a valid number, unable to parse string as a number"
    elif r.word("true"):
        v = Float64(1)
    elif r.word("false"):
        v = Float64(0)
    else:
        r.skip()
    if not v:
        r.error(type, msg, start)
    put(addr, v.or_else(0))


@always_inline
def _decode_bool[T: AnyType](mut r: JsonReader, addr: Int, start: Int, c: Int):
    var v = Optional[Bool](None)
    var type: StaticString = "bool_type"
    var msg: StaticString = "Input should be a valid boolean"
    if r.word("true"):
        v = True
    elif r.word("false"):
        v = False
    elif c == 0x22:
        v = parse_bool(r.string())
        type = "bool_parsing"
        msg = "Input should be a valid boolean, unable to interpret input"
    elif c == 0x2D or (c >= 0x30 and c <= 0x39):
        var form = r.number()
        type = "bool_parsing"
        msg = "Input should be a valid boolean, unable to interpret input"
        if form == 1:
            var n = parse_int(r.raw(start))
            if n and (n.value() == 0 or n.value() == 1):
                v = n.value() == 1
            elif not n:
                type = "bool_type"  # past 64 bits: not a boolean's type
                msg = "Input should be a valid boolean"
        elif form == 2:
            # A float: 0.0 or 1.0 as an int is; another integral one
            # can't be interpreted, and any other isn't a boolean.
            var f = parse_float(r.raw(start)).or_else(0.5)
            var n = 0
            if int_of_float(f, n) == 0:
                if n == 0 or n == 1:
                    v = n == 1
            else:
                type = "bool_type"
                msg = "Input should be a valid boolean"
    else:
        r.skip()
    if not v:
        r.error(type, msg, start)
    put(addr, v.or_else(False))


@always_inline
def _decode_date[T: AnyType](mut r: JsonReader, addr: Int, start: Int, c: Int):
    comptime K = kind[T]()
    # A string; a date or datetime also a number (a Unix timestamp).
    var why = Invalid()
    var ok = False
    var d = Date(1970, 1, 1)
    var dt = DateTime(1970, 1, 1)
    var u = UUID(0, 0)
    comptime T_TYPE: StaticString = "date_type" if K == K_DATE else ("datetime_type" if K == K_DATETIME else "uuid_type")
    why.set(T_TYPE, "")
    if c == 0x22:
        var text = r.string()
        comptime if K == K_DATE:
            ok = date_from_text(text, d, why)
        elif K == K_DATETIME:
            ok = datetime_from_text(text, dt, why)
        else:
            ok = uuid_from_text(text, u, why)
    elif (c == 0x2D or (c >= 0x30 and c <= 0x39)) and K != K_UUID:
        var form = r.number()
        if form == 1:
            var n = parse_int(r.raw(start))
            if n:
                comptime if K == K_DATE:
                    ok = date_from_int(n.value(), d, why)
                else:
                    ok = datetime_from_int(n.value(), dt, why)
            else:
                comptime if K == K_DATE:
                    date_past_64_bits(c == 0x2D, why)
                else:
                    datetime_past_64_bits(c == 0x2D, why)
        elif form == 2:
            var f = parse_float(r.raw(start))
            if f:
                comptime if K == K_DATE:
                    ok = date_from_float(f.value(), d, why)
                else:
                    ok = datetime_from_float(f.value(), dt, why)
    else:
        r.skip()
    if not ok and not r.fatal:
        r.keep(invalid_error(why, r.loc(), r.raw(start)))
    comptime if K == K_DATE:
        put(addr, d)
    elif K == K_DATETIME:
        put(addr, dt)
    else:
        put(addr, u)


@always_inline
def _decode_time[T: AnyType](mut r: JsonReader, addr: Int, start: Int, c: Int):
    comptime K = kind[T]()
    # A string, or a number of seconds; a timedelta also a boolean (1 s or
    # none), since Python's is an integer.
    var why = Invalid()
    var ok = False
    var t = Time(0, 0)
    var d = TimeDelta()
    comptime T_TYPE: StaticString = "time_type" if K == K_TIME else "time_delta_type"
    why.set(T_TYPE, "")
    if c == 0x22:
        var text = r.string()
        comptime if K == K_TIME:
            ok = time_from_text(text, t, why)
        else:
            ok = timedelta_from_text(text, d, why)
    elif c == 0x2D or (c >= 0x30 and c <= 0x39):
        var form = r.number()
        if form == 1:
            var n = parse_int(r.raw(start))
            if n:
                comptime if K == K_TIME:
                    ok = time_from_int(n.value(), t, why)
                else:
                    ok = timedelta_from_int(n.value(), d, why)
            else:
                comptime if K == K_TIME:
                    time_past_64_bits(c == 0x2D, why)
                else:
                    timedelta_past_64_bits(why)
        elif form == 2:
            var f = parse_float(r.raw(start))
            if f:
                comptime if K == K_TIME:
                    ok = time_from_float(f.value(), t, why)
                else:
                    ok = timedelta_from_float(f.value(), d, why)
    else:
        var word = False
        comptime if K == K_TIMEDELTA:
            if r.word("true"):
                d = TimeDelta(0, 1, 0, False)
                word = True
            elif r.word("false"):
                word = True
        ok = word
        if not word:
            r.skip()
    if not ok and not r.fatal:
        r.keep(invalid_error(why, r.loc(), r.raw(start)))
    comptime if K == K_TIME:
        put(addr, t)
    else:
        put(addr, d)


@always_inline
def _decode_none[T: AnyType](mut r: JsonReader, addr: Int, start: Int, c: Int):
    if not r.word("null"):
        r.skip()
        r.error("none_required", "Input should be None", start)
    put(addr, None)


@always_inline
def _decode_list[T: Iterable](mut r: JsonReader, addr: Int, start: Int, c: Int):
    comptime E = T.IteratorType[ImmAnyOrigin].Element
    comptime if conforms_to(E, Copyable):
        var lst = List[E]()
        if c != 0x5B:
            r.skip()
            r.error("list_type", "Input should be a valid list", start)
            r.unkept = 0
            put(addr, lst^)
            return
        r.i += 1
        r.ws()
        if r.peek() == 0x5D:
            r.i += 1
            r.unkept = 0
            put(addr, lst^)
            return
        var slot = unsafe_alloc[E](1)
        var k = 0
        r.depth += 1
        # A list's errors are its items', in the items' order, and none is
        # withdrawn while the list is read: once they pass what an answer
        # has room for, the items after are read without recording, and
        # counted, not kept (three bytes of body can be an item of any
        # size).
        var was_quiet = r.quiet
        var counted = len(r.errors)
        var held = 0
        var unkept = 0
        while True:
            var keeping = not r.quiet
            r.push(k)
            decode[E](r, Int(slot))
            r.pop()
            if keeping:
                lst.append(slot.unsafe_take_pointee())
            else:
                drop[E](Int(slot))
                unkept += 1
            if not r.quiet:
                held = r.settle(counted, held)
                counted = len(r.errors)
            if r.fatal or r.next_item(0x5D) != 1:
                break
            k += 1
        r.quiet = was_quiet
        r.unkept = unkept
        r.depth -= 1
        slot.unsafe_free()
        put(addr, lst^)


@always_inline
def _decode_optional[T: Iterable](mut r: JsonReader, addr: Int, start: Int, c: Int):
    comptime E = T.IteratorType[ImmAnyOrigin].Element
    comptime if conforms_to(E, Copyable):
        if r.word("null"):
            put(addr, Optional[E](None))
            return
        var slot = unsafe_alloc[E](1)
        decode[E](r, Int(slot))
        put(addr, Optional[E](slot.unsafe_take_pointee()))
        slot.unsafe_free()


@always_inline
def _decode_int_choice[T: IntChoice](mut r: JsonReader, addr: Int, start: Int, c: Int):
    # Read as an Int is (lax), then one of the values; one error either way.
    var before = len(r.errors)
    var slot = unsafe_alloc[Int](1)
    decode[Int](r, Int(slot))
    var v = slot.unsafe_take_pointee()
    slot.unsafe_free()
    # An integer past 64 bits: Pydantic's own error (int_parsing_size)
    # stands. A float that large is just not one of the values.
    var raw = r.raw(start)
    var size = len(r.errors) > before and r.errors[len(r.errors) - 1].startswith('{"type":"int_parsing_size"') and "." not in raw and "e" not in raw and "E" not in raw
    if not r.fatal and not size and (len(r.errors) > before or not is_int_choice[T](v)):
        while len(r.errors) > before:
            _ = r.errors.pop()
        r.keep(int_choice_error[T](r.loc(), r.raw(start)))
    put(addr, T(v))


@always_inline
def _decode_map[T: StrMap](mut r: JsonReader, addr: Int, start: Int, c: Int):
    comptime V = T.Value
    var m = Map[V]()  # (T is Map[V]: `kind` checks it)
    if c != 0x7B:
        r.skip()
        if not r.fatal:
            r.keep(error_json("dict_type", r.loc(), "Input should be a valid dictionary", r.raw(start)))
        put(addr, m^)
        return
    r.i += 1
    r.ws()
    if r.peek() == 0x7D:
        r.i += 1
        put(addr, m^)
        return
    var slot = unsafe_alloc[V](1)
    var by_key = Dict[String, List[String]]()
    r.depth += 1
    # The errors kept aside, in bytes. Once they pass what an answer has
    # room for, no later key's can be written (a key's place is its first),
    # and the rest of the Map is read without recording: a key that comes
    # again after that is not looked at either, so the errors kept are
    # those of the values read until then.
    var was_quiet = r.quiet
    var whole = len(r.errors)
    var held = 0
    while True:
        r.ws()
        if r.peek() != 0x22:
            r.fail("Expecting property name enclosed in double quotes")
            break
        var key = r.string()
        if r.fatal:
            break
        r.ws()
        if r.peek() != 0x3A:
            r.fail("Expecting ':' delimiter")
            break
        r.i += 1
        r.push_key(Int(key.unsafe_ptr()), key.byte_length())
        var first = len(r.errors)
        var keeping = not r.quiet
        decode[V](r, Int(slot))
        r.pop()
        # FastAPI validates the object json.loads makes: a repeated
        # key's last value, in its first place. So a key's errors are
        # kept aside, a later value's replacing them.
        if not r.quiet:
            if len(r.errors) > first:
                var errs = List[String]()
                while len(r.errors) > first:
                    held += r.errors[len(r.errors) - 1].byte_length()
                    errs.append(r.errors.pop())  # (reversed)
                r.aside += len(errs)
                if len(by_key) > 0:
                    held -= _let_go(r, by_key.pop(key, List[String]()))
                by_key[key.copy()] = errs^
            elif len(by_key) > 0:
                held -= _let_go(r, by_key.pop(key, List[String]()))
            if not r.fits(held, 0):
                r.quiet = True
        if keeping:
            m.items[key^] = slot.unsafe_take_pointee()
        else:
            drop[V](Int(slot))  # (read, not kept: as a list's)
        if r.fatal or r.next_item(0x7D) != 1:
            break
    r.quiet = was_quiet
    r.depth -= 1
    slot.unsafe_free()
    if not r.fatal and len(by_key) > 0:
        for entry in m.items.items():
            var errs = by_key.pop(entry.key, List[String]())
            r.aside -= len(errs)
            while len(errs) > 0:
                r.keep(errs.pop())
        r.trim(whole)
    put(addr, m^)


def _let_go(mut r: JsonReader, errs: List[String]) -> Int:
    """A key's errors kept aside go (its value came again): their bytes."""
    var n = 0
    for k in range(len(errs)):
        n += errs[k].byte_length()
    r.aside -= len(errs)
    r.steps += len(errs)
    return n


@always_inline
def _decode_choice[T: Choice](mut r: JsonReader, addr: Int, start: Int, c: Int):
    if c == 0x22:
        var s = r.string()
        if not r.fatal and is_choice[T](s):
            put(addr, T(String(s)))
            return
    else:
        r.skip()
    if not r.fatal:
        r.keep(choice_error[T](r.loc(), r.raw(start)))
    put(addr, T(String()))


@always_inline
def _decode_field[T: ModelField](mut r: JsonReader, addr: Int, start: Int, c: Int):
    var va = addr + reflect[T].field_offset[index=0]()
    var before = len(r.errors)
    r.unkept = 0
    decode[T.Value](r, va)
    if r.fatal:
        return
    comptime if T.longest >= 0:
        # A list past its `max_length` is refused for that before its
        # items are looked at (Pydantic's order), so their errors go.
        var over = _list_over[T, T.Value](va, r.unkept)
        if over >= 0:
            while len(r.errors) > before:
                _ = r.errors.pop()
            r.keep(list_length_error(False, T.longest, over, r.loc(), r.raw(start)))
            return
    if len(r.errors) == before:
        _check_field[T, T.Value](r, va, start)


@always_inline
def _decode_model[T: AnyType](mut r: JsonReader, addr: Int, start: Int, c: Int):
    comptime N = reflect[T].field_count()
    comptime assert N <= 64, "mojo_http.api: a model has at most 64 fields"
    comptime names = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    if c != 0x7B:
        r.skip()
        r.error(
            "model_attributes_type",
            "Input should be a valid dictionary or object to extract fields from",
            start,
        )
        zero[T](addr)
        return
    var seen = 0
    r.depth += 1
    # Errors are reported in field order, as Pydantic reports them:
    # `runs` has where each field's errors begin and end after `first`
    # (two ints a field, once there is an error), and `mixed` is whether
    # they are out of that order or have forgotten ones among them.
    var first = len(r.errors)
    var runs = List[Int]()
    var last = -1
    var mixed = False
    var emptied = 0  # places of forgotten errors, under other fields'
    r.i += 1
    r.ws()
    if r.peek() == 0x7D:
        r.i += 1
    else:
        while True:
            r.ws()
            if r.peek() != 0x22:
                r.fail("Expecting property name enclosed in double quotes")
                break
            var key = r.string()
            if r.fatal:
                break
            r.ws()
            if r.peek() != 0x3A:
                r.fail("Expecting ':' delimiter")
                break
            r.i += 1
            var matched = False
            comptime for f in range(N):
                if not matched and key == materialize[names[f]]():
                    matched = True
                    var fa = addr + reflect[T].field_offset[index=f]()
                    if seen & (1 << f) != 0:
                        # A repeated field: the last one wins.
                        drop[types[f]](fa)
                        var left = _forget(r, first, runs, f)
                        if left > 0:
                            mixed = True
                            emptied += left
                            if emptied > 1024 and 2 * emptied > len(r.errors) - first:
                                # As many emptied places as errors: they go
                                # now, so that a key repeated for as long as
                                # the body lasts leaves nothing behind. The
                                # pass is paid for by what was forgotten.
                                last = _by_field(r, first, runs)
                                mixed = False
                                emptied = 0
                    var from_ = len(r.errors) - first
                    r.push(materialize[names[f]]())
                    decode[types[f]](r, fa)
                    r.pop()
                    if _note(r, first, runs, N, f, from_, last):
                        mixed = True
                    seen |= 1 << f
            if not matched:
                r.skip()
            if r.fatal or r.next_item(0x7D) != 1:
                break
    comptime for f in range(N):
        if seen & (1 << f) == 0:
            comptime FT = types[f]
            var fa = addr + reflect[T].field_offset[index=f]()
            comptime if kind[FT]() == K_FIELD and conforms_to(FT, ModelField):
                comptime if FT.fallback != NO_DEFAULT:
                    _field_default[FT](fa)
                else:
                    comptime if kind[FT.Value]() != K_OPTIONAL:
                        var from_ = len(r.errors) - first
                        r.missing(materialize[names[f]](), start)
                        if _note(r, first, runs, N, f, from_, last):
                            mixed = True
                    zero[FT](fa)
            else:
                comptime if kind[FT]() != K_OPTIONAL:
                    var from_ = len(r.errors) - first
                    r.missing(materialize[names[f]](), start)
                    if _note(r, first, runs, N, f, from_, last):
                        mixed = True
                zero[FT](fa)
    r.depth -= 1
    if mixed:
        _ = _by_field(r, first, runs)
    # In field order now, and complete: the ones no answer has room for go.
    r.trim(first)


def decode[T: AnyType](mut r: JsonReader, addr: Int):
    """Decode the next value into the uninitialized T at `addr`. Always
    initializes it: with what the input says, else with `zero`, recording
    the error (wrong type) or failing the reader (malformed)."""
    comptime K = kind[T]()
    r.ws()
    comptime if K == K_LIST or K == K_MODEL:
        if r.depth >= MAX_DEPTH and not r.fatal:
            r.fail("Maximum nesting depth exceeded")
    if r.fatal:
        zero[T](addr)
        return
    var start = r.i
    var c = r.peek()
    comptime if K == K_STRING:
        _decode_string[T](r, addr, start, c)
    elif K == K_INT:
        _decode_int[T](r, addr, start, c)
    elif K == K_FLOAT:
        _decode_float[T](r, addr, start, c)
    elif K == K_BOOL:
        _decode_bool[T](r, addr, start, c)
    elif K == K_DATE or K == K_DATETIME or K == K_UUID:
        _decode_date[T](r, addr, start, c)
    elif K == K_TIME or K == K_TIMEDELTA:
        _decode_time[T](r, addr, start, c)
    elif K == K_NONE:
        _decode_none[T](r, addr, start, c)
    elif K == K_LIST and conforms_to(T, Iterable):
        _decode_list[T](r, addr, start, c)
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        _decode_optional[T](r, addr, start, c)
    elif K == K_INT_CHOICE and conforms_to(T, IntChoice):
        _decode_int_choice[T](r, addr, start, c)
    elif K == K_MAP and conforms_to(T, StrMap):
        _decode_map[T](r, addr, start, c)
    elif K == K_DICT and conforms_to(T, Iterable):
        comptime EI = _DictEntries[T]
        comptime if conforms_to(EI, Iterator):
            comptime V = reflect[EI.Element].field_types()[2]
            comptime if conforms_to(V, Copyable & Deinitable):
                # A Map is its Dict and nothing else, so what `_decode_map`
                # puts at the address is the Dict.
                comptime assert size_of[Map[V]]() == size_of[Dict[String, V]](), "mojo_http.api: Map holds more than its Dict"
                _decode_map[Map[V]](r, addr, start, c)
    elif K == K_CHOICE and conforms_to(T, Choice):
        _decode_choice[T](r, addr, start, c)
    elif K == K_FIELD and conforms_to(T, ModelField):
        _decode_field[T](r, addr, start, c)
    elif K == K_MODEL:
        _decode_model[T](r, addr, start, c)
    else:
        comptime assert False, "mojo_http.api: unsupported type (String, Int, Float64, Bool, Date, DateTime, Time, TimeDelta, UUID, List, Optional or a model)"


def from_json[T: Movable & Deinitable](text: StringSpan) raises -> T:
    """Decode `text` as a T; raises with the 422 body (`{"detail":[...]}`)
    if it is malformed or doesn't match."""
    var r = JsonReader(text)
    var slot = unsafe_alloc[T](1)
    decode[T](r, Int(slot))
    r.finish()
    var v = slot.unsafe_take_pointee()
    slot.unsafe_free()
    if r.fatal or len(r.errors) > 0:
        raise Error(r.detail())
    return v^
