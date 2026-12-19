# Report 08: `std.ffi._Global`'s teardown frees its value's storage without
# destroying the value. Expected: "destroyed" after the last line; on Mojo
# 1.2.0 it never prints.
from std.ffi import _Global


struct Noisy(Movable):
    var n: Int

    def __init__(out self):
        self.n = 1

    def __deinit__(deinit self):
        print("destroyed")


def _make() -> Noisy:
    return Noisy()


comptime G = _Global["global_teardown.noisy", _make]


def main() raises:
    print("value", G.get_or_create_ptr()[].n)
    print("main returns (expect 'destroyed' after this)")
