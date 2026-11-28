"""Retained copyable child results and request-local owners across a loop.

The observation allocation belongs to main and stays live through every scoped
root. References count logical shared owners; this reduction deliberately does
not free at zero, so a premature last decrement is reported deterministically.
"""
from std.memory import OwnedPointer
from std.os import abort
from std.testing import assert_equal
from runtime.coroutine_bridge import DriverState, Checkpoint, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

struct Counts:
    var refs: Int
    var copies: Int
    var drops: Int
    var zeros: Int
    var value: Int
    var ready: Bool
    def __init__(out self):
        self.refs = 0
        self.copies = 0
        self.drops = 0
        self.zeros = 0
        self.value = 0
        self.ready = False
comptime CountPtr = Pointer[Counts, MutUntrackedOrigin]

struct Reference(ImplicitlyCopyable):
    var pointer: CountPtr
    var generation: Int
    def __init__(out self, pointer: CountPtr):
        self.pointer = pointer
        self.generation = 0
        self.pointer[].refs += 1
    def __init__(out self, *, copy: Self):
        self.pointer = copy.pointer
        self.generation = copy.generation
        self.pointer[].refs += 1
        self.pointer[].copies += 1
    def __deinit__(deinit self):
        self.pointer[].refs -= 1
        self.pointer[].drops += 1
        if self.pointer[].refs == 0:
            self.pointer[].zeros += 1
    def request(self) -> Self:
        var result = self
        result.generation += 1
        return result

struct Chunk(ImplicitlyCopyable):
    var link: Reference
    var value: Int
    def __init__(out self, link: Reference, value: Int):
        self.link = link
        self.value = value

struct Reader(ImplicitlyCopyable):
    var link: Reference
    def __init__(out self, link: Reference):
        self.link = link
    @no_inline
    def poll(self, delayed: Bool) -> Chunk:
        if delayed and not self.link.pointer[].ready:
            return Chunk(self.link, -100)
        self.link.pointer[].ready = False
        self.link.pointer[].value += 1
        return Chunk(self.link, self.link.pointer[].value)
    @no_inline
    async def read(self, state: StatePtr, delayed: Bool) -> Chunk:
        while True:
            var chunk = self.poll(delayed)
            if chunk.value != -100:
                return chunk
            _ = await Checkpoint(state)
            self.link.pointer[].ready = True


struct Writer(ImplicitlyCopyable):
    var link: Reference
    def __init__(out self, link: Reference):
        self.link = link
    @no_inline
    async def write(self, chunk: Chunk, state: StatePtr, delayed: Bool) -> Int:
        if delayed:
            _ = await Checkpoint(state)
        if self.link.pointer != chunk.link.pointer:
            abort("writer and chunk no longer share storage")
        return chunk.value

@no_inline
async def handler(reader: Reader, writer: Writer, state: StatePtr, mode: Int) -> Int:
    var delayed = mode == 1
    var first = await reader.read(state, delayed)
    var result = await writer.write(first, state, delayed)
    var i = 1
    while i < 4:
        first = await reader.read(state, delayed or mode == 2 and i % 2 == 1)
        result += await writer.write(first, state, delayed)
        i += 1
    return result

struct Root(Movable):
    var link: Reference
    def __init__(out self, pointer: CountPtr):
        self.link = Reference(pointer)
    @no_inline
    async def run(mut self, state: StatePtr, mode: Int) -> Int:
        var total = 0
        var i = 0
        while i < 1000:
            var reference = self.link.request()
            total += await handler(Reader(reference), Writer(reference), state, mode)
            if self.link.pointer[].refs < 1 or self.link.pointer[].zeros:
                abort("connection owner was released inside its request loop")
            i += 1
        return total

def main() raises:
    for mode in range(3):
        var owner = OwnedPointer(Counts())
        var pointer = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var root = Root(pointer)
        var state = DriverState()
        var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
        var result = drive(root.run(sp, mode), state)
        assert_equal(result, 4000 * 4001 // 2)
        assert_equal(pointer[].refs, 1)
        assert_equal(pointer[].zeros, 0)
        _ = root^
        assert_equal(pointer[].refs, 0)
        assert_equal(pointer[].zeros, 1)
        assert_equal(pointer[].drops, pointer[].copies + 1)
        _ = owner^
    print("PASS retained copyable child reassignment and request loops")
