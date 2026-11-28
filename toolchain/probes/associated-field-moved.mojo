"""Moving an associated field still invalidates that field."""


trait Value(Deinitable):
    comptime Out: Movable & Deinitable


struct Text(Value):
    comptime Out = String


@fieldwise_init
struct Holder[T: Value](Movable):
    var value: Self.T.Out
    var sibling: String


def main():
    var h = Holder[Text]("first", "second")
    var moved = h.value^
    print(h.value)
    print(moved)
