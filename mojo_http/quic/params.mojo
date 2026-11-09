"""QUIC transport parameters (RFC 9000, section 18): what each endpoint
declares in its TLS handshake, in the `quic_transport_parameters`
extension (0x39, RFC 9001 8.2).

`TransportParams` holds the values (RFC 9000's defaults where a parameter
is absent); `read_params` decodes the peer's, refusing what section 18.2
forbids with TRANSPORT_PARAMETER_ERROR, and `write_params` encodes ours.
A server's own also carry `original_destination_connection_id`, the
`retry_source_connection_id` after a Retry, and an optional stateless
reset token; a client's must carry none of those.
"""

from .frames import RESET_TOKEN_LEN, TRANSPORT_PARAMETER_ERROR
from .packet import MAX_CID_LEN, get_varint, put_varint, varint_size

comptime TP_ORIGINAL_DCID = 0x00
comptime TP_MAX_IDLE_TIMEOUT = 0x01
comptime TP_STATELESS_RESET_TOKEN = 0x02
comptime TP_MAX_UDP_PAYLOAD_SIZE = 0x03
comptime TP_INITIAL_MAX_DATA = 0x04
comptime TP_INITIAL_MAX_STREAM_DATA_BIDI_LOCAL = 0x05
comptime TP_INITIAL_MAX_STREAM_DATA_BIDI_REMOTE = 0x06
comptime TP_INITIAL_MAX_STREAM_DATA_UNI = 0x07
comptime TP_INITIAL_MAX_STREAMS_BIDI = 0x08
comptime TP_INITIAL_MAX_STREAMS_UNI = 0x09
comptime TP_ACK_DELAY_EXPONENT = 0x0A
comptime TP_MAX_ACK_DELAY = 0x0B
comptime TP_DISABLE_ACTIVE_MIGRATION = 0x0C
comptime TP_PREFERRED_ADDRESS = 0x0D
comptime TP_ACTIVE_CID_LIMIT = 0x0E
comptime TP_INITIAL_SCID = 0x0F
comptime TP_RETRY_SCID = 0x10
comptime TP_VERSION_INFORMATION = 0x11
"""RFC 9368: the version in use, then those its sender would use."""

comptime _SEEN_WORDS = 0x11


@always_inline
def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def _set(addr: Int, v: Int):
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)[] = UInt8(v & 0xFF)


struct TransportParams(Copyable, Movable):
    """One endpoint's transport parameters. Connection IDs and the reset
    token are kept as bytes; `has_*` says whether one was sent."""

    var max_idle_timeout_ms: Int
    var max_udp_payload_size: Int
    var initial_max_data: Int
    var initial_max_stream_data_bidi_local: Int
    var initial_max_stream_data_bidi_remote: Int
    var initial_max_stream_data_uni: Int
    var initial_max_streams_bidi: Int
    var initial_max_streams_uni: Int
    var ack_delay_exponent: Int
    var max_ack_delay_ms: Int
    var disable_active_migration: Bool
    var active_connection_id_limit: Int
    var original_dcid: List[UInt8]
    var has_original_dcid: Bool
    var initial_scid: List[UInt8]
    var has_initial_scid: Bool
    var retry_scid: List[UInt8]
    var has_retry_scid: Bool
    var reset_token: List[UInt8]
    var has_preferred_address: Bool
    var version_information: List[UInt8]
    """Its value as it came, a multiple of four bytes (empty: not sent)."""

    def __init__(out self):
        """RFC 9000's defaults: what a peer gets for a parameter it leaves
        out."""
        self.max_idle_timeout_ms = 0
        self.max_udp_payload_size = 65527
        self.initial_max_data = 0
        self.initial_max_stream_data_bidi_local = 0
        self.initial_max_stream_data_bidi_remote = 0
        self.initial_max_stream_data_uni = 0
        self.initial_max_streams_bidi = 0
        self.initial_max_streams_uni = 0
        self.ack_delay_exponent = 3
        self.max_ack_delay_ms = 25
        self.disable_active_migration = False
        self.active_connection_id_limit = 2
        self.original_dcid = List[UInt8]()
        self.has_original_dcid = False
        self.initial_scid = List[UInt8]()
        self.has_initial_scid = False
        self.retry_scid = List[UInt8]()
        self.has_retry_scid = False
        self.reset_token = List[UInt8]()
        self.has_preferred_address = False
        self.version_information = List[UInt8]()


