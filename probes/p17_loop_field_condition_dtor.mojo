# Probe 17: a value reassigned in a `while` loop whose condition reads one of
# its fields is destroyed twice per iteration.
#
# Found by the http-mojo compiler lab while building its HTTP server (a
# connection's body chunk was released twice); reduced there to
# compiler-lab/probes/copyable_while_condition.mojo and repaired by their
# patch 0013 (CheckLifetimes.cpp). Not async-related: the loop below is plain
# synchronous code.
#
# Cause (per the lab): the loop's dry-run fixed point records demand for the
# field the condition reads (`done`), while destructor insertion widens the
# last use to the whole enclosing value. The body then destroys the value, and
# the next condition check destroys it again.
#
# On Mojo 1.1.0 (-O2 and -O3) any direct field read of the value before its
# reassignment in the same iteration triggers it (the `while` condition, or an
# `if chunk.done: return` at the top of a `while True` body). A method call
# (`chunk.is_done()`, a whole-value borrow) or a local copy of the field in the
# condition avoids it.
#
# Each variant counts copies and destructor calls of a ref-counted field
# through a heap counter. Correct: drops == copies (the caller's own reference
# is released afterwards) and refs back to 1.

from std.memory import OwnedPointer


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
    def is_done(self) -> Bool:
        return self.done


@no_inline
def read(link: Reference) -> Chunk:
    link.pointer[].next += 1
    return Chunk(link, link.pointer[].next == 4)


@no_inline
def field_condition_and_borrow(link: Reference):
    """The reported shape: condition reads a field, body borrows another."""
    var chunk = read(link)
    while not chunk.done:
        chunk = read(link)
        if chunk.link.pointer[].next < 1:
            print("unreachable")


@no_inline
def field_condition_only(link: Reference):
    """Same loop without the borrow after reassignment. Mojo 1.1.0 also
    warns "assignment to 'chunk' was never used" here, although the next
    condition check reads it: the same field-only view of the loop."""
    var chunk = read(link)
    while not chunk.done:
        chunk = read(link)


@no_inline
def method_condition(link: Reference):
    """The condition borrows the whole value through a method."""
    var chunk = read(link)
    while not chunk.is_done():
        chunk = read(link)
        if chunk.link.pointer[].next < 1:
            print("unreachable")


@no_inline
def local_flag_condition(link: Reference):
    """Workaround: the condition reads a local copy of the field."""
    var chunk = read(link)
    var done = chunk.done
    while not done:
        chunk = read(link)
        done = chunk.done
        if chunk.link.pointer[].next < 1:
            print("unreachable")


@no_inline
def return_from_loop(link: Reference):
    """Workaround: loop forever and leave with `return`."""
    var chunk = read(link)
    while True:
        if chunk.done:
            return
        chunk = read(link)
        if chunk.link.pointer[].next < 1:
            print("unreachable")


def check[f: def(Reference) thin -> None](name: StaticString):
    var owner = OwnedPointer(Counts())
    var p = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var link = Reference(p)
    f(link)
    var refs = p[].refs
    var copies = p[].copies
    var drops = p[].drops
    _ = link^
    var ok = refs == 1 and drops == copies and p[].refs == 0
    print(
        name, "copies", copies, "drops", drops, "refs", refs,
        "->", "OK" if ok else "BROKEN (destroyed twice)",
    )
    _ = owner^


def main():
    check[field_condition_and_borrow]("field condition + borrow in body:")
    check[field_condition_only]("field condition only           :")
    check[method_condition]("method condition               :")
    check[local_flag_condition]("local flag condition           :")
    check[return_from_loop]("while True + return            :")
