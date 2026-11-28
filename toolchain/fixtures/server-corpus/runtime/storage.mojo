"""Worker-local owned allocations, with explicit mutable payload access."""

from std.memory import OwnedPointer

comptime RawPtr = Pointer[NoneType, MutUntrackedOrigin]


struct StableOwned[T: Movable & Deinitable](Movable):
    """One owner of typed, fixed-address, interior-mutable storage.

    Borrowing the owner does not borrow its payload. Callers serialize mutable
    access on one worker and retain this owner through every untracked-pointer
    use, including suspension. Moving the owner does not move the allocation.
    """

    var pointer: Pointer[Self.T, MutUntrackedOrigin]

    def __init__(out self, var value: Self.T):
        var owned = OwnedPointer(value^)
        self.pointer = owned^.unsafe_take_allocation().unsafe_leak()

    def __deinit__(deinit self):
        _ = OwnedPointer[Self.T](unsafe_from_raw_pointer=self.pointer)


struct ErasedOwned(Movable):
    var pointer: RawPtr
    var _destroy: def(RawPtr) thin -> None

    def __init__[T: Movable & Deinitable](out self, var value: T):
        var owned = OwnedPointer(value^)
        self.pointer = (
            owned
            ^.unsafe_take_allocation().unsafe_leak().unsafe_bitcast[NoneType]()
        )
        self._destroy = Self.destroy[T]

    @staticmethod
    def destroy[T: Deinitable](pointer: RawPtr):
        _ = OwnedPointer[T](unsafe_from_raw_pointer=pointer.unsafe_bitcast[T]())

    def __deinit__(deinit self):
        self._destroy(self.pointer)
