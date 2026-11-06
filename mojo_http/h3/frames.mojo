"""HTTP/3 frames, stream types, settings and error codes (RFC 9114,
sections 6, 7 and 8).

A frame is a type and a length, both QUIC variable-length integers, then
the payload. `frame_header` reads the first two; `put_frame_header`
writes them. SETTINGS are read (`read_settings`, refusing HTTP/2's
settings and repeats) and written (`put_settings`: this server's).
"""

from mojo_http.http.buffer import ByteBuf
from mojo_http.quic.packet import get_varint, put_varint, varint_size

comptime H3_DATA = 0x00
comptime H3_HEADERS = 0x01
comptime H3_CANCEL_PUSH = 0x03
comptime H3_SETTINGS = 0x04
comptime H3_PUSH_PROMISE = 0x05
comptime H3_GOAWAY = 0x07
comptime H3_MAX_PUSH_ID = 0x0D

comptime STREAM_CONTROL = 0x00
comptime STREAM_PUSH = 0x01
comptime STREAM_QPACK_ENCODER = 0x02
comptime STREAM_QPACK_DECODER = 0x03

comptime SETTINGS_QPACK_MAX_TABLE_CAPACITY = 0x01
comptime SETTINGS_MAX_FIELD_SECTION_SIZE = 0x06
comptime SETTINGS_QPACK_BLOCKED_STREAMS = 0x07
comptime SETTINGS_ENABLE_CONNECT_PROTOCOL = 0x08
"""RFC 9220 3: the extended CONNECT (WebSockets over HTTP/3)."""

comptime H3_NO_ERROR = 0x100
comptime H3_GENERAL_PROTOCOL_ERROR = 0x101
comptime H3_INTERNAL_ERROR = 0x102
comptime H3_STREAM_CREATION_ERROR = 0x103
comptime H3_CLOSED_CRITICAL_STREAM = 0x104
comptime H3_FRAME_UNEXPECTED = 0x105
comptime H3_FRAME_ERROR = 0x106
comptime H3_EXCESSIVE_LOAD = 0x107
comptime H3_ID_ERROR = 0x108
comptime H3_SETTINGS_ERROR = 0x109
comptime H3_MISSING_SETTINGS = 0x10A
comptime H3_REQUEST_REJECTED = 0x10B
comptime H3_REQUEST_CANCELLED = 0x10C
comptime H3_REQUEST_INCOMPLETE = 0x10D
comptime H3_MESSAGE_ERROR = 0x10E


def is_http2_frame(t: Int) -> Bool:
    """HTTP/2 frame types HTTP/3 reserves and refuses (7.2.8): PRIORITY,
    PING, WINDOW_UPDATE, CONTINUATION."""
    return t == 0x02 or t == 0x06 or t == 0x08 or t == 0x09


def frame_header(p: Int, n: Int, mut frame_type: Int, mut length: Int) -> Int:
    """The bytes a frame's type and length take at `p`, or 0 if `n` bytes
    don't hold them yet."""
    var k = get_varint(p, n, frame_type)
    if k == 0:
        return 0
    var m = get_varint(p + k, n - k, length)
    if m == 0:
        return 0
    return k + m


def put_varint_buf(mut out: ByteBuf, v: Int):
    out.reserve(8)
    out.commit(put_varint(out.write_ptr(), v))


def put_frame_header(mut out: ByteBuf, frame_type: Int, length: Int):
    put_varint_buf(out, frame_type)
    put_varint_buf(out, length)


struct H3Settings(ImplicitlyCopyable, Movable):
    """The peer's settings; RFC 9114's defaults until they arrive."""

    var max_field_section_size: Int
    var qpack_max_table_capacity: Int
    var qpack_blocked_streams: Int
    var enable_connect_protocol: Int

    def __init__(out self):
        self.max_field_section_size = -1  # unlimited
        self.qpack_max_table_capacity = 0
        self.qpack_blocked_streams = 0
        self.enable_connect_protocol = 0


def read_settings(p: Int, n: Int, mut s: H3Settings) -> Int:
    """A SETTINGS frame's payload: 0, or H3_SETTINGS_ERROR (an HTTP/2
    setting, a repeat, SETTINGS_ENABLE_CONNECT_PROTOCOL other than 0 or 1),
    or H3_FRAME_ERROR (malformed). Unknown settings, grease among them, are
    ignored."""
    s = H3Settings()
    var seen = List[Int]()
    var at = 0
    while at < n:
        var id = 0
        var value = 0
        var k = get_varint(p + at, n - at, id)
        if k == 0:
            return H3_FRAME_ERROR
        at += k
        k = get_varint(p + at, n - at, value)
        if k == 0:
            return H3_FRAME_ERROR
        at += k
        if id == 0x02 or id == 0x03 or id == 0x04 or id == 0x05:
            return H3_SETTINGS_ERROR  # HTTP/2's (7.2.4.1)
        for i in range(len(seen)):
            if seen[i] == id:
                return H3_SETTINGS_ERROR
        seen.append(id)
        if id == SETTINGS_MAX_FIELD_SECTION_SIZE:
            s.max_field_section_size = value
        elif id == SETTINGS_QPACK_MAX_TABLE_CAPACITY:
            s.qpack_max_table_capacity = value
        elif id == SETTINGS_QPACK_BLOCKED_STREAMS:
            s.qpack_blocked_streams = value
        elif id == SETTINGS_ENABLE_CONNECT_PROTOCOL:
            if value > 1:
                return H3_SETTINGS_ERROR  # 0 or 1 (RFC 8441 3, which RFC 9220 follows)
            s.enable_connect_protocol = value
    return 0


def put_goaway(mut out: ByteBuf, stream_id: Int):
    """GOAWAY (RFC 9114 5.2, 7.2.6): requests on client streams from
    `stream_id` on won't be processed."""
    put_frame_header(out, H3_GOAWAY, varint_size(stream_id))
    put_varint_buf(out, stream_id)


def put_settings(mut out: ByteBuf, max_field_section_size: Int):
    """This server's SETTINGS frame: the field section size it takes, and
    the extended CONNECT (RFC 9220: WebSockets); a QPACK table capacity of
    0 and no blocked streams are the defaults, so they go unsaid."""
    var body = varint_size(SETTINGS_MAX_FIELD_SECTION_SIZE) + varint_size(max_field_section_size) + 2
    put_frame_header(out, H3_SETTINGS, body)
    put_varint_buf(out, SETTINGS_MAX_FIELD_SECTION_SIZE)
    put_varint_buf(out, max_field_section_size)
    put_varint_buf(out, SETTINGS_ENABLE_CONNECT_PROTOCOL)
    put_varint_buf(out, 1)