def _bytes(src: Int, n: Int) -> List[UInt8]:
    var out = List[UInt8](capacity=n)
    for i in range(n):
        out.append(UInt8(_byte(src + i)))
    return out^


def read_params(src: Int, n: Int, from_client: Bool, mut p: TransportParams) -> Int:
    """Decode the peer's parameters (the extension's body, `n` bytes):
    0, or TRANSPORT_PARAMETER_ERROR for a malformed or repeated one, a
    value out of range, or one a client may not send. Unknown parameters
    (grease among them) are skipped."""
    p = TransportParams()
    var seen = List[Bool](length=_SEEN_WORDS, fill=False)
    var at = 0
    while at < n:
        var id = 0
        var length = 0
        var k = get_varint(src + at, n - at, id)
        if k == 0:
            return TRANSPORT_PARAMETER_ERROR
        at += k
        k = get_varint(src + at, n - at, length)
        if k == 0 or length > n - at - k:
            return TRANSPORT_PARAMETER_ERROR
        at += k
        var v = src + at
        at += length
        if id == TP_VERSION_INFORMATION:
            if length == 0 or length % 4 != 0:
                return TRANSPORT_PARAMETER_ERROR
            p.version_information = _bytes(v, length)
            continue
        if id >= _SEEN_WORDS:
            continue
        if seen[id]:
            return TRANSPORT_PARAMETER_ERROR
        seen[id] = True
        if id == TP_ORIGINAL_DCID or id == TP_RETRY_SCID or id == TP_STATELESS_RESET_TOKEN or id == TP_PREFERRED_ADDRESS:
            if from_client:
                return TRANSPORT_PARAMETER_ERROR  # a server's alone (18.2)
        if id == TP_ORIGINAL_DCID or id == TP_INITIAL_SCID or id == TP_RETRY_SCID:
            if length > MAX_CID_LEN:
                return TRANSPORT_PARAMETER_ERROR
            if id == TP_ORIGINAL_DCID:
                p.original_dcid = _bytes(v, length)
                p.has_original_dcid = True
            elif id == TP_INITIAL_SCID:
                p.initial_scid = _bytes(v, length)
                p.has_initial_scid = True
            else:
                p.retry_scid = _bytes(v, length)
                p.has_retry_scid = True
            continue
        if id == TP_STATELESS_RESET_TOKEN:
            if length != RESET_TOKEN_LEN:
                return TRANSPORT_PARAMETER_ERROR
            p.reset_token = _bytes(v, length)
            continue
        if id == TP_PREFERRED_ADDRESS:
            p.has_preferred_address = True  # not used: no migration
            continue
        if id == TP_DISABLE_ACTIVE_MIGRATION:
            if length != 0:
                return TRANSPORT_PARAMETER_ERROR
            p.disable_active_migration = True
            continue
        # The rest are integers, each its varint and nothing more.
        var value = 0
        if get_varint(v, length, value) != length or length == 0:
            return TRANSPORT_PARAMETER_ERROR
        if id == TP_MAX_IDLE_TIMEOUT:
            p.max_idle_timeout_ms = value
        elif id == TP_MAX_UDP_PAYLOAD_SIZE:
            if value < 1200:
                return TRANSPORT_PARAMETER_ERROR
            p.max_udp_payload_size = value
        elif id == TP_INITIAL_MAX_DATA:
            p.initial_max_data = value
        elif id == TP_INITIAL_MAX_STREAM_DATA_BIDI_LOCAL:
            p.initial_max_stream_data_bidi_local = value
        elif id == TP_INITIAL_MAX_STREAM_DATA_BIDI_REMOTE:
            p.initial_max_stream_data_bidi_remote = value
        elif id == TP_INITIAL_MAX_STREAM_DATA_UNI:
            p.initial_max_stream_data_uni = value
        elif id == TP_INITIAL_MAX_STREAMS_BIDI:
            if value > 1 << 60:
                return TRANSPORT_PARAMETER_ERROR
            p.initial_max_streams_bidi = value
        elif id == TP_INITIAL_MAX_STREAMS_UNI:
            if value > 1 << 60:
                return TRANSPORT_PARAMETER_ERROR
            p.initial_max_streams_uni = value
        elif id == TP_ACK_DELAY_EXPONENT:
            if value > 20:
                return TRANSPORT_PARAMETER_ERROR
            p.ack_delay_exponent = value
        elif id == TP_MAX_ACK_DELAY:
            if value >= 1 << 14:
                return TRANSPORT_PARAMETER_ERROR
            p.max_ack_delay_ms = value
        elif id == TP_ACTIVE_CID_LIMIT:
            if value < 2:
                return TRANSPORT_PARAMETER_ERROR
            p.active_connection_id_limit = value
    if not p.has_initial_scid:
        return TRANSPORT_PARAMETER_ERROR  # required of both (7.3)
    return 0


