"""_Global must destroy its initialized value before freeing its allocation."""
from std.ffi import _Global
from std.memory import OwnedPointer
from std.testing import assert_equal


struct Payload(Movable):
    var drops: Pointer[Int, MutUntrackedOrigin]
    var values: List[String]
    def __init__(out self, drops: Pointer[Int, MutUntrackedOrigin]):
        self.drops = drops
        self.values = List[String]()
        self.values.append(String("owned global payload") * 8)
    def __deinit__(deinit self):
        self.drops[] += 1


def empty() -> Payload:
    return Payload(Pointer[Int, MutUntrackedOrigin](unsafe_from_address=0))


def main() raises:
    var drops = OwnedPointer(0)
    var value = OwnedPointer(Payload(drops.ptr().unsafe_origin_cast[MutUntrackedOrigin]()))
    var raw = value^.unsafe_take_allocation().unsafe_leak().unsafe_bitcast[NoneType]()
    # Exercise exactly the registered teardown callback, independently of
    # exit ordering; the counter owner stays alive through the destruction.
    _Global["native.global_drop.regression", empty]._deinit_wrapper(raw)
    assert_equal(drops[],1)
    _ = drops^
    print("PASS _Global destroys its owned payload exactly once")
