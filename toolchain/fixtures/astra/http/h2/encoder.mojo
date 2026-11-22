"""Bounded response HPACK state, advanced only when a block enters wire order.

Slot heads remain independently valid literal blocks until emission. Reencoding
borrows their storage synchronously; the table copies bytes it retains. Its
bounded compacting ring follows the companion's encoder design.
"""
from .hpack import integer, append_integer, MAX_HEADER_BYTES
from .tables import static_name, static_value


def byte(address: Int) -> UInt8:
    return Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address)[]


def same(a: Int, b: Int, n: Int) -> Bool:
    for i in range(n):
        if byte(a + i) != byte(b + i):
            return False
    return True


def matches(address: Int, n: Int, value: StringSpan) -> Bool:
    return n == value.byte_length() and same(
        address, Int(value.unsafe_ptr()), n
    )


def secret(address: Int, n: Int) -> Bool:
    return (
        matches(address, n, "set-cookie")
        or matches(address, n, "cookie")
        or matches(address, n, "authorization")
        or matches(address, n, "proxy-authorization")
    )


def raw_string(mut output: List[UInt8], address: Int, n: Int):
    append_integer(output, n, 7, 0)
    for i in range(n):
        output.append(byte(address + i))


struct Encoder(Movable):
    var limit: Int
    var used: Int
    var data: List[UInt8]
    var ring: List[Int]
    var start: Int
    var end: Int
    var oldest: Int
    var count: Int
    var update_low: Int
    var update_to: Int
    var mutations: UInt64
    var cached_source: List[UInt8]
    var cached_output: List[UInt8]
    var cache_valid: Bool
    comptime CAPACITY = 4096
    comptime SLOTS = Self.CAPACITY // 32 + 1

    def __init__(out self):
        self.limit = Self.CAPACITY
        self.used = 0
        self.data = List[UInt8](length=2 * Self.CAPACITY + 64, fill=0)
        self.ring = List[Int](length=3 * Self.SLOTS, fill=0)
        self.start = 0
        self.end = 0
        self.oldest = 0
        self.count = 0
        self.update_low = -1
        self.update_to = -1
        self.mutations = 0
        self.cached_source = List[UInt8]()
        self.cached_output = List[UInt8]()
        self.cache_valid = False

    def evict(mut self, limit: Int):
        while self.used > limit and self.count:
            var slot = self.oldest
            var n = self.ring[3 * slot + 1] + self.ring[3 * slot + 2]
            self.used -= n + 32
            self.start = self.ring[3 * slot] + n
            self.oldest = (self.oldest + 1) % Self.SLOTS
            self.count -= 1
        if not self.count:
            self.start = 0
            self.end = 0

    def set_peer_limit(mut self, peer: Int):
        var limit = max(0, min(Self.CAPACITY, peer))
        if limit == self.limit:
            return
        self.limit = limit
        self.cache_valid = False
        self.evict(limit)
        self.update_low = limit if self.update_low < 0 else min(
            self.update_low, limit
        )
        self.update_to = limit

    def begin(mut self, mut output: List[UInt8]):
        output.clear()
        if self.update_to >= 0:
            if self.update_low < self.update_to:
                append_integer(output, self.update_low, 5, 0x20)
            append_integer(output, self.update_to, 5, 0x20)
            self.update_low = -1
            self.update_to = -1

    def insert(mut self, name: Int, nl: Int, value: Int, vl: Int):
        self.cache_valid = False
        self.mutations += 1
        var n = nl + vl
        self.evict(self.limit - n - 32)
        if self.end + n > len(self.data):
            var live = self.end - self.start
            for i in range(live):
                self.data[i] = self.data[self.start + i]
            for i in range(self.count):
                var slot = (self.oldest + i) % Self.SLOTS
                self.ring[3 * slot] -= self.start
            self.start = 0
            self.end = live
        for i in range(nl):
            self.data[self.end + i] = byte(name + i)
        for i in range(vl):
            self.data[self.end + nl + i] = byte(value + i)
        var slot = (self.oldest + self.count) % Self.SLOTS
        self.ring[3 * slot] = self.end
        self.ring[3 * slot + 1] = nl
        self.ring[3 * slot + 2] = vl
        self.end += n
        self.count += 1
        self.used += n + 32

    def field(
        mut self,
        mut output: List[UInt8],
        name: Int,
        nl: Int,
        value: Int,
        vl: Int,
        index: Int,
        never: Bool,
    ):
        # These addresses borrow the current slot head or static table. Both
        # owners survive this call, and insertion copies retained bytes.
        var private = never or secret(name, nl)
        if not private and index:
            if index == 8:
                for i in range(8, 15):
                    if matches(value, vl, static_value(i)):
                        append_integer(output, i, 7, 0x80)
                        return
            elif matches(value, vl, static_value(index)):
                append_integer(output, index, 7, 0x80)
                return
        var name_index = index
        if not private:
            var base = Int(self.data.unsafe_ptr())
            for i in range(1, self.count + 1):
                var slot = (self.oldest + self.count - i) % Self.SLOTS
                if self.ring[3 * slot + 1] != nl:
                    continue
                var at = base + self.ring[3 * slot]
                if not same(name, at, nl):
                    continue
                if self.ring[3 * slot + 2] == vl and same(value, at + nl, vl):
                    append_integer(output, 61 + i, 7, 0x80)
                    return
                if not name_index:
                    name_index = 61 + i
        var indexed = not private and nl + vl + 32 <= self.limit // 4
        append_integer(
            output,
            name_index,
            6 if indexed else 4,
            0x40 if indexed else 0x10 if private else 0,
        )
        if not name_index:
            raw_string(output, name, nl)
        raw_string(output, value, vl)
        if indexed:
            self.insert(name, nl, value, vl)

    def encode(mut self, source: List[UInt8], mut output: List[UInt8]) -> Bool:
        """Reencode the validated literal format produced by codec.start.

        A false result is an internal format error and must close the connection;
        no caller may resume using a partly advanced compression context.
        """
        if (
            self.cache_valid
            and len(source) == len(self.cached_source)
            and same(
                Int(source.unsafe_ptr()),
                Int(self.cached_source.unsafe_ptr()),
                len(source),
            )
        ):
            output.clear()
            for b in self.cached_output:
                output.append(b)
            return True
        var mutations = self.mutations
        var updating = self.update_to >= 0
        self.cache_valid = False
        self.begin(output)
        var at = 0
        var base = Int(source.unsafe_ptr())
        if len(source) and source[0] == 0x20:
            at = (
                1  # The temporary block's empty-table marker is not wire state.
            )
        while at < len(source):
            var first = Int(source[at])
            if first & 0xE0:
                return False
            var index = 0
            if not integer(source, at, 4, index) or index > 61:
                return False
            var name: Int
            var nl = 0
            if index:
                var literal = static_name(index)
                name = Int(literal.unsafe_ptr())
                nl = literal.byte_length()
            else:
                if at >= len(source) or source[at] & 128:
                    return False
                if not integer(source, at, 7, nl) or nl > len(source) - at:
                    return False
                name = base + at
                at += nl
            var vl = 0
            if at >= len(source) or source[at] & 128:
                return False
            if not integer(source, at, 7, vl) or vl > len(source) - at:
                return False
            self.field(
                output, name, nl, base + at, vl, index, (first & 0x10) != 0
            )
            at += vl
        if len(output) > MAX_HEADER_BYTES + 16:
            return False
        # Only a block containing no inserts or table-size updates can repeat
        # verbatim. Any later insert/resize invalidates these dynamic indexes.
        if not updating and mutations == self.mutations and len(source) <= 1024:
            self.cached_source.clear()
            self.cached_source.reserve(len(source))
            for b in source:
                self.cached_source.append(b)
            self.cached_output.clear()
            self.cached_output.reserve(len(output))
            for b in output:
                self.cached_output.append(b)
            self.cache_valid = True
        return True