def _put_int(mut out: List[UInt8], id: Int, value: Int):
    var size = varint_size(value)
    var start = len(out)
    out.resize(start + varint_size(id) + varint_size(size) + size, 0)
    var at = Int(out.unsafe_ptr()) + start
    at += put_varint(at, id)
    at += put_varint(at, size)
    _ = put_varint(at, value)


def _put_bytes(mut out: List[UInt8], id: Int, data: List[UInt8]):
    var start = len(out)
    out.resize(start + varint_size(id) + varint_size(len(data)), 0)
    var at = Int(out.unsafe_ptr()) + start
    at += put_varint(at, id)
    _ = put_varint(at, len(data))
    for b in data:
        out.append(b)


def write_params(p: TransportParams, mut out: List[UInt8]):
    """Append our parameters (the extension's body): every value that
    differs from its default, the connection IDs given, the reset token
    if any."""
    var d = TransportParams()
    if p.has_original_dcid:
        _put_bytes(out, TP_ORIGINAL_DCID, p.original_dcid)
    if p.max_idle_timeout_ms != d.max_idle_timeout_ms:
        _put_int(out, TP_MAX_IDLE_TIMEOUT, p.max_idle_timeout_ms)
    if len(p.reset_token) == RESET_TOKEN_LEN:
        _put_bytes(out, TP_STATELESS_RESET_TOKEN, p.reset_token)
    if p.max_udp_payload_size != d.max_udp_payload_size:
        _put_int(out, TP_MAX_UDP_PAYLOAD_SIZE, p.max_udp_payload_size)
    if p.initial_max_data != 0:
        _put_int(out, TP_INITIAL_MAX_DATA, p.initial_max_data)
    if p.initial_max_stream_data_bidi_local != 0:
        _put_int(out, TP_INITIAL_MAX_STREAM_DATA_BIDI_LOCAL, p.initial_max_stream_data_bidi_local)
    if p.initial_max_stream_data_bidi_remote != 0:
        _put_int(out, TP_INITIAL_MAX_STREAM_DATA_BIDI_REMOTE, p.initial_max_stream_data_bidi_remote)
    if p.initial_max_stream_data_uni != 0:
        _put_int(out, TP_INITIAL_MAX_STREAM_DATA_UNI, p.initial_max_stream_data_uni)
    if p.initial_max_streams_bidi != 0:
        _put_int(out, TP_INITIAL_MAX_STREAMS_BIDI, p.initial_max_streams_bidi)
    if p.initial_max_streams_uni != 0:
        _put_int(out, TP_INITIAL_MAX_STREAMS_UNI, p.initial_max_streams_uni)
    if p.ack_delay_exponent != d.ack_delay_exponent:
        _put_int(out, TP_ACK_DELAY_EXPONENT, p.ack_delay_exponent)
    if p.max_ack_delay_ms != d.max_ack_delay_ms:
        _put_int(out, TP_MAX_ACK_DELAY, p.max_ack_delay_ms)
    if p.disable_active_migration:
        var start = len(out)
        out.resize(start + 2, 0)
        _ = put_varint(Int(out.unsafe_ptr()) + start, TP_DISABLE_ACTIVE_MIGRATION)
        _ = put_varint(Int(out.unsafe_ptr()) + start + 1, 0)
    if p.active_connection_id_limit != d.active_connection_id_limit:
        _put_int(out, TP_ACTIVE_CID_LIMIT, p.active_connection_id_limit)
    if p.has_initial_scid:
        _put_bytes(out, TP_INITIAL_SCID, p.initial_scid)
    if p.has_retry_scid:
        _put_bytes(out, TP_RETRY_SCID, p.retry_scid)
    if len(p.version_information) > 0:
        _put_bytes(out, TP_VERSION_INFORMATION, p.version_information)  # last: see `_choose_version`
