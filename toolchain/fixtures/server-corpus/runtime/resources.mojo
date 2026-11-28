"""Weak intrusive registry for worker-local resources with independent owners.

Registered nodes live inside address-stable resource allocations. Each resource
retains the worker containing this registry, unlinks before freeing its node,
and keeps itself alive through its retirement callback. The registry owns no
resource reference; it breaks resource cycles and discards payloads at shutdown.
All operations stay on the worker thread. Callback entry uses a raw registry
pointer so callback-driven unlinking never aliases a mutable whole-registry borrow.
"""
from std.os import abort


def _nothing(address: Int):
    pass


struct ResourceLink:
    var previous: Int
    var next: Int
    var registered: Bool
    var address: Int
    var retire: def(Int) thin -> None

    def __init__(out self, address: Int, retire: def(Int) thin -> None):
        self.previous = 0
        self.next = 0
        self.registered = False
        self.address = address
        self.retire = retire

    def __init__(out self):
        self = Self(0, _nothing)


struct ResourceRegistry(Sized):
    var head: Int
    var count: Int

    def __init__(out self):
        self.head = 0
        self.count = 0

    def __len__(self) -> Int:
        return self.count

    @staticmethod
    def insert(
        registry: Pointer[Self, MutUntrackedOrigin],
        node: Pointer[ResourceLink, MutUntrackedOrigin],
    ):
        if node[].registered:
            abort("resource already registered")
        node[].previous = 0
        node[].next = registry[].head
        if registry[].head:
            Pointer[ResourceLink, MutUntrackedOrigin](
                unsafe_from_address=registry[].head
            )[].previous = Int(node)
        registry[].head = Int(node)
        registry[].count += 1
        node[].registered = True

    @staticmethod
    def remove(
        registry: Pointer[Self, MutUntrackedOrigin],
        node: Pointer[ResourceLink, MutUntrackedOrigin],
    ):
        if not node[].registered:
            return
        if node[].previous:
            Pointer[ResourceLink, MutUntrackedOrigin](
                unsafe_from_address=node[].previous
            )[].next = node[].next
        else:
            registry[].head = node[].next
        if node[].next:
            Pointer[ResourceLink, MutUntrackedOrigin](
                unsafe_from_address=node[].next
            )[].previous = node[].previous
        node[].registered = False
        node[].previous = 0
        node[].next = 0
        registry[].count -= 1

    @staticmethod
    @no_inline
    def close(registry: Pointer[Self, MutUntrackedOrigin]):
        while registry[].head:
            var node = Pointer[ResourceLink, MutUntrackedOrigin](
                unsafe_from_address=registry[].head
            )
            var retire = node[].retire
            var address = node[].address
            Self.remove(registry, node)
            # The callback may free this node or unlink/free other resources.
            # Never inspect node again; re-read the current registry head.
            retire(address)
