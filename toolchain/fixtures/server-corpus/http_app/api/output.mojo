"""Bounded JSON output into a response's reusable byte storage.

Flatten views carry the borrowed model's origin, so a response model cannot
outlive the values it references. Encoding is synchronous and never yields.
"""
from std.collections.string.string_span import get_static_string
from std.memory import unsafe_memmove
from http.storage import BoundedBuffer
from http_app.core import Response
from .json import (
    kind,
    K_STRING,
    K_INT,
    K_FLOAT,
    K_BOOL,
    K_NONE,
    K_LIST,
    K_OPTIONAL,
    K_FIELD,
    K_CHOICE,
    K_INT_CHOICE,
    K_DATE,
    K_DATETIME,
    K_UUID,
    K_MAP,
    K_MODEL,
)
from .rules import ModelField, Choice, IntChoice, StrMap, Map
from .types import Date, DateTime, UUID


trait Flattened:
    comptime Fields: AnyType

    def write_fields(self, mut output: BoundedBuffer) -> Bool:
        ...


struct Flatten[T: AnyType, origin: ImmOrigin](Flattened, ImplicitlyCopyable):
    """Borrow model fields for inclusion in the surrounding JSON object."""

    comptime Fields = Self.T
    var _value: Pointer[Self.T, Self.origin]

    def __init__(out self, ref[Self.origin] value: Self.T):
        self._value = Pointer(to=value)

    def write_fields(self, mut output: BoundedBuffer) -> Bool:
        return encode_fields_bytes(self._value[], output)


@always_inline
def _clean8(address: Int) -> Bool:
    # The caller retains its string borrow. This untracked address is used only
    # for this immediate eight-byte read; the load stays within that span.
    var p = Pointer[UInt64, ImmUntrackedOrigin](unsafe_from_address=address)
    var word = p.unsafe_load[alignment=1]()
    comptime ONES = UInt64(0x0101010101010101)
    comptime HIGH = UInt64(0x8080808080808080)
    var quote = word ^ (ONES * 0x22)
    var slash = word ^ (ONES * 0x5C)
    var hit = ((quote - ONES) & ~quote) | ((slash - ONES) & ~slash)
    hit |= (word - ONES * 0x20) & ~word
    return (hit & HIGH) == 0


def write_string_bytes(value: StringSpan, mut output: BoundedBuffer) -> Bool:
    # The input borrow stays live for the scan; append_raw copies immediately.
    var bytes = value.as_bytes()
    var address = Int(bytes.unsafe_ptr())
    var n = len(bytes)
    var i = 0
    while i < n:
        if n - i >= 8 and _clean8(address + i):
            i += 8
            continue
        var b = bytes[i]
        if b < 32 or b == 34 or b == 92:
            break
        i += 1
    if i == n:
        var available = min(output.limit, output.bytes.size()) - output.length
        if n <= available - 2 and not output.bytes.busy():
            # These pointers borrow value and the existing output allocation.
            # Both stay live and stationary until this synchronous copy ends.
            var dest = Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=output.bytes._address(output.length)
            )
            unsafe_memmove(dest=dest.unsafe_offset(1), src=bytes.unsafe_ptr(), count=n)
            dest[] = 34
            dest[unsafe_offset=n + 1] = 34
            output.length += n + 2
            return True
    return _write_escaped(value, i, output)


@no_inline
def _write_escaped(value: StringSpan, first: Int, mut output: BoundedBuffer) -> Bool:
    var bytes = value.as_bytes()
    var address = Int(bytes.unsafe_ptr())
    var n = len(bytes)
    if not output.byte(34):
        return False
    var start = 0
    var i = first
    while i < n:
        if i + 8 <= n and _clean8(address + i):
            i += 8
            continue
        var b = Int(bytes[i])
        if b >= 32 and b != 34 and b != 92:
            i += 1
            continue
        if not output.append_raw(address + start, i - start):
            return False
        if b == 34:
            if not output.append('\\"'):
                return False
        elif b == 92:
            if not output.append("\\\\"):
                return False
        elif b == 10:
            if not output.append("\\n"):
                return False
        elif b == 13:
            if not output.append("\\r"):
                return False
        elif b == 9:
            if not output.append("\\t"):
                return False
        elif b == 8:
            if not output.append("\\b"):
                return False
        elif b == 12:
            if not output.append("\\f"):
                return False
        else:
            var escape: Array[UInt8, 6] = [
                92,
                117,
                48,
                48,
                UInt8(48 + (b >> 4)),
                UInt8((b & 15) + (48 if (b & 15) < 10 else 87)),
            ]
            var ok = output.append_raw(Int(escape.unsafe_ptr()), 6)
            _ = escape^
            if not ok:
                return False
        i += 1
        start = i
    return output.append_raw(address + start, n - start) and output.byte(34)


