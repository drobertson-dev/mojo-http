# The compiler never finishes building this file (release 1.2.0); a build with
# assertions aborts in CheckLifetimes.cpp `checkLoopOp`: "Loop should converge
# in a couple iterations". Same loop shape as destroyed_twice.mojo, plus a
# loop counter. Plain synchronous code.
struct Counter:
    var copies: Int
    var drops: Int

    def __init__(out self):
        self.copies = 0
        self.drops = 0


struct Tracked(ImplicitlyCopyable):
    """Counts its copies and destructor calls."""

    var counter: Pointer[Counter, MutUntrackedOrigin]

    def __init__(out self, counter: Pointer[Counter, MutUntrackedOrigin]):
        self.counter = counter

    @no_inline
    def __init__(out self, *, copy: Self):
        self.counter = copy.counter
        self.counter[].copies += 1

    @no_inline
    def __deinit__(deinit self):
        self.counter[].drops += 1


struct Chunk(ImplicitlyCopyable):
    var tracked: Tracked
    var done: Bool

    def __init__(out self, tracked: Tracked, done: Bool):
        self.tracked = tracked
        self.done = done


@no_inline
def next_chunk(t: Tracked, i: Int) -> Chunk:
    return Chunk(t, i == 3)


@no_inline
def field_in_condition(t: Tracked):
    var i = 0
    var chunk = next_chunk(t, i)
    while not chunk.done:  # reads a field of `chunk`...
        i += 1
        chunk = next_chunk(t, i)  # ...which is reassigned in the body


def main():
    var counter = Counter()
    var p = Pointer(to=counter).unsafe_origin_cast[MutUntrackedOrigin]()
    field_in_condition(Tracked(p))
    print("copies", p[].copies, "drops", p[].drops, "(correct: drops == copies + 1)")
    _ = counter^
