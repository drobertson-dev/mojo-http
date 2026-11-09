"""QUIC frames (RFC 9000, section 19): reading them from a packet's
payload, and the transport error codes (section 20.1).

`read_frame` decodes one frame into a `Frame`, whose fields mean what the
frame type gives them (below), and returns where the next frame starts;
or a negative transport error code: FRAME_ENCODING_ERROR for a frame cut
short or with a value out of its range, PROTOCOL_VIOLATION for a frame
type in a longer encoding than it needs (12.4), and FRAME_ENCODING_ERROR
for a type QUIC v1 doesn't define. Whether a frame may appear in a packet
of a given type is `frame_allowed`'s (Table 3).

| Type | a | b | c | data |
|---|---|---|---|---|
| PADDING | bytes of padding | | | |
| ACK, ACK_ECN | largest acknowledged | ACK delay (encoded) | range count | the ranges after the first (`first_range` holds the first), then ECN counts in `ect0`, `ect1`, `ce` |
| RESET_STREAM | stream ID | error code | final size | |
| STOP_SENDING | stream ID | error code | | |
| CRYPTO | offset | | | the bytes |
| NEW_TOKEN | | | | the token |
| STREAM (0x08-0x0f) | stream ID | offset | | the bytes (`fin`) |
| MAX_DATA, DATA_BLOCKED | maximum | | | |
| MAX_STREAM_DATA, STREAM_DATA_BLOCKED | stream ID | maximum | | |
| MAX_STREAMS, STREAMS_BLOCKED (bidi, uni) | count | | | |
| NEW_CONNECTION_ID | sequence | retire prior to | | the ID; `token` the 16-byte reset token's offset |
| RETIRE_CONNECTION_ID | sequence | | | |
| PATH_CHALLENGE, PATH_RESPONSE | | | | the 8 bytes |
| CONNECTION_CLOSE (0x1c, 0x1d) | error code | frame type (0x1c) | | the reason |
| PING, HANDSHAKE_DONE | | | | |

Offsets are from the payload's start. Nothing is copied.
"""

from .packet import HANDSHAKE, INITIAL, ONE_RTT, ZERO_RTT, get_varint

comptime PADDING = 0x00
comptime PING = 0x01
comptime ACK = 0x02
comptime ACK_ECN = 0x03
comptime RESET_STREAM = 0x04
comptime STOP_SENDING = 0x05
comptime CRYPTO = 0x06
comptime NEW_TOKEN = 0x07
comptime STREAM = 0x08
"""0x08 to 0x0f: the low bits are OFF (4), LEN (2) and FIN (1)."""
comptime MAX_DATA = 0x10
comptime MAX_STREAM_DATA = 0x11
comptime MAX_STREAMS_BIDI = 0x12
comptime MAX_STREAMS_UNI = 0x13
comptime DATA_BLOCKED = 0x14
comptime STREAM_DATA_BLOCKED = 0x15
comptime STREAMS_BLOCKED_BIDI = 0x16
comptime STREAMS_BLOCKED_UNI = 0x17
comptime NEW_CONNECTION_ID = 0x18
comptime RETIRE_CONNECTION_ID = 0x19
comptime PATH_CHALLENGE = 0x1A
comptime PATH_RESPONSE = 0x1B
comptime CONNECTION_CLOSE = 0x1C
comptime CONNECTION_CLOSE_APP = 0x1D
comptime HANDSHAKE_DONE = 0x1E

# Transport error codes (RFC 9000 20.1).
comptime NO_ERROR = 0x00
comptime INTERNAL_ERROR = 0x01
comptime CONNECTION_REFUSED = 0x02
comptime FLOW_CONTROL_ERROR = 0x03
comptime STREAM_LIMIT_ERROR = 0x04
comptime STREAM_STATE_ERROR = 0x05
comptime FINAL_SIZE_ERROR = 0x06
comptime FRAME_ENCODING_ERROR = 0x07
comptime TRANSPORT_PARAMETER_ERROR = 0x08
comptime CONNECTION_ID_LIMIT_ERROR = 0x09
comptime PROTOCOL_VIOLATION = 0x0A
comptime INVALID_TOKEN = 0x0B
comptime APPLICATION_ERROR = 0x0C
comptime CRYPTO_BUFFER_EXCEEDED = 0x0D
comptime KEY_UPDATE_ERROR = 0x0E
comptime AEAD_LIMIT_REACHED = 0x0F
comptime NO_VIABLE_PATH = 0x10
comptime VERSION_NEGOTIATION_ERROR = 0x11
"""RFC 9368."""
comptime CRYPTO_ERROR = 0x0100
"""Plus the TLS alert (0x0100-0x01ff)."""

