"""Copied readiness records shared by kqueue and epoll.

The names and 32-byte representation retain the kqueue ABI, so macOS can fill
the buffer directly. Linux translates its independent epoll_event ABI into
these records before returning from wait. Tokens are opaque integers, never
pointers. Only macOS supplies a readable-byte hint in data; Linux leaves it zero.
"""

comptime EVFILT_READ = Int16(-1)
comptime EVFILT_WRITE = Int16(-2)
comptime EVFILT_USER = Int16(-10)
comptime EV_DELETE = UInt16(0x0002)
comptime EV_RECEIPT = UInt16(0x0040)
comptime EV_ERROR = UInt16(0x4000)
comptime EV_EOF = UInt16(0x8000)


@fieldwise_init
struct KEvent(TrivialRegisterPassable):
    var ident: UInt64
    var filter: Int16
    var flags: UInt16
    var fflags: UInt32
    var data: Int64
    var udata: UInt64


@fieldwise_init
struct TimeSpec(TrivialRegisterPassable):
    var sec: Int64
    var nsec: Int64


trait PollerBackend(Deinitable, Movable):
    """Statically selected native poller; all state belongs to its worker."""

    def __init__(out self, capacity: Int = 256) raises:
        ...

    def get_descriptor(self) -> Int:
        ...

    def release_descriptor(mut self) -> Int:
        ...

    def add(
        mut self,
        fd: Int,
        token: UInt64,
        write: Bool = False,
        clear: Bool = False,
    ) -> Int:
        ...

    def remove(mut self, fd: Int, write: Bool = False) -> Int:
        ...

    def remove_batch(mut self, changes: Int, count: Int) -> Int:
        ...

    def removal_call_count(self, count: Int) -> Int:
        ...

    def forget_call_count(self, fd: Int) -> Int:
        ...

    def forget(mut self, fd: Int) -> Int:
        ...

    def wake_fd(self) -> Int:
        ...

    def wake(self) -> Int:
        ...

    def wait(mut self, timeout_ns: Int) -> Int:
        ...

    def event(self, i: Int) -> KEvent:
        ...

    def _set_ticket(mut self, i: Int, ticket: UInt64):
        ...
