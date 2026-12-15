# Report 22: an indexed `_Global` is taken out of its table before its
# finalizer is called.
#
# The value's destructor looks its own global up while it is destroyed, as
# an interpreter handle does at shutdown, and must find itself.
# Expected: "initialized", then "finalized, and found itself".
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
                abort("the lookup made a second value during finalization")
            print("finalized, and found itself")
        except:
            abort("the lookup failed during finalization")


def create() -> Store:
    return Store()


comptime GLOBAL = _Global["report22.indexed_global", create]


def main() raises:
    _ = GLOBAL.get_or_create_indexed_ptr(_Global._unused)
    print("initialized")
