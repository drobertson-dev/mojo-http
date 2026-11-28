"""Fieldwise initialization, loop exits and errors preserve exact ownership."""
from std.testing import assert_equal

comptime Counts = Pointer[Int, MutUntrackedOrigin]


struct Piece(Movable):
    var counts: Counts
    var data: List[Int]

    def __init__(out self, counts: Counts, value: Int):
        self.counts = counts
        self.data = [value]
        counts[unsafe_offset=0] += 1

    def __deinit__(deinit self):
        self.counts[unsafe_offset=1] += 1


struct Partial(Movable):
    var first: Piece
    var count: Int
    var later: Piece

    @no_inline
    def __init__(out self, counts: Counts, count: Int, fail_at: Int) raises:
        self.first = Piece(counts, 11)
        self.count = count
        for _ in range(2):
            var cursor = 0
            while cursor < self.count:
                cursor += 1
            self.first.data.append(cursor)
            if fail_at == 1:
                raise Error("inside nested initialization")
        if fail_at == 2:
            raise Error("after nested initialization")
        self.later = Piece(counts, 22)
        # Replacing an initialized field still destroys exactly its old value.
        self.first = Piece(counts, 33)


@no_inline
def exercise(counts: Counts, n: Int) raises:
    var value = Partial(counts, n, 0)
    assert_equal(value.first.data[0], 33)
    assert_equal(value.later.data[0], 22)
    _ = value^
    for fail_at in range(1, 3):
        var caught = False
        try:
            var failed = Partial(counts, n, fail_at)
            _ = failed^
        except:
            caught = True
        assert_equal(caught, True)


def main() raises:
    # This owner remains alive until all untracked observations have finished.
    var counts: List[Int] = [0, 0]
    var ptr = Counts(unsafe_from_address=Int(counts.unsafe_ptr()))
    for i in range(100):
        exercise(ptr, i % 4)
        assert_equal(counts[0], (i + 1) * 5)
        assert_equal(counts[1], counts[0])
    print("initializer ownership", counts[0], counts[1])
    _ = counts^
