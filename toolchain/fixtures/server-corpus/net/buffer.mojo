"""Fixed-capacity, worker-local bytes with an exclusive I/O lease.

Handles share an allocation through a non-atomic reference count. They must
remain on one worker thread. An operation retains its own handle throughout
suspension; the allocation cannot move or disappear when the caller drops a
handle. Public access rejects a busy buffer, including reads during recv.
"""

from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.sys import align_of, size_of


struct _Buffer:
    var bytes: Pointer[UInt8, MutUntrackedOrigin]
    var size: Int
    var references: Int
    var leased: Bool

    def __init__(
        out self, bytes: Pointer[UInt8, MutUntrackedOrigin], size: Int
    ):
        self.bytes = bytes
        self.size = size
        self.references = 1
        self.leased = False
        for i in range(size):
            self.bytes[unsafe_offset=i] = 0


struct ByteBuffer(ImplicitlyCopyable):
    var _storage: Pointer[_Buffer, MutUntrackedOrigin]

    def __init__(out self, size: Int):
        if size < 0 or size > 0x7FFFFFFFFFFFFFFF - size_of[_Buffer]():
            abort("invalid buffer allocation size")
        # One aligned allocation owns both the stable control and its byte
        # tail. Copies/operations retain that allocation; the interior bytes
        # pointer is never freed separately. Reserve one byte even for size 0.
        var allocation = unsafe_alloc[UInt8](
            size_of[_Buffer]() + max(1, size), alignment=align_of[_Buffer]()
        )
        self._storage = allocation.unsafe_bitcast[_Buffer]()
        self._storage.unsafe_write(
            _Buffer(allocation.unsafe_offset(size_of[_Buffer]()), size)
        )

    def __init__(out self, *, copy: Self):
        self._storage = copy._storage
        if self._storage[].references >= (1 << 62):
            abort("buffer reference count exhausted")
        self._storage[].references += 1

    def __deinit__(deinit self):
        self._storage[].references -= 1
        if self._storage[].references == 0:
            # _Buffer contains only trivial fields; free the allocation base,
            # after the final retained handle and I/O lease have gone away.
            self._storage.unsafe_free()

    def size(self) -> Int:
        return self._storage[].size

    def busy(self) -> Bool:
        return self._storage[].leased

    def get(self, index: Int) -> Int:
        """Return a byte, or -1 for an invalid index or active I/O lease."""
        if self.busy() or index < 0 or index >= self.size():
            return -1
        return Int(self._storage[].bytes[unsafe_offset=index])

    def set(self, index: Int, value: Int) -> Bool:
        if (
            self.busy()
            or index < 0
            or index >= self.size()
            or value < 0
            or value > 255
        ):
            return False
        self._storage[].bytes[unsafe_offset=index] = UInt8(value)
        return True

    def fill(self, value: Int) -> Bool:
        if self.busy() or value < 0 or value > 255:
            return False
        for i in range(self.size()):
            self._storage[].bytes[unsafe_offset=i] = UInt8(value)
        return True

    def _acquire(self) -> Bool:
        if self.busy():
            return False
        self._storage[].leased = True
        return True

    def _release(self):
        self._storage[].leased = False

    def _address(self, offset: Int) -> Int:
        # Only a retained operation holding the exclusive lease uses this.
        return Int(self._storage[].bytes.unsafe_offset(offset))
