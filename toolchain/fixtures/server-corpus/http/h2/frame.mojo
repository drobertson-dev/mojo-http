"""RFC 9113 frame envelope. No scheduler, socket or TLS dependencies."""
from net.packet import Packet

comptime DATA = 0
comptime HEADERS = 1
comptime PRIORITY = 2
comptime RST_STREAM = 3
comptime SETTINGS = 4
comptime PUSH_PROMISE = 5
comptime PING = 6
comptime GOAWAY = 7
comptime WINDOW_UPDATE = 8
comptime CONTINUATION = 9
comptime END_STREAM = 1
comptime ACK = 1
comptime END_HEADERS = 4
comptime PADDED = 8
comptime PRIORITY_FLAG = 32
comptime MAX_FRAME = 16384
comptime PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
comptime NEED_MORE = -1
comptime NO_ERROR = 0
comptime PROTOCOL_ERROR = 1
comptime INTERNAL_ERROR = 2
comptime FLOW_CONTROL_ERROR = 3
comptime SETTINGS_TIMEOUT = 4
comptime STREAM_CLOSED = 5
comptime FRAME_SIZE_ERROR = 6
comptime REFUSED_STREAM = 7
comptime CANCEL = 8
comptime COMPRESSION_ERROR = 9
comptime ENHANCE_YOUR_CALM = 11


def u32(bytes: List[UInt8], at: Int = 0) -> Int:
    return (
        Int(bytes[at]) << 24
        | Int(bytes[at + 1]) << 16
        | Int(bytes[at + 2]) << 8
        | Int(bytes[at + 3])
    )


def put32(mut bytes: List[UInt8], value: Int):
    for shift in range(24, -1, -8):
        bytes.append(UInt8((value >> shift) & 255))


struct Frame(Movable):
    var kind: Int
    var flags: Int
    var stream: Int
    var payload: List[UInt8]

    def __init__(out self, kind: Int = 0, flags: Int = 0, stream: Int = 0):
        self.kind = kind
        self.flags = flags
        self.stream = stream
        self.payload = List[UInt8]()

    def decode(mut self, mut input: Packet) -> Int:
        if input.readable() < 9:
            return NEED_MORE
        var p = Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=input.read_ptr()
        )
        var n = (
            Int(p[]) << 16
            | Int(p[unsafe_offset=1]) << 8
            | Int(p[unsafe_offset=2])
        )
        if n > MAX_FRAME:
            return FRAME_SIZE_ERROR
        if input.readable() < n + 9:
            return NEED_MORE
        self.kind = Int(p[unsafe_offset=3])
        self.flags = Int(p[unsafe_offset=4])
        self.stream = (
            (Int(p[unsafe_offset=5]) & 127) << 24
            | Int(p[unsafe_offset=6]) << 16
            | Int(p[unsafe_offset=7]) << 8
            | Int(p[unsafe_offset=8])
        )
        self.payload.clear()
        self.payload.extend(Span(unsafe_ptr=p.unsafe_offset(9), length=n))
        input.consume(n + 9)
        return 0

    def encode(self, mut output: Packet) -> Bool:
        var n = len(self.payload)
        if n > MAX_FRAME or self.stream < 0 or self.stream > 0x7FFFFFFF:
            return False
        if not output.reserve(n + 9):
            return False
        for shift in range(16, -1, -8):
            output.append_byte(UInt8((n >> shift) & 255))
        output.append_byte(UInt8(self.kind))
        output.append_byte(UInt8(self.flags))
        for shift in range(24, -1, -8):
            output.append_byte(UInt8((self.stream >> shift) & 255))
        output.append(Int(self.payload.unsafe_ptr()), n)
        return not output.failed


def fragment(
    frame: Frame, mut start: Int, mut end: Int, mut dependency: Int
) -> Int:
    """Strip padding and optional HEADERS priority fields, without allocating.
    """
    start = 0
    end = len(frame.payload)
    dependency = -1
    if frame.flags & PADDED:
        if end == 0:
            return PROTOCOL_ERROR
        start = 1
        end -= Int(frame.payload[0])
    if frame.kind == HEADERS and (frame.flags & PRIORITY_FLAG):
        if len(frame.payload) - start < 5:
            return FRAME_SIZE_ERROR
        dependency = u32(frame.payload, start) & 0x7FFFFFFF
        start += 5
    if end < start:
        return PROTOCOL_ERROR
    return 0
