"""Owned request-local values and partially initialized reflected aggregates."""

from std.memory.alloc import unsafe_alloc
from std.os import abort
from runtime.storage import ErasedOwned
from http_app.cleanup import Ending, CleanupContext
from .json import drop

comptime CleanupFunction = __async def(
    Int, Int, Ending, CleanupContext, Int
) thin raises -> None


struct Fields[T: Movable & Deinitable](Movable):
    """Own the allocation and exactly the fields that have been initialized.

    Builders may use its stable address while this owner remains alive. No
    pointer escapes request preparation. A failed field is never destroyed;
    earlier fields are reclaimed even when a nested await raises or cancels.
    """

    var pointer: Pointer[Self.T, MutUntrackedOrigin]
    var initialized: Array[Bool, max(1, reflect[Self.T].field_count())]
    var taken: Bool

    def __init__(out self):
        self.pointer = unsafe_alloc[Self.T](1)
        self.initialized = Array[Bool, max(1, reflect[Self.T].field_count())](
            fill=False
        )
        self.taken = False

    def __deinit__(deinit self):
        if not self.taken:
            comptime types = reflect[Self.T].field_types()
            comptime for i in range(reflect[Self.T].field_count()):
                if self.initialized[i]:
                    drop[types[i]](
                        Int(self.pointer)
                        + reflect[Self.T].field_offset[index=i]()
                    )
        self.pointer.unsafe_free()

    def take(mut self) -> Self.T:
        if self.taken:
            abort("API fields already transferred")
        comptime for i in range(reflect[Self.T].field_count()):
            if not self.initialized[i]:
                abort("API fields are not fully initialized")
        self.taken = True
        return self.pointer.unsafe_take_pointee()


struct CacheEntry(Movable):
    var name: StaticString
    var scope: String
    var field: Int
    var ok: Bool
    var value: Optional[ErasedOwned]
    var lifetime: Int
    var node: Optional[ErasedOwned]
    var cleanup: Optional[CleanupFunction]
    var cleaned: Bool

    def __init__(
        out self,
        name: StaticString,
        var scope: String,
        field: Int,
        ok: Bool,
        var value: Optional[ErasedOwned],
        lifetime: Int = 0,
        var node: Optional[ErasedOwned] = None,
        cleanup: Optional[CleanupFunction] = None,
    ):
        self.name = name
        self.scope = scope^
        self.field = field
        self.ok = ok
        self.value = value^
        self.lifetime = lifetime
        self.node = node^
        self.cleanup = cleanup
        self.cleaned = False


struct ValueCache(Movable):
    """Heterogeneous values with their own destructors, owned by one request.

    Dependency keys use their full reflected type name, canonical scope key
    and field=-1. Direct inputs use the declaring type and field index, with
    an empty scope key. Callers retrieve exactly the type stored under a key.
    Borrowed payload pointers are used only for a synchronous value copy.
    """

    var entries: List[CacheEntry]

    def __init__(out self):
        self.entries = List[CacheEntry]()

    def find(
        self,
        name: StaticString,
        scope: StringSpan = "",
        field: Int = -1,
        lifetime: Int = 0,
    ) -> Int:
        for i in range(len(self.entries)):
            if (
                self.entries[i].name == name
                and self.entries[i].scope == scope
                and self.entries[i].field == field
                and self.entries[i].lifetime == lifetime
            ):
                return i
        return -1

    def store[
        T: Movable & Deinitable
    ](
        mut self,
        name: StaticString,
        var value: T,
        ok: Bool = True,
        scope: String = "",
        field: Int = -1,
        lifetime: Int = 0,
        var node: Optional[ErasedOwned] = None,
        cleanup: Optional[CleanupFunction] = None,
    ):
        self.entries.append(
            CacheEntry(
                name,
                scope,
                field,
                ok,
                ErasedOwned(value^),
                lifetime,
                node^,
                cleanup,
            )
        )

    def fail(
        mut self, name: StaticString, scope: String = "", lifetime: Int = 0
    ):
        self.entries.append(CacheEntry(name, scope, -1, False, None, lifetime))

    def copy_value[T: Copyable & Deinitable](self, index: Int) -> T:
        return (
            self.entries[index]
            .value.value()
            .pointer.unsafe_bitcast[T]()[]
            .copy()
        )