@always_inline
def write_int_bytes(value: Int, mut output: BoundedBuffer) -> Bool:
    return output.append_int(value)


def _key_count[T: AnyType]() -> Int:
    comptime types = reflect[T].field_types()
    var count = 0
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Flattened):
            count += _key_count[FT.Fields]()
        else:
            count += 1
    return count


def _key_name[T: AnyType, index: Int, field: Int = 0]() -> StaticString:
    comptime assert field < reflect[T].field_count()
    comptime FT = reflect[T].field_types()[field]
    comptime if conforms_to(FT, Flattened):
        comptime count = _key_count[FT.Fields]()
        comptime if index < count:
            return _key_name[FT.Fields, index]()
        else:
            return _key_name[T, index - count, field + 1]()
    else:
        comptime if index == 0:
            return reflect[T].field_names()[field]
        else:
            return _key_name[T, index - 1, field + 1]()


def encode_fields_bytes[
    T: AnyType
](ref value: T, mut output: BoundedBuffer) -> Bool:
    comptime assert kind[T]() == K_MODEL, "JSON fields require a model"
    comptime count = _key_count[T]()
    comptime for i in range(count):
        comptime for j in range(i):
            comptime assert (
                _key_name[T, i]() != _key_name[T, j]()
            ), "duplicate flattened JSON key"
    comptime names = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    var first = True
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Flattened):
            comptime if _key_count[FT.Fields]() > 0:
                if not first and not output.byte(44):
                    return False
                if not reflect[T].field_ref[i](value).write_fields(output):
                    return False
                first = False
        else:
            comptime key = get_static_string[',"', names[i], '":']()
            if not output.append(key[byte = (1 if first else 0) :]):
                return False
            if not encode_bytes(reflect[T].field_ref[i](value), output):
                return False
            first = False
    return True


@always_inline
def encode_bytes[T: AnyType](ref value: T, mut output: BoundedBuffer) -> Bool:
    """Append JSON. On False, discard the partial output before reuse."""
    comptime K = kind[T]()
    comptime if K == K_STRING:
        return write_string_bytes(rebind[String](value), output)
    elif K == K_INT:
        return write_int_bytes(rebind[Int](value), output)
    elif K == K_BOOL:
        return output.append("true" if rebind[Bool](value) else "false")
    else:
        return _encode_value(value, output)


def _encode_value[T: AnyType](ref value: T, mut output: BoundedBuffer) -> Bool:
    comptime K = kind[T]()
    comptime if conforms_to(T, Flattened):
        return (
            output.byte(123) and value.write_fields(output) and output.byte(125)
        )
    elif K == K_FLOAT:
        var f = rebind[Float64](value)
        if f == f and f - f == 0:
            return output.append(String(f))
        return output.append("null")
    elif K == K_NONE:
        return output.append("null")
    elif K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            ref items = rebind[List[E]](value)
            if not output.byte(91):
                return False
            for i in range(len(items)):
                if i and not output.byte(44):
                    return False
                if not encode_bytes(items[i], output):
                    return False
            return output.byte(93)
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            ref optional = rebind[Optional[E]](value)
            if optional:
                return encode_bytes(optional.value(), output)
            return output.append("null")
    elif (K == K_FIELD and conforms_to(T, ModelField)) or (
        K == K_CHOICE and conforms_to(T, Choice)
    ) or (K == K_INT_CHOICE and conforms_to(T, IntChoice)):
        return encode_bytes(reflect[T].field_ref[0](value), output)
    elif K == K_DATE:
        return output.append(String('"', rebind[Date](value), '"'))
    elif K == K_DATETIME:
        return output.append(String('"', rebind[DateTime](value), '"'))
    elif K == K_UUID:
        return output.append(String('"', rebind[UUID](value), '"'))
    elif K == K_MAP and conforms_to(T, StrMap):
        ref mapping = rebind[Map[T.Value]](value)
        if not output.byte(123):
            return False
        var first = True
        for item in mapping.items.items():
            if not first and not output.byte(44):
                return False
            first = False
            if (
                not write_string_bytes(item.key, output)
                or not output.byte(58)
                or not encode_bytes(item.value, output)
            ):
                return False
        return output.byte(125)
    elif K == K_MODEL:
        return (
            output.byte(123)
            and encode_fields_bytes(value, output)
            and output.byte(125)
        )
    else:
        comptime assert False, "unsupported JSON output type"
    return False


def send_json[T: AnyType](response: Response, ref value: T):
    """Replace an uncommitted response with JSON using retained body capacity.
    """
    if response.committed():
        return
    response.header("Content-Type", "application/json")
    response._ref.p[].response.clear()
    if not encode_bytes(value, response._ref.p[].response):
        response._ref.p[].overflow = True
