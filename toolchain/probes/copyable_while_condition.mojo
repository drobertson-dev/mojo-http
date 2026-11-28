"""A copyable owner reassigned in a while condition, with no coroutines.

main owns the observation storage through the synchronous test. Decrements do
not free that storage: the probe reports duplicate cleanup without invalid code.
"""
from std.memory import OwnedPointer
from std.testing import assert_equal

struct Counts:
    var refs: Int
    var copies: Int
    var drops: Int
    var next: Int
    def __init__(out self):
        self.refs = 0
        self.copies = 0
        self.drops = 0
        self.next = 0
comptime CountPtr = Pointer[Counts, MutUntrackedOrigin]

struct Reference(ImplicitlyCopyable):
    var pointer: CountPtr
    def __init__(out self, pointer: CountPtr):
        self.pointer = pointer
        pointer[].refs += 1
    @no_inline
    def __init__(out self, *, copy: Self):
        self.pointer = copy.pointer
        self.pointer[].refs += 1
        self.pointer[].copies += 1
    @no_inline
    def __deinit__(deinit self):
        self.pointer[].refs -= 1
        self.pointer[].drops += 1

struct Chunk(ImplicitlyCopyable):
    var link: Reference
    var done: Bool
    def __init__(out self, link: Reference, done: Bool):
        self.link = link
        self.done = done

@no_inline
def read(link: Reference) -> Chunk:
    link.pointer[].next += 1
    return Chunk(link, link.pointer[].next == 4)

@no_inline
def run(link: Reference):
    var first = read(link)
    while not first.done:
        first = read(link)
        # A synchronous borrow after replacement matches the retained HTTP
        # chunk used by a writer, before the next condition evaluation.
        if first.link.pointer[].next < 1:
            print("unreachable")

def main() raises:
    var owner = OwnedPointer(Counts())
    var pointer = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var link = Reference(pointer)
    run(link)
    print("after run", pointer[].refs, pointer[].copies, pointer[].drops)
    assert_equal(pointer[].refs, 1)
    _ = link^
    assert_equal(pointer[].refs, 0)
    assert_equal(pointer[].drops, pointer[].copies + 1)
    _ = owner^
    print("PASS copyable while condition")
