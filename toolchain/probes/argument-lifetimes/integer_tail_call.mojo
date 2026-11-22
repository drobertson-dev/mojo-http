"""Caller stack addresses stay valid when hidden in integers or aggregates."""
from std.memory.alloc import unsafe_alloc
from std.sys import argv


@no_inline
def read_address(address: Int) -> Int:
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=address)
    return p[] + p[unsafe_offset=1]


@no_inline
def read_address_other(address: Int) -> Int:
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=address)
    return p[unsafe_offset=1] + p[]


@no_inline
def fill_address(address: Int):
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=address)
    p[] = 40
    p[unsafe_offset=1] = 2


@fieldwise_init
struct Address(TrivialRegisterPassable):
    var value: Int


@no_inline
def read_aggregate(address: Address) -> Int:
    return read_address(address.value)


@no_inline
def integer_cases(choice: Bool):
    var bytes = Array[Int, 3](fill=0)
    bytes[0] = 7
    bytes[1] = 40
    bytes[2] = 2
    var address = Int(bytes.unsafe_ptr()) + 8
    print("integer read", read_address(address))
    print("aggregate read", read_aggregate(Address(address)))
    var selected: def(
        Int
    ) thin -> Int = read_address if choice else read_address_other
    print("indirect read", selected(address))
    var fresh = Array[Int, 2](fill=0)
    fill_address(Int(fresh.unsafe_ptr()))
    print("integer write", fresh[0] + fresh[1])
    var local = 42
    var tracked = Pointer(to=local)
    print("tracked control", tracked[])
    var heap = unsafe_alloc[Int](2)
    fill_address(Int(heap))
    print("heap control", read_address(Int(heap)))
    heap.unsafe_free()
    _ = fresh^
    _ = bytes^
    _ = local


def main():
    var args = argv()
    integer_cases(len(args) > 1)
