# A value reassigned inside a `while` loop whose condition reads one of its
# fields is destroyed twice per iteration (plain synchronous code).
struct Counts:
    var copies: Int
    var drops: Int
    var calls: Int

    def __init__(out self):
        self.copies = 0
        self.drops = 0
        self.calls = 0


comptime CountsPtr = Pointer[Counts, MutUntrackedOrigin]


struct Tracked(ImplicitlyCopyable):
    """Records every copy and every destructor call."""

    var counts: CountsPtr

    def __init__(out self, counts: CountsPtr):
        self.counts = counts

    @no_inline
    def __init__(out self, *, copy: Self):
        self.counts = copy.counts
        self.counts[].copies += 1

    @no_inline
    def __deinit__(deinit self):
        self.counts[].drops += 1


struct Chunk(ImplicitlyCopyable):
    var tracked: Tracked
    var done: Bool

    def __init__(out self, tracked: Tracked, done: Bool):
        self.tracked = tracked
        self.done = done


@no_inline
def next_chunk(t: Tracked) -> Chunk:
    t.counts[].calls += 1
    return Chunk(t, t.counts[].calls == 4)


@no_inline
def consume(t: Tracked):
    var chunk = next_chunk(t)
    while not chunk.done:  # the condition reads a field of `chunk`
        chunk = next_chunk(t)  # and the body reassigns `chunk`


def main():
    var counts = Counts()
    var p = Pointer(to=counts).unsafe_origin_cast[MutUntrackedOrigin]()
    consume(Tracked(p))
    # Each copy is destroyed once, plus the argument itself: drops == copies + 1.
    print("copies", p[].copies, "drops", p[].drops, "(expect drops == copies + 1)")
    _ = counts^