comptime MAX_STREAMS_LIMIT = 1 << 60
"""The most streams of one kind a MAX_STREAMS or STREAMS_BLOCKED may name."""
comptime RESET_TOKEN_LEN = 16
comptime _MAX_OFFSET = (1 << 62) - 1


@always_inline
def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@fieldwise_init
struct Frame(ImplicitlyCopyable, TrivialRegisterPassable):
    """One frame; see the module docs for what each field means by type."""

    var type: Int
    var a: Int
    var b: Int
    var c: Int
    var first_range: Int
    var data: Int
    var data_len: Int
    var fin: Bool
    var token: Int
    var ect0: Int
    var ect1: Int
    var ce: Int

    @staticmethod
    def empty() -> Frame:
        return Frame(0, 0, 0, 0, 0, 0, 0, False, 0, 0, 0, 0)


struct _Reader:
    """Varints and byte runs from [at, end) of a payload."""

    var base: Int
    var at: Int
    var end: Int
    var ok: Bool

    def __init__(out self, base: Int, at: Int, end: Int):
        self.base = base
        self.at = at
        self.end = end
        self.ok = True

    def varint(mut self) -> Int:
        if not self.ok:
            return 0
        var v = 0
        var k = get_varint(self.base + self.at, self.end - self.at, v)
        if k == 0:
            self.ok = False
            return 0
        self.at += k
        return v

    def bytes(mut self, n: Int) -> Int:
        """The offset of the next `n` bytes, taken."""
        if not self.ok or n < 0 or n > self.end - self.at:
            self.ok = False
            return 0
        var start = self.at
        self.at += n
        return start


