"""An indexed global stays discoverable until its finalizer returns."""
from std.ffi import _Global
from std.os import abort


struct Store(Movable):
    var value: Int

    def __init__(out self):
        self.value = 42

    def __deinit__(deinit self):
        try:
            var same = GLOBAL.get_or_create_indexed_ptr(_Global._unused)
            if Int(same) != Int(Pointer(to=self)):
                abort("Indexed lookup recreated the global during finalization")
            if same[].value != 42:
                abort("Indexed lookup lost the live global payload")
            print("PASS indexed global finalized with stable identity")
        except:
            abort("Indexed global lookup failed during finalization")


def create() -> Store:
    return Store()


comptime GLOBAL = _Global["native.global_indexed_drop", create]


def main() raises:
    _ = GLOBAL.get_or_create_indexed_ptr(_Global._unused)
    print("PASS indexed global initialized")
