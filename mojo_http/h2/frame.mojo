"""HTTP/2 frames (RFC 9113 section 4): the 9-byte header, types, flags,
settings and error codes."""

from mojo_http.http.buffer import ByteBuf

comptime FRAME_HEADER = 9
comptime PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
comptime PREFACE_LEN = 24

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

comptime FLAG_END_STREAM = 0x1
comptime FLAG_ACK = 0x1
comptime FLAG_END_HEADERS = 0x4
comptime FLAG_PADDED = 0x8
comptime FLAG_PRIORITY = 0x20

comptime SETTINGS_HEADER_TABLE_SIZE = 1
comptime SETTINGS_ENABLE_PUSH = 2
comptime SETTINGS_MAX_CONCURRENT_STREAMS = 3
comptime SETTINGS_INITIAL_WINDOW_SIZE = 4
comptime SETTINGS_MAX_FRAME_SIZE = 5
comptime SETTINGS_MAX_HEADER_LIST_SIZE = 6
comptime SETTINGS_ENABLE_CONNECT_PROTOCOL = 8
"""RFC 8441, 3: the extended CONNECT (WebSockets over HTTP/2)."""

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
comptime CONNECT_ERROR = 10
comptime ENHANCE_YOUR_CALM = 11
comptime INADEQUATE_SECURITY = 12
comptime HTTP_1_1_REQUIRED = 13

comptime DEFAULT_WINDOW = 65535
comptime DEFAULT_MAX_FRAME = 16384
comptime MAX_WINDOW = 0x7FFFFFFF


@always_inline
def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def u24(p: Int) -> Int:
    return _b(p) << 16 | _b(p + 1) << 8 | _b(p + 2)


@always_inline
def u32(p: Int) -> Int:
    return _b(p) << 24 | _b(p + 1) << 16 | _b(p + 2) << 8 | _b(p + 3)


@always_inline
def frame_length(p: Int) -> Int:
    return u24(p)


@always_inline
def frame_type(p: Int) -> Int:
    return _b(p + 3)


@always_inline
def frame_flags(p: Int) -> Int:
    return _b(p + 4)


@always_inline
def frame_stream(p: Int) -> Int:
    return u32(p + 5) & 0x7FFFFFFF


def append_frame_header(mut out: ByteBuf, length: Int, kind: Int, flags: Int, stream: Int):
    out.reserve(FRAME_HEADER + (length if 0 <= length <= 0xFFFFFF else 0))
    _put_header(out.unsafe_tail(), length, kind, flags, stream)
    out.commit(FRAME_HEADER)


@always_inline
def _put_length(h: MutPointer[UInt8, ...], length: Int):
    h[unsafe_offset=0] = UInt8((length >> 16) & 255)
    h[unsafe_offset=1] = UInt8((length >> 8) & 255)
    h[unsafe_offset=2] = UInt8(length & 255)


@always_inline
def _put_header(h: MutPointer[UInt8, ...], length: Int, kind: Int, flags: Int, stream: Int):
    _put_length(h, length)
    h[unsafe_offset=3] = UInt8(kind)
    h[unsafe_offset=4] = UInt8(flags)
    _put_u32(h.unsafe_offset(5), stream & 0x7FFFFFFF)


@always_inline
def _put_u32(p: MutPointer[UInt8, ...], v: Int):
    p[unsafe_offset=0] = UInt8((v >> 24) & 255)
    p[unsafe_offset=1] = UInt8((v >> 16) & 255)
    p[unsafe_offset=2] = UInt8((v >> 8) & 255)
    p[unsafe_offset=3] = UInt8(v & 255)


def append_u32(mut out: ByteBuf, v: Int):
    out.reserve(4)
    _put_u32(out.unsafe_tail(), v)
    out.commit(4)


def append_setting(mut out: ByteBuf, id: Int, value: Int):
    out.append_byte(UInt8((id >> 8) & 255))
    out.append_byte(UInt8(id & 255))
    append_u32(out, value)