def read_frame(payload: Int, n: Int, at: Int, mut f: Frame) -> Int:
    """Read the frame at `at` in the `n`-byte payload at `payload`: the
    offset of the next frame, or a negative transport error code."""
    if at >= n:
        return -FRAME_ENCODING_ERROR
    var r = _Reader(payload, at, n)
    var t = r.varint()
    if not r.ok:
        return -FRAME_ENCODING_ERROR
    if r.at - at > 1 and t < 64:
        return -PROTOCOL_VIOLATION  # every v1 type fits in one byte
    f = Frame.empty()
    f.type = t
    if t == PADDING:
        var k = r.at
        while k < n and _byte(payload + k) == 0:
            k += 1
        f.a = k - at
        return k
    if t == PING or t == HANDSHAKE_DONE:
        return r.at
    if t == ACK or t == ACK_ECN:
        f.a = r.varint()
        f.b = r.varint()
        f.c = r.varint()
        f.first_range = r.varint()
        if not r.ok or f.first_range > f.a:
            return -FRAME_ENCODING_ERROR
        f.data = r.at
        var smallest = f.a - f.first_range
        var i = 0
        while i < f.c:
            var gap = r.varint()
            var length = r.varint()
            if not r.ok:
                return -FRAME_ENCODING_ERROR
            var largest = smallest - gap - 2
            if largest < 0 or length > largest:
                return -FRAME_ENCODING_ERROR
            smallest = largest - length
            i += 1
        f.data_len = r.at - f.data
        if t == ACK_ECN:
            f.ect0 = r.varint()
            f.ect1 = r.varint()
            f.ce = r.varint()
        return r.at if r.ok else -FRAME_ENCODING_ERROR
    if t == RESET_STREAM:
        f.a = r.varint()
        f.b = r.varint()
        f.c = r.varint()
        return r.at if r.ok else -FRAME_ENCODING_ERROR
    if t == STOP_SENDING:
        f.a = r.varint()
        f.b = r.varint()
        return r.at if r.ok else -FRAME_ENCODING_ERROR
    if t == CRYPTO:
        f.a = r.varint()
        var length = r.varint()
        f.data = r.bytes(length)
        f.data_len = length
        if not r.ok or f.a + length > _MAX_OFFSET:
            return -FRAME_ENCODING_ERROR
        return r.at
    if t == NEW_TOKEN:
        var length = r.varint()
        f.data = r.bytes(length)
        f.data_len = length
        if not r.ok or length == 0:
            return -FRAME_ENCODING_ERROR
        return r.at
    if t >= STREAM and t <= 0x0F:
        f.a = r.varint()
        if (t & 0x04) != 0:
            f.b = r.varint()
        var length = r.varint() if (t & 0x02) != 0 else n - r.at
        if not r.ok:
            return -FRAME_ENCODING_ERROR
        f.data = r.bytes(length)
        f.data_len = length
        f.fin = (t & 0x01) != 0
        f.type = STREAM
        if not r.ok or f.b + length > _MAX_OFFSET:
            return -FRAME_ENCODING_ERROR
        return r.at
    if t == MAX_DATA or t == DATA_BLOCKED or t == RETIRE_CONNECTION_ID:
        f.a = r.varint()
        return r.at if r.ok else -FRAME_ENCODING_ERROR
    if t == MAX_STREAM_DATA or t == STREAM_DATA_BLOCKED:
        f.a = r.varint()
        f.b = r.varint()
        return r.at if r.ok else -FRAME_ENCODING_ERROR
    if t == MAX_STREAMS_BIDI or t == MAX_STREAMS_UNI or t == STREAMS_BLOCKED_BIDI or t == STREAMS_BLOCKED_UNI:
        f.a = r.varint()
        if not r.ok or f.a > MAX_STREAMS_LIMIT:
            return -FRAME_ENCODING_ERROR
        return r.at
    if t == NEW_CONNECTION_ID:
        f.a = r.varint()
        f.b = r.varint()
        var length = 0
        if r.ok and r.at < n:
            length = _byte(payload + r.at)
            r.at += 1
        else:
            r.ok = False
        f.data = r.bytes(length)
        f.data_len = length
        f.token = r.bytes(RESET_TOKEN_LEN)
        if not r.ok or length < 1 or length > 20 or f.b > f.a:
            return -FRAME_ENCODING_ERROR
        return r.at
    if t == PATH_CHALLENGE or t == PATH_RESPONSE:
        f.data = r.bytes(8)
        f.data_len = 8
        return r.at if r.ok else -FRAME_ENCODING_ERROR
    if t == CONNECTION_CLOSE or t == CONNECTION_CLOSE_APP:
        f.a = r.varint()
        if t == CONNECTION_CLOSE:
            f.b = r.varint()
        var length = r.varint()
        f.data = r.bytes(length)
        f.data_len = length
        return r.at if r.ok else -FRAME_ENCODING_ERROR
    return -FRAME_ENCODING_ERROR


def next_ack_range(payload: Int, n: Int, mut at: Int, mut largest: Int, mut smallest: Int) -> Bool:
    """Step from one acknowledged range [smallest, largest] to the next
    lower one, reading its Gap and ACK Range Length at `at` (which moves
    on). Start with the first range: `largest` the frame's `a`, `smallest`
    `a - first_range`, `at` its `data`; `read_frame` has checked them all."""
    var gap = 0
    var length = 0
    var k = get_varint(payload + at, n - at, gap)
    if k == 0:
        return False
    at += k
    k = get_varint(payload + at, n - at, length)
    if k == 0:
        return False
    at += k
    largest = smallest - gap - 2
    smallest = largest - length
    return largest >= 0 and smallest >= 0


def frame_allowed(frame_type: Int, packet_type: Int) -> Bool:
    """Whether a frame of this type may be in a packet of this type
    (RFC 9000, Table 3), as a server receives them: Initial and Handshake
    carry PADDING, PING, ACK, CRYPTO and a transport CONNECTION_CLOSE;
    0-RTT neither acknowledgments nor CRYPTO nor what only a server sends;
    1-RTT anything a client may send (not HANDSHAKE_DONE or NEW_TOKEN)."""
    var t = frame_type
    if packet_type == INITIAL or packet_type == HANDSHAKE:
        return t == PADDING or t == PING or t == ACK or t == ACK_ECN or t == CRYPTO or t == CONNECTION_CLOSE
    if t == HANDSHAKE_DONE or t == NEW_TOKEN:
        return False  # a server's to send
    if packet_type == ZERO_RTT:
        return not (t == ACK or t == ACK_ECN or t == CRYPTO or t == PATH_RESPONSE or t == RETIRE_CONNECTION_ID)
    return packet_type == ONE_RTT
