"""An associated field does not make uninitialized aggregate storage valid."""


trait Value(Deinitable):
    comptime Out: Movable & Deinitable


struct Text(Value):
    comptime Out = String


@fieldwise_init
struct Holder[T: Value](Movable):
    var value: Self.T.Out
    var sibling: String


def main():
    var h: Holder[Text]
    h.value = "first"
    print(h.sibling)
