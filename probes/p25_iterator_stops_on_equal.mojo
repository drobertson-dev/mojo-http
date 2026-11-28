# Probe 25: an iterator written like the standard range, stopping on equality.
#
# Synchronous code, no unsafe code. `__next__` raises StopIteration when its
# counter equals its end, as `range`'s does; `range` clamps its end at 0 and
# counts by one, these promise neither. Mojo 1.2.0 takes the shape for a
# range and rewrites "stop when the counter equals the end" as "stop when it
# is not below the end": a loop over an end below zero then makes no pass at
# all, and one that steps over its end stops there, where the program as
# written goes on (here until its own `break`). No diagnostic. Stopping with
# `>=` in `__next__` is right on the release (upstream report 11, the
# `raise-for-loops` pass again; the toolchain's patch 0035 fixes it).
struct UpTo(ImplicitlyCopyable, Iterable, Iterator, TrivialRegisterPassable):
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self
    comptime Element = Int
    var curr: Int
    var end: Int

    @inline(.always)
    def __init__(out self, end: Int):
        self.curr = 0
        self.end = end

    @inline(.always)
    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Int:
        var curr = self.curr
        if curr == self.end:
            raise StopIteration()
        self.curr = curr + 1
        return curr


struct ByTwo(ImplicitlyCopyable, Iterable, Iterator, TrivialRegisterPassable):
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self
    comptime Element = Int
    var curr: Int
    var end: Int

    @inline(.always)
    def __init__(out self, end: Int):
        self.curr = 0
        self.end = end

    @inline(.always)
    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Int:
        var curr = self.curr
        if curr == self.end:
            raise StopIteration()
        self.curr = curr + 2
        return curr


@no_inline
def passes_up_to(end: Int) -> Int:
    var count = 0
    for _ in UpTo(end):
        count += 1
        if count >= 10:
            break
    return count


@no_inline
def passes_by_two(end: Int) -> Int:
    var count = 0
    for _ in ByTwo(end):
        count += 1
        if count >= 10:
            break
    return count


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    check("A by one to -3, left after 10 passes:", passes_up_to(-3), 10)
    check("B by two to 5, left after 10 passes :", passes_by_two(5), 10)
    check("C by two to 6 (control)             :", passes_by_two(6), 3)
    check("D by one to 5 (control)             :", passes_up_to(5), 5)
