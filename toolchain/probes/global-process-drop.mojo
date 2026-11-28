"""Process teardown destroys the live value registered by _Global."""
from std.ffi import _Global
from std.testing import assert_equal


struct Store(Movable):
    var values: List[String]

    def __init__(out self):
        self.values = List[String]()
        self.values.append(String("process-owned payload") * 16)

    def __deinit__(deinit self):
        print("PASS process global destroyed")


def create() -> Store:
    return Store()


comptime GLOBAL = _Global["native.global_process_drop", create]


def main() raises:
    assert_equal(len(GLOBAL.get_or_create_ptr()[].values), 1)
    print("PASS process global initialized")
