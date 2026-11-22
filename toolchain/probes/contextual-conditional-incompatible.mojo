"""Different constructor specializations must not be joined by a sugar rebind."""


struct Box[T: Copyable & Movable & Deinitable](Copyable):
    var value: Self.T

    @implicit
    def __init__(out self, value: Self.T):
        self.value = value.copy()

    def __init__(out self, *, copy: Self):
        self.value = copy.value.copy()


def different(flag: Bool):
    var value: Box = Int(1) if flag else Float64(2)
    _ = value^


def main():
    different(False)
