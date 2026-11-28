"""Associated-field layouts agree for construction, access, moves and cleanup."""
from std.testing import assert_equal


trait Value(Deinitable):
    comptime Out: Movable & Deinitable


struct Text(Value):
    comptime Out = String


trait CopyValue(Copyable, Deinitable):
    comptime Out: Copyable & Deinitable


struct CopyText(CopyValue, Copyable):
    comptime Out = String


struct CopyNumber(CopyValue, Copyable):
    comptime Out = Int


@fieldwise_init
struct CopyHolder[T: CopyValue](Copyable):
    var value: Self.T.Out


comptime Counts = Pointer[Int, MutUntrackedOrigin]


struct Piece(Movable):
    var counts: Counts
    var data: List[Int]
    var label: String

    def __init__(out self, counts: Counts, number: Int):
        self.counts = counts
        self.data = [number, number + 1]
        self.label = "piece"
        counts[unsafe_offset=0] += 1

    def __deinit__(deinit self):
        self.counts[unsafe_offset=1] += 1


struct Owned(Value):
    comptime Out = Piece


@fieldwise_init
struct Holder[T: Value](Movable):
    var value: Self.T.Out
    var after: String


struct Nested(Value):
    comptime Out = Holder[Owned]


struct Partial[T: Value](Movable):
    var first: Self.T.Out
    var count: Int
    var last: String

    @no_inline
    def __init__(out self, var value: Self.T.Out, fail: Bool) raises:
        self.first = value^
        self.count = 2
        for i in range(self.count):
            if fail and i == 1:
                raise Error("partial initialization")
        self.last = "complete"


@no_inline
def identity[T: Value](var value: Holder[T]) -> Holder[T]:
    return value^


@no_inline
def exercise(counts: Counts, index: Int) raises:
    var copyable = CopyHolder[CopyText]("original")
    var copied = copyable.copy()
    copied.value += " copy"
    assert_equal(copyable.value, "original")
    assert_equal(copied.value, "original copy")
    var number = CopyHolder[CopyNumber](index)
    assert_equal(number.value, index)
    var text = Holder[Text]("ok", "tail")
    assert_equal(text.value, "ok")
    text.value += "!"
    assert_equal(text.value, "ok!")
    assert_equal(text.after, "tail")
    var outer = Holder[Nested](
        Holder[Owned](Piece(counts, index), "inner"), "outer"
    )
    assert_equal(outer.value.value.data[1], index + 1)
    var moved = identity(outer^)
    assert_equal(moved.value.after, "inner")
    moved.value.value = Piece(counts, index + 10)
    assert_equal(moved.value.value.data[0], index + 10)
    _ = moved^
    for mode in range(2):
        var fail = Bool(mode)
        var caught = False
        try:
            var partial = Partial[Owned](Piece(counts, index), fail)
            assert_equal(partial.first.data[0], index)
            assert_equal(partial.last, "complete")
            _ = partial^
        except:
            caught = True
        assert_equal(caught, fail)


def main() raises:
    # All observations complete before the owner of the untracked counters dies.
    var counts: List[Int] = [0, 0]
    var ptr = Counts(unsafe_from_address=Int(counts.unsafe_ptr()))
    for i in range(1000):
        exercise(ptr, i)
        assert_equal(counts[0], (i + 1) * 4)
        assert_equal(counts[1], counts[0])
    print("PASS associated fields; created", counts[0], "destroyed", counts[1])
    _ = counts^
