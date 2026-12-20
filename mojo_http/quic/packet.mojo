"""QUIC's wire basics (RFC 9000): variable-length integers (section 16)
and packet headers (section 17).

A datagram holds one or more packets: long-header packets carry a Length,
so several can be coalesced, and a short-header packet runs to the end of
the datagram. `parse_header` reads one packet's header as far as its
packet number, which is still protected (`protection.mojo` removes that
and reads the rest); its `end` is where the next packet starts.

Everything takes addresses and lengths, as elsewhere in mojo_http, and
never reads past the length it is given.
"""

from std.bit import byte_swap
from std.memory import bitcast

comptime MAX_VARINT = (1 << 62) - 1
comptime MAX_CID_LEN = 20
"""The longest connection ID QUIC v1 allows."""

comptime FORM_LONG = 0x80
comptime FIXED_BIT = 0x40

comptime QUIC_V2 = 0x6B3343CF
"""RFC 9369: QUIC v1 under another version number, salt and labels, its long header
types rotated."""
comptime INITIAL = 0
comptime ZERO_RTT = 1
comptime HANDSHAKE = 2
comptime RETRY = 3
comptime ONE_RTT = 4
"""Not a long-header type: the short header's packets."""
comptime VERSION_NEGOTIATION = 5
"""Not a long-header type either: a long header with version 0."""

comptime HEADER_OK = 0
comptime HEADER_SHORT = -1
"""The bytes end before the header does."""
comptime HEADER_INVALID = -2
"""A header no QUIC v1 packet has (the fixed bit clear, a connection ID
too long, a Length past the datagram)."""


@always_inline
def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def varint_size(v: Int) -> Int:
    """Bytes the shortest encoding of `v` takes, or 0 if it can't be
    encoded."""
    if v < 0:
        return 0
    if v < 1 << 6:
        return 1
    if v < 1 << 14:
        return 2
    if v < 1 << 30:
        return 4
    if v <= MAX_VARINT:
        return 8
    return 0


def put_varint(dst: Int, v: Int, size: Int = 0) -> Int:
    """Write `v` in `size` bytes (its shortest encoding if 0): the bytes
    written, or 0 if it doesn't fit that size."""
    var n = varint_size(v)
    if n == 0:
        return 0
    if size != 0:
        if size < n or (size != 1 and size != 2 and size != 4 and size != 8):
            return 0
        n = size
    # Unaligned byte vectors. Each width includes the two-bit prefix.
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
    if n == 1:
        p[] = UInt8(v)
    elif n == 2:
        p.unsafe_store(bitcast[DType.uint8, 2](byte_swap(UInt16(v) | 0x4000)))
    elif n == 4:
        p.unsafe_store(bitcast[DType.uint8, 4](byte_swap(UInt32(v) | 0x80000000)))
    else:
        p.unsafe_store(bitcast[DType.uint8, 8](byte_swap(UInt64(v) | 0xC000000000000000)))
    return n


def get_varint(src: Int, n: Int, mut v: Int) -> Int:
    """Read a variable-length integer from the `n` bytes at `src`: the bytes
    it took, or 0 if they end first."""
    if n < 1:
        return 0
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src)
    var first = Int(p[])
    if first < 64:
        v = first
        return 1
    var size = 1 << (first >> 6)
    if size > n:
        return 0
    if size == 2:
        v = Int(byte_swap(bitcast[DType.uint16, 1](p.unsafe_load[width=2]())) & 0x3FFF)
    elif size == 4:
        v = Int(byte_swap(bitcast[DType.uint32, 1](p.unsafe_load[width=4]())) & 0x3FFFFFFF)
    else:
        v = Int(byte_swap(bitcast[DType.uint64, 1](p.unsafe_load[width=8]())) & 0x3FFFFFFFFFFFFFFF)
    return size


@fieldwise_init
struct Header(ImplicitlyCopyable, TrivialRegisterPassable):
    """A packet's header, up to its (protected) packet number. Offsets are
    from the packet's first byte."""

    var type: Int
    """INITIAL, ZERO_RTT, HANDSHAKE, RETRY, ONE_RTT or VERSION_NEGOTIATION."""
    var version: Int
    var dcid: Int
    """The Destination Connection ID's offset; `dcid_len` bytes."""
    var dcid_len: Int
    var scid: Int
    var scid_len: Int
    var token: Int
    """An Initial's token (a Retry's runs to its integrity tag)."""
    var token_len: Int
    var pn_offset: Int
    """Where the packet number starts (not for Retry or Version
    Negotiation)."""
    var end: Int
    """Where the packet ends: the next coalesced packet starts there."""

    @staticmethod
    def empty() -> Header:
        return Header(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


def parse_header(packet: Int, n: Int, short_dcid_len: Int, mut h: Header) -> Int:
    """Read the header of the packet at `packet` (`n` bytes to the end of
    the datagram). A short header's connection ID has no length on the
    wire: `short_dcid_len` is the length of this server's own. HEADER_OK,
    HEADER_SHORT or HEADER_INVALID."""
    if n < 1:
        return HEADER_SHORT
    var first = _byte(packet)
    h = Header.empty()
    if (first & FORM_LONG) == 0:
        if (first & FIXED_BIT) == 0:
            return HEADER_INVALID
        if n < 1 + short_dcid_len:
            return HEADER_SHORT
        h.type = ONE_RTT
        h.dcid = 1
        h.dcid_len = short_dcid_len
        h.pn_offset = 1 + short_dcid_len
        h.end = n
        return HEADER_OK
    if n < 6:
        return HEADER_SHORT
    var version = (_byte(packet + 1) << 24) | (_byte(packet + 2) << 16) | (_byte(packet + 3) << 8) | _byte(packet + 4)
    h.version = version
    var at = 5
    h.dcid_len = _byte(packet + at)
    h.dcid = at + 1
    at += 1 + h.dcid_len
    if at >= n:
        return HEADER_SHORT
    h.scid_len = _byte(packet + at)
    h.scid = at + 1
    at += 1 + h.scid_len
    if at > n:
        return HEADER_SHORT
    if version == 0:
        # Its connection IDs may be of any length (RFC 9000 17.2.1); the
        # versions it lists run to the end.
        h.type = VERSION_NEGOTIATION
        h.end = n
        return HEADER_OK
    if h.dcid_len > MAX_CID_LEN or h.scid_len > MAX_CID_LEN:
        return HEADER_INVALID
    if (first & FIXED_BIT) == 0:
        return HEADER_INVALID
    h.type = (first >> 4) & 0x03
    if version == QUIC_V2:
        h.type = (h.type + 3) & 0x03  # Retry 0, Initial 1, 0-RTT 2, Handshake 3
    if h.type == RETRY:
        if n - at < 16:
            return HEADER_SHORT
        h.token = at
        h.token_len = n - at - 16
        h.end = n
        return HEADER_OK
    if h.type == INITIAL:
        var token_len = 0
        var k = get_varint(packet + at, n - at, token_len)
        if k == 0:
            return HEADER_SHORT
        at += k
        if token_len > n - at:
            return HEADER_SHORT
        h.token = at
        h.token_len = token_len
        at += token_len
    var length = 0
    var k = get_varint(packet + at, n - at, length)
    if k == 0:
        return HEADER_SHORT
    at += k
    if length > n - at:
        return HEADER_INVALID
    h.pn_offset = at
    h.end = at + length
    return HEADER_OK
