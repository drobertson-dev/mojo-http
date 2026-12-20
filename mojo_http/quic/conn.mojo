"""A QUIC connection, server side (RFC 9000, 9001, 9002).

`QuicConn` is a state machine with no I/O of its own: the server hands it
each datagram from its peer (`on_datagram`), asks it for datagrams to send
(`next_datagram`) and when to call back (`deadline`, `on_timer`). Between
those, the application (HTTP/3) reads the client's streams and writes
answers (`stream_*`).

What it does:
- the handshake: Initial keys from the client's first Destination
  Connection ID, the TLS session (mojo_http.tls, over QUIC) fed from CRYPTO
  frames at each level, Handshake and 1-RTT keys installed as it makes
  them, HANDSHAKE_DONE once the client's Finished checks out, Initial keys
  dropped at the first Handshake packet and Handshake keys once confirmed;
- packets: opened and their frames handled per level (RFC 9000 Table 3),
  duplicates dropped, ACKs sent (at once during the handshake, then for
  every second ack-eliciting packet or after 25 ms);
- recovery (recovery.mojo): what a lost packet carried is sent again;
  probes on a timeout; the congestion window bounds what's in flight;
- streams: the client's, in order (ranges.mojo), within the flow control
  limits this end set and moves on as the application reads; ours, kept
  until acknowledged (sendbuf.mojo), within the client's limits;
- datagrams: Initial, Handshake and 1-RTT packets coalesced, one with an
  ack-eliciting Initial padded to 1200 bytes, and before the client's
  address is validated (its first Handshake packet) at most three times
  what it sent (8.1);
- closing: CONNECTION_CLOSE on an error, then silence; a peer's
  CONNECTION_CLOSE or the idle timeout ends it too;
- key updates (RFC 9001 6): the client's followed, and ours every
  _KEY_UPDATE_PACKETS packets (`_open_app`, `_maybe_update`).

After a Retry (the server's, server.mojo) the transport parameters name
the client's original Destination Connection ID and the Retry's; a client
whose token proved its address skips the amplification limit; and each
client gets a token for its next connection (NEW_TOKEN, `new_token`).

Path MTU discovery (RFC 9000 14.3, RFC 8899's search, simplified): the
datagrams start at 1350 bytes; once the handshake is confirmed, a probe (a
1-RTT packet of PING and padding, sent on its own: `probe_datagram`) tries
the most a 1500-byte link carries (1472 bytes over IPv4, 1452 over IPv6),
within the client's max_udp_payload_size. One acknowledged raises the size;
one lost three times narrows a binary search, which stops within 16 bytes.
A lost probe isn't congestion; persistent congestion at a raised size
goes back to 1350 and stops probing (a black hole). The socket sets
Don't Fragment (net/udp.mojo), so a probe too big is lost, not cut up.

Connection IDs (RFC 9000 5.1): the client gets as many of ours as it will hold, up
to _LOCAL_CIDS (the server makes them: `wants_cid`, `add_cid`), and ours it retires
go (`cids_gone`); we hold up to _PEER_CIDS of its, and retire what it asks.

A client that moves (RFC 9000 9): a packet from a new address that is its newest and
not just a probe moves the connection there (`_migrate`), whether the client chose to or
a NAT rebound it. Until a PATH_CHALLENGE comes back answered, the new address gets at most
three times what it sent; three unanswered and the connection goes back to the last
address it had proven, or ends. More than a new port starts congestion control, RTT and
path MTU over. Path validation's frames go in datagrams of their own (`path_datagram`),
filled to 1200 bytes where the limit allows, a response to where its challenge came from.

ECN (RFC 9000 13.4): how each packet came marked is counted, per packet number space,
and reported in ACK_ECN frames; a packet marked CE is acknowledged at once. Ours go out
ECT(0), 1-RTT only: the first ten until an acknowledgment shows the marks getting through,
all from then on; a client that doesn't report them, or reports fewer than it should,
gets no more (`_ecn_feedback`). Its reports of CE count as congestion.

QUIC v2 (RFC 9369), and choosing it (RFC 9368): a client that says it would take v2 gets
it, whichever it started in; it may go on sending Initials in the version it started in
until it sees ours (`_settle_version`).

Not yet: 0-RTT.
"""


from mojo_http.http.buffer import ByteBuf, copy_bytes
from mojo_http.platform.socket import AF_INET6, SockAddrIn6
from mojo_http.tls.crypto import random_bytes
from mojo_http.tls.keys import MAX_HASH
from mojo_http.tls.session import (
    QUIC_APP,
    QUIC_HANDSHAKE,
    QUIC_INITIAL,
    quic_cipher,
    quic_crypto,
    quic_free,
    quic_handshake_done,
    quic_output,
    quic_peer_params,
    quic_secrets,
    quic_session,
    tls_held,
)
from mojo_http.tls.keys import TLS_AES_128_GCM_SHA256

from .frames import (
    ACK,
    ACK_ECN,
    CONNECTION_CLOSE,
    CONNECTION_CLOSE_APP,
    CONNECTION_ID_LIMIT_ERROR,
    CRYPTO,
    CRYPTO_BUFFER_EXCEEDED,
    CRYPTO_ERROR,
    INTERNAL_ERROR,
    DATA_BLOCKED,
    FLOW_CONTROL_ERROR,
    FINAL_SIZE_ERROR,
    Frame,
    HANDSHAKE_DONE,
    MAX_DATA,
    MAX_STREAM_DATA,
    MAX_STREAMS_BIDI,
    MAX_STREAMS_UNI,
    NEW_CONNECTION_ID,
    NEW_TOKEN,
    NO_ERROR,
    PADDING,
    PATH_CHALLENGE,
    PATH_RESPONSE,
    PING,
    PROTOCOL_VIOLATION,
    RESET_STREAM,
    RESET_TOKEN_LEN,
    RETIRE_CONNECTION_ID,
    STOP_SENDING,
    STREAM,
    STREAM_DATA_BLOCKED,
    STREAM_LIMIT_ERROR,
    STREAM_STATE_ERROR,
    STREAMS_BLOCKED_BIDI,
    STREAMS_BLOCKED_UNI,
    TRANSPORT_PARAMETER_ERROR,
    VERSION_NEGOTIATION_ERROR,
    frame_allowed,
    next_ack_range,
    read_frame,
)
from .packet import (
    HANDSHAKE,
    HEADER_OK,
    INITIAL,
    ONE_RTT,
    ZERO_RTT,
    Header,
    parse_header,
    put_varint,
    varint_size,
)
from .packet import QUIC_V2
from .params import TransportParams, read_params, write_params
from std.sys import get_defined_int
from std.bit import count_trailing_zeros
from std.memory import pack_bits, unsafe_memset

from .protection import INITIAL_SECRET_LEN, QUIC_V1, TAG_LEN, PacketKeys, initial_secrets, next_secret
from .ranges import REASSEMBLY_FINAL_SIZE, REASSEMBLY_OK, REASSEMBLY_OVER, RangeSet, Reassembly
from .recovery import (
    APP_SPACE,
    HANDSHAKE_SPACE,
    INITIAL_SPACE,
    MAX_DATAGRAM,
    TIMEOUT_PROBE,
    Recovery,
    SentPacket,
)
from .sendbuf import SendBuffer

comptime CID_LEN = 8
"""The length of this server's connection IDs."""
comptime MAX_STREAMS = 256
"""Bidirectional streams the client may have open at once. A stream counts
until its response is acknowledged, not until it is sent, and a client
acknowledges every other packet: with 100 here a client that wanted 64 requests
in flight had 81% of them, waiting for the rest on MAX_STREAMS
(bench/README.md, "HTTP/3: what the client pays for")."""
comptime MAX_UNI_STREAMS = 16
comptime STREAM_WINDOW = 1 << 20
comptime CONN_WINDOW = 16 << 20
comptime IDLE_TIMEOUT_MS = 30_000
comptime ACK_DELAY_NS = 25_000_000
comptime _ACK_DELAY_MAX_US = 3_600_000_000
"""The largest ACK Delay taken from a frame, in microseconds (`_on_ack_ranges`)."""
comptime _DRAIN_MAX_NS = 3 * IDLE_TIMEOUT_MS * 1_000_000
"""The longest a closed connection is kept (the closing and draining periods are three
PTOs, RFC 9000 10.2; no estimate of the client's making keeps one longer than this)."""
comptime MIN_INITIAL_DATAGRAM = 1200
comptime RECEIVE_MAX = 1500
"""The largest datagram we take (our max_udp_payload_size)."""
comptime CRYPTO_WINDOW = 64 * 1024
"""How far past what TLS has read a CRYPTO frame may reach, at each level: the most
out-of-order handshake data kept (RFC 9000 7.5 asks for at least 4096)."""

comptime STATE_HANDSHAKE = 0
comptime STATE_OPEN = 1
comptime STATE_CLOSING = 2
"""We sent CONNECTION_CLOSE; nothing more but that."""
comptime STATE_DRAINING = 3
"""The peer closed, or we did and said so: wait out the drain, quietly."""
comptime STATE_CLOSED = 4

# What a sent packet carried that matters if it's lost (four Ints each).
comptime _EARLY_APP = 4
"""1-RTT packets kept that came before the client's Finished (`QuicConn.early_app`)."""
comptime _EARLY_RESENDS = 2
"""How many times a connection's flight goes again because the client showed it was
still waiting (`QuicConn._client_waiting`)."""
comptime _ITEM_CRYPTO = 1
"""level, offset, length"""
comptime _ITEM_STREAM = 2
"""stream ID, offset, length (fin in the kind: _ITEM_STREAM_FIN)"""
comptime _ITEM_STREAM_FIN = 3
comptime _ITEM_HANDSHAKE_DONE = 4
comptime _ITEM_MAX_DATA = 5
comptime _ITEM_MAX_STREAM_DATA = 6
"""stream ID"""
comptime _ITEM_MAX_STREAMS = 7
"""1 for bidirectional, 0 for unidirectional"""
comptime _ITEM_RESET = 8
"""stream ID"""
comptime _ITEM_NEW_TOKEN = 9
comptime _ITEM_PMTU = 10
"""the probe's size"""
comptime _ITEM_NEW_CID = 11
"""the connection ID's sequence number"""
comptime _ITEM_RETIRE_CID = 12
"""the connection ID's sequence number"""

comptime PMTU_MAX = 1500
"""The largest datagram path MTU discovery tries: a 1500-byte link's, less
the IP and UDP headers (`_path_max`)."""
comptime _PMTU_TRIES = 3
comptime _PMTU_STEP = 16

comptime _LOCAL_CIDS = 4
"""Connection IDs of ours a client may hold at once, if it'll hold that many."""
comptime _ISSUED_CIDS_MAX = 64
"""How many a connection is ever given: a client retiring them can't have us making
them for ever."""
comptime _PEER_CIDS = 4
"""Connection IDs of the client's we hold (our active_connection_id_limit)."""
comptime _RETIRING_CIDS_MAX = 2 * _PEER_CIDS
"""Its IDs we've retired and not had acknowledged, before we say it's too many
(RFC 9000 5.1.2)."""
comptime _PATH_TRIES = 3
comptime _PATH_RETRY_NS = 1_000_000_000
"""PATH_CHALLENGEs sent, and how long the longest wait is for each: about three PTOs in
all, on a new path whose RTT isn't known (RFC 9000 8.2.4)."""

comptime _PATH_DATAGRAM_MIN = 56
"""The least a packet holding a path validation frame needs, with a connection ID of
the longest length and its tag."""

comptime _ECT1 = 1
comptime _ECT0 = 2
comptime _CE = 3
comptime _ECN_TESTING = 0
comptime _ECN_CAPABLE = 1
comptime _ECN_FAILED = 2
comptime _ECN_TESTING_PACKETS = 10
"""Marked packets sent before an acknowledgment must show they're getting through."""

comptime SAME_ADDRESS = 0
comptime NEW_PORT = 1
comptime NEW_ADDRESS = 2


comptime _SPARE_STREAMS = MAX_STREAMS
comptime _SPARE_BUF = 64 * 1024
comptime _SPARE_BYTES = 256 * 1024
"""Retired streams are kept for reuse (QuicConn's `spare`): as many as can
be open at once, each with buffers up to _SPARE_BUF, all of them holding
at most _SPARE_BYTES of buffer (64 connections serving static files held
twice the memory with only the first two bounds)."""

comptime _KEY_UPDATE_PACKETS = get_defined_int["QUIC_KEY_UPDATE_PACKETS", 1 << 22]()
"""Packets our 1-RTT send keys protect before we update them: 4M, half
AES-GCM's limit. A build can lower it (`-D QUIC_KEY_UPDATE_PACKETS=200`, as
quic-check's server does) to exercise updates."""


@always_inline
def _copy(dst: Int, src: Int, n: Int):
    copy_bytes(dst, src, n)


def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _path_max(peer: List[UInt8]) -> Int:
    """The largest UDP payload a 1500-byte link carries to `peer` (a
    sockaddr's bytes): 1472 over IPv4 (an IPv4-mapped IPv6 address too),
    1452 over IPv6."""
    var sa = Pointer[SockAddrIn6, ImmUntrackedOrigin](unsafe_from_address=Int(peer.unsafe_ptr()))
    var six = sa[].family() == Int(AF_INET6) and sa[].address().mapped_ipv4() < 0
    return PMTU_MAX - (40 if six else 20) - 8


def _space(level: Int) -> Int:
    return level  # QUIC_INITIAL, QUIC_HANDSHAKE, QUIC_APP line up with the spaces


def _level_of(packet_type: Int) -> Int:
    if packet_type == INITIAL:
        return QUIC_INITIAL
    if packet_type == HANDSHAKE:
        return QUIC_HANDSHAKE
    if packet_type == ONE_RTT:
        return QUIC_APP
    return -1


def _version_at(addr: Int) -> Int:
    return (_byte(addr) << 24) | (_byte(addr + 1) << 16) | (_byte(addr + 2) << 8) | _byte(addr + 3)


def _set_version(addr: Int, version: Int):
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)
    for i in range(4):
        p[unsafe_offset=i] = UInt8((version >> (24 - 8 * i)) & 0xFF)


def _chosen_version(info: List[UInt8], current: Int) -> Int:
    """The version to use with a client whose version_information is `info` (empty if
    it sent none), in `current` now: v2 if it would rather have v2 than v1. A client
    lists its versions in its order of preference (RFC 9368 5), and though a server may
    choose by its own, one that puts v1 first is asking for v1."""
    var i = 4
    while i + 4 <= len(info):
        var version = _version_at(Int(info.unsafe_ptr()) + i)
        if version == QUIC_V2:
            return QUIC_V2
        if version == QUIC_V1:
            return current
        i += 4
    return current


def _choose_version(peer: Int, peer_len: Int, ours: Int, ours_len: Int):
    """`quic_session`'s hook: our version_information names the version chosen, and it's
    the last of our parameters, whose last eight bytes are the versions we'd use."""
    var theirs = TransportParams()
    if read_params(peer, peer_len, True, theirs) != 0:
        return  # `_settle_version` closes the connection
    var at = ours + ours_len - 12
    _set_version(at, _chosen_version(theirs.version_information, _version_at(at)))


def _put_var(mut b: ByteBuf, v: Int):
    b.reserve(8)
    b.commit(put_varint(b.write_ptr(), v))


def _same_bytes(a: Int, b: Int, n: Int) -> Bool:
    for i in range(n):
        if _byte(a + i) != _byte(b + i):
            return False
    return True


def _address_change(a: Int, b: Int) -> Int:
    """How the sockaddr at `b` differs from the one at `a`: SAME_ADDRESS, NEW_PORT
    or NEW_ADDRESS (a family or an IP address of its own)."""
    var x = Pointer[SockAddrIn6, ImmUntrackedOrigin](unsafe_from_address=a)
    var y = Pointer[SockAddrIn6, ImmUntrackedOrigin](unsafe_from_address=b)
    if x[].family() != y[].family():
        return NEW_ADDRESS
    if x[].family() == Int(AF_INET6):
        if x[].hi_be != y[].hi_be or x[].lo_be != y[].lo_be:
            return NEW_ADDRESS
    elif x[].flowinfo != y[].flowinfo:
        return NEW_ADDRESS  # an IPv4 sockaddr's address is where the flow label would be
    return SAME_ADDRESS if x[].port_be == y[].port_be else NEW_PORT


@fieldwise_init
struct _LocalCid(Copyable):
    """A connection ID of ours the client may use."""

    var seq: Int
    var cid: List[UInt8]
    var token: List[UInt8]
    """Its stateless reset token."""
    var pending: Bool
    """NEW_CONNECTION_ID is yet to go."""


@fieldwise_init
struct _PeerCid(Copyable):
    """A connection ID of the client's we may use."""

    var seq: Int
    var cid: List[UInt8]
    var token: List[UInt8]
    """Its stateless reset token (the first has none: a client can't say)."""


struct QStream(Movable):
    """One stream: the client's bytes in order, ours until acknowledged."""

    var id: Int
    var recv: Reassembly
    var recv_limit: Int
    """How far we let the client send (MAX_STREAM_DATA)."""
    var recv_limit_sent: Bool
    var send: SendBuffer
    var send_limit: Int
    """How far the client lets us send."""
    var reset: Bool
    """The client reset its side (RESET_STREAM)."""
    var stopped: Bool
    """The client asked us to stop sending (STOP_SENDING)."""
    var app: Int
    """The application's own state for the stream (HTTP/3)."""
    var reset_code: Int
    """We reset our side with this code (-1: not reset)."""
    var reset_pending: Bool
    var reset_acked: Bool
    """Our RESET_STREAM was acknowledged: until then the stream stays (its
    loss sends it again)."""

    def __init__(out self, id: Int, recv_limit: Int, send_limit: Int):
        self.id = id
        self.recv = Reassembly()
        self.recv_limit = recv_limit
        self.recv_limit_sent = True
        self.send = SendBuffer()
        self.send_limit = send_limit
        self.reset = False
        self.stopped = False
        self.app = 0
        self.reset_code = -1
        self.reset_pending = False
        self.reset_acked = False

    def reuse(mut self, id: Int, recv_limit: Int, send_limit: Int):
        """A retired stream's state made new for stream `id`, its buffers'
        capacity kept (QuicConn's `spare`)."""
        self.id = id
        self.recv.reset()
        self.recv_limit = recv_limit
        self.recv_limit_sent = True
        self.send.reset()
        self.send_limit = send_limit
        self.reset = False
        self.stopped = False
        self.app = 0
        self.reset_code = -1
        self.reset_pending = False
        self.reset_acked = False

    def is_done(self) -> Bool:
        """Both ways over: the client's side read to its end (or reset),
        ours acknowledged (or the stream is the client's only)."""
        var ours_uni = (self.id & 3) == 3
        var theirs_uni = (self.id & 3) == 2
        var recv_done = self.recv.finished() or self.reset or ours_uni
        # A reset side is over once its RESET_STREAM is acknowledged, not
        # before (a stream reset with nothing written had an empty buffer,
        # "all acknowledged", and went with its RESET_STREAM never sent).
        var send_done: Bool
        if self.reset_code >= 0:
            send_done = self.reset_acked or theirs_uni
        else:
            # A one-way stream of ours is over when we end it, not when what
            # we have written so far is acknowledged: HTTP/3's control stream
            # carries a GOAWAY long after its SETTINGS. (Retired at their
            # acknowledgement, it left the GOAWAY nowhere to go, and a
            # STOP_SENDING for it no stream to be an error on.)
            var written = self.send.all_acked() and (self.send.fin or not ours_uni)
            send_done = written or self.stopped or theirs_uni
        return recv_done and send_done


struct QuicConn(Movable):
    var state: Int
    var tls: Int
    var scid: List[UInt8]
    """Ours (the client's Destination Connection ID once it has it)."""
    var dcid: List[UInt8]
    """The client's (its Source Connection ID)."""
    var odcid: List[UInt8]
    """The Destination Connection ID of the client's first Initial."""
    var peer: List[UInt8]
    """The client's address (a SockAddrIn6)."""
    var version: Int
    """The version we send in: the client's first Initial's, until `_settle_version`."""
    var first_version: Int
    var rx_first: PacketKeys
    """Receive keys for Initials in the client's first version, if we chose another."""
    var version_settled: Bool
    var rx: List[PacketKeys]
    var tx: List[PacketKeys]
    var recovery: Recovery
    var crypto_rx: List[Reassembly]
    var crypto_tx: List[SendBuffer]
    var streams: List[QStream]
    var stream_ids: List[Int]
    """Each stream's ID, in `streams`' order: a lookup walks these, eight bytes each,
    not the streams themselves, a few hundred bytes and a cache line or more each."""
    var stream_frames_due: Bool
    """Some stream owes a MAX_STREAM_DATA or a RESET_STREAM: without one, no packet
    needs to look through the streams for them."""
    var spare: List[QStream]
    var spare_bytes: Int
    """Streams over and retired, kept (at most _SPARE_STREAMS, their
    buffers small enough) for the next ones to reuse: each request is a
    new stream, and building one cost several allocations."""
    var pkt_items: List[Int]
    var ack_ranges: RangeSet
    var acked: List[SentPacket]
    var lost: List[SentPacket]
    """Reused for every packet and ACK (`_packet`, `_on_ack`): kept, with
    their capacity, rather than made each time."""
    var peer_params: TransportParams
    var have_peer_params: Bool
    var max_data_local: Int
    var recv_data: Int
    """Bytes received on all streams (by highest offset)."""
    var consumed_data: Int
    var max_data_pending: Bool
    var max_data_peer: Int
    var sent_data: Int
    var opened_bidi: Int
    """How many of the client's bidirectional streams have been opened (by
    stream number)."""
    var opened_uni: Int
    var retired_bidi: RangeSet
    var retired_uni: RangeSet
    """The client's stream numbers that were here and are over: a frame
    for one is ignored (`_open_client_stream`)."""
    var closed_bidi: Int
    var closed_uni: Int
    var max_bidi_local: Int
    var max_uni_local: Int
    var max_streams_pending: Bool
    var next_uni: Int
    """The next server-initiated unidirectional stream ID."""
    var handshake_done: Bool
    var handshake_done_pending: Bool
    var half_open: Bool
    """The endpoint counts it among the connections whose handshake is not
    complete (`QuicServer.half_open`); the endpoint's to set and clear."""
    var validated: Bool
    var bytes_received: Int
    var bytes_sent: Int
    var idle_deadline: Int
    var ack_deadline: Int
    var drain_deadline: Int
    var close_code: Int
    var close_app: Bool
    var close_frame: Int
    var close_pending: Bool
    var path_response: List[UInt8]
    var secret_c: List[UInt8]
    var secret_s: List[UInt8]
    """The traffic secrets of the keys last installed: the 1-RTT ones of
    the current key phases, once the handshake is done."""
    var secret_c_next: List[UInt8]
    var app_cipher: Int
    var rx_phase: Int
    var tx_phase: Int
    """The 1-RTT key phase (RFC 9001 6) of our receive and send keys."""
    var rx_next: PacketKeys
    """The next phase's receive keys, ready before the client's first packet
    in it."""
    var rx_prev: PacketKeys
    var rx_prev_until: Int
    """The phase before's receive keys, for packets reordered across an
    update, until three PTOs after it."""
    var phase_first_pn: Int
    """The first packet number received in the current receive phase."""
    var tx_phase_first_pn: Int
    var tx_phase_packets: Int
    """The first packet number sent in the current send phase, and how many
    have been: an update of ours waits for an ACK of one (6.1) and comes
    after _KEY_UPDATE_PACKETS."""
    var payload: ByteBuf
    """Frames staged ahead of STREAM data, which goes straight to the datagram."""
    var probe_ping: Bool
    var probe_again: Int
    """Datagrams still to carry a handshake probe's flight again: a lost one then costs
    no doubled timeout (RFC 9002 6.2.4 allows two)."""
    var early_resends: Int
    """How many times the flight has gone again because the client showed it hadn't
    arrived (`_EARLY_RESENDS` at most)."""
    var crypto_progress: Bool
    """The packet being read brought handshake bytes we hadn't had."""
    var early_app: List[List[UInt8]]
    """1-RTT packets that came before the client's Finished, unread and unacknowledged,
    to read once it comes (`_EARLY_APP` at most)."""
    var local_cids: List[_LocalCid]
    var next_local_seq: Int
    var cids_gone: List[_LocalCid]
    """Retired by the client: the server's table lets go of them."""
    var peer_cids: List[_PeerCid]
    """The client's, the one in use (`dcid`) among them."""
    var dcid_seq: Int
    var retire_prior: Int
    """The largest Retire Prior To it has sent."""
    var retiring: List[Int]
    """Its IDs we've stopped using, to say so with RETIRE_CONNECTION_ID."""
    var rx_peer: Int
    var rx_size: Int
    var rx_cid: Int
    """Where the datagram being read came from, its size, and where the ID it
    was sent to is."""
    var last_rx_cid: List[UInt8]
    """The ID of ours the client last used."""
    var response_to: List[UInt8]
    var response_limit: Int
    """Where `path_response` goes, and the most we may send there."""
    var path_to: List[UInt8]
    """Where `path_datagram`'s datagram goes."""
    var old_peer: List[UInt8]
    """The last address proven, while the current one isn't."""
    var challenge: List[UInt8]
    var challenge_pending: Bool
    var challenge_deadline: Int
    var challenge_tries: Int
    var path_sending: Int
    """`_fill` is building a path validation frame: which."""
    var pmtu_restart: Bool
    """The path changed: once proven, find its MTU."""
    var idle_ns: Int
    var ecn: Int
    """_ECN_TESTING, _ECN_CAPABLE or _ECN_FAILED, for the current path."""
    var ecn_testing_sent: Int
    var tx_marked: Bool
    """What's being sent is going out ECT(0) (`ecn_begin_send`)."""
    var peer_ect0: Int
    var peer_ect1: Int
    var peer_ce: Int
    """The client's last report, in the application data space."""
    var app_state: Int
    """The application's state for the connection (HTTP/3's), or 0; the
    server's `app_free` lets go of it."""
    var fill: Bool
    """`next_datagram`'s fill, for `_packet`."""
    var new_token: List[UInt8]
    """A token for the client's next connection (token.mojo), the endpoint's to
    make once the handshake is complete (it sets `new_token_pending` with it);
    sent in NEW_TOKEN, and empty once acknowledged."""
    var new_token_pending: Bool
    var pmtu: Int
    """The datagram size the path is known to carry (MAX_DATAGRAM to
    start)."""
    var pmtu_top: Int
    """The largest this path could carry (`_path_max`, the client's
    max_udp_payload_size), or 0 until probing starts."""
    var pmtu_hi: Int
    """The smallest size known (or assumed) too large."""
    var pmtu_probe: Int
    """The size being tried, 0 once the search is over."""
    var pmtu_tries: Int
    var pmtu_pending: Bool
    """A probe of `pmtu_probe` bytes should go out."""
    var pmtu_sending: Bool
    """`_fill` is building a probe."""

    def __init__(
        out self,
        config: Int,
        scid: List[UInt8],
        odcid: List[UInt8],
        client_scid: List[UInt8],
        peer: List[UInt8],
        now: Int,
        retry_odcid: List[UInt8] = List[UInt8](),
        validated: Bool = False,
        reset_token: List[UInt8] = List[UInt8](),
        version: Int = QUIC_V1,
    ) raises:
        """`odcid` is the Destination Connection ID of the client's Initial
        (its keys come from it); after a Retry (`retry_odcid` not empty,
        from its token) it's the Retry's Source Connection ID, and
        `retry_odcid` the client's first. `validated`: a token proved the
        client's address (RFC 9000 8.1), so no amplification limit.
        `reset_token`: the stateless reset token of `scid`."""
        self.state = STATE_HANDSHAKE
        self.version = version
        self.first_version = version
        self.rx_first = PacketKeys()
        self.version_settled = False
        self.scid = scid.copy()
        self.dcid = client_scid.copy()
        self.odcid = odcid.copy()
        self.peer = peer.copy()
        self.rx = List[PacketKeys]()
        self.tx = List[PacketKeys]()
        for _ in range(3):
            self.rx.append(PacketKeys())
            self.tx.append(PacketKeys())
        self.recovery = Recovery()
        self.crypto_rx = List[Reassembly]()
        self.crypto_tx = List[SendBuffer]()
        for _ in range(3):
            self.crypto_rx.append(Reassembly())
            self.crypto_tx.append(SendBuffer())
        self.streams = List[QStream]()
        self.stream_ids = List[Int]()
        self.stream_frames_due = False
        self.spare = List[QStream]()
        self.spare_bytes = 0
        self.pkt_items = List[Int]()
        self.ack_ranges = RangeSet()
        self.acked = List[SentPacket]()
        self.lost = List[SentPacket]()
        self.peer_params = TransportParams()
        self.have_peer_params = False
        self.max_data_local = CONN_WINDOW
        self.recv_data = 0
        self.consumed_data = 0
        self.max_data_pending = False
        self.max_data_peer = 0
        self.sent_data = 0
        self.opened_bidi = 0
        self.opened_uni = 0
        self.retired_bidi = RangeSet()
        self.retired_uni = RangeSet()
        self.closed_bidi = 0
        self.closed_uni = 0
        self.max_bidi_local = MAX_STREAMS
        self.max_uni_local = MAX_UNI_STREAMS
        self.max_streams_pending = False
        self.next_uni = 3
        self.handshake_done = False
        self.handshake_done_pending = False
        self.half_open = False
        self.validated = validated
        self.bytes_received = 0
        self.bytes_sent = 0
        self.idle_ns = IDLE_TIMEOUT_MS * 1_000_000
        self.idle_deadline = now + self.idle_ns
        self.ack_deadline = 0
        self.drain_deadline = 0
        self.close_code = 0
        self.close_app = False
        self.close_frame = 0
        self.close_pending = False
        self.path_response = List[UInt8]()
        self.secret_c = List[UInt8](length=MAX_HASH, fill=0)
        self.secret_s = List[UInt8](length=MAX_HASH, fill=0)
        self.secret_c_next = List[UInt8](length=MAX_HASH, fill=0)
        self.app_cipher = 0
        self.rx_phase = 0
        self.tx_phase = 0
        self.rx_next = PacketKeys()
        self.rx_prev = PacketKeys()
        self.rx_prev_until = 0
        self.phase_first_pn = 0
        self.tx_phase_first_pn = 0
        self.tx_phase_packets = 0
        self.payload = ByteBuf(PMTU_MAX)
        self.probe_ping = False
        self.probe_again = 0
        self.early_resends = 0
        self.crypto_progress = False
        self.early_app = List[List[UInt8]]()
        self.local_cids = List[_LocalCid]()
        self.local_cids.append(_LocalCid(0, scid.copy(), reset_token.copy(), False))
        self.next_local_seq = 1
        self.cids_gone = List[_LocalCid]()
        self.peer_cids = List[_PeerCid]()
        self.peer_cids.append(_PeerCid(0, client_scid.copy(), List[UInt8]()))
        self.dcid_seq = 0
        self.retire_prior = 0
        self.retiring = List[Int]()
        self.rx_peer = 0
        self.rx_size = 0
        self.rx_cid = 0
        self.last_rx_cid = scid.copy()
        self.response_to = List[UInt8]()
        self.response_limit = 0
        self.path_to = List[UInt8]()
        self.old_peer = List[UInt8]()
        self.challenge = List[UInt8](length=8, fill=0)
        self.challenge_pending = False
        self.challenge_deadline = 0
        self.challenge_tries = 0
        self.path_sending = 0
        self.pmtu_restart = False
        self.ecn = _ECN_TESTING
        self.ecn_testing_sent = 0
        self.tx_marked = False
        self.peer_ect0 = 0
        self.peer_ect1 = 0
        self.peer_ce = 0
        self.app_state = 0
        self.fill = False
        self.new_token = List[UInt8]()
        self.new_token_pending = False
        self.pmtu = MAX_DATAGRAM
        self.pmtu_top = 0
        self.pmtu_hi = 0
        self.pmtu_probe = 0
        self.pmtu_tries = 0
        self.pmtu_pending = False
        self.pmtu_sending = False
        # Initial keys, and the TLS session with our transport parameters.
        var secrets = List[UInt8](length=2 * INITIAL_SECRET_LEN, fill=0)
        if not initial_secrets(Int(self.odcid.unsafe_ptr()), len(self.odcid), Int(secrets.unsafe_ptr()), Int(secrets.unsafe_ptr()) + 32, version):
            raise Error("QUIC: Initial secrets")
        self.rx[QUIC_INITIAL] = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secrets.unsafe_ptr()), version)
        self.tx[QUIC_INITIAL] = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secrets.unsafe_ptr()) + 32, version)
        _ = secrets^
        var ours = TransportParams()
        if len(retry_odcid) > 0:
            ours.original_dcid = retry_odcid.copy()
            ours.retry_scid = self.odcid.copy()
            ours.has_retry_scid = True
        else:
            ours.original_dcid = self.odcid.copy()
        ours.has_original_dcid = True
        ours.initial_scid = self.scid.copy()
        ours.has_initial_scid = True
        ours.max_idle_timeout_ms = IDLE_TIMEOUT_MS
        ours.max_udp_payload_size = RECEIVE_MAX
        ours.initial_max_data = CONN_WINDOW
        ours.initial_max_stream_data_bidi_remote = STREAM_WINDOW
        ours.initial_max_stream_data_uni = STREAM_WINDOW
        ours.initial_max_streams_bidi = MAX_STREAMS
        ours.initial_max_streams_uni = MAX_UNI_STREAMS
        ours.active_connection_id_limit = _PEER_CIDS
        ours.reset_token = reset_token.copy()
        ours.version_information = List[UInt8](length=12, fill=0)
        _set_version(Int(ours.version_information.unsafe_ptr()), version)
        _set_version(Int(ours.version_information.unsafe_ptr()) + 4, QUIC_V2)
        _set_version(Int(ours.version_information.unsafe_ptr()) + 8, QUIC_V1)
        var wire = List[UInt8]()
        write_params(ours, wire)
        self.tls = quic_session(config, Int(wire.unsafe_ptr()), len(wire), _choose_version)
        _ = wire^
        if self.tls == 0:
            raise Error("QUIC: no TLS configuration")

    def __deinit__(deinit self):
        quic_free(self.tls)

    # ------------------------------------------------------------ errors

    def close(mut self, code: Int, frame_type: Int = 0, app: Bool = False):
        """End the connection with CONNECTION_CLOSE (sent next)."""
        if self.state >= STATE_CLOSING:
            return
        self.close_code = code
        self.close_app = app
        self.close_frame = frame_type
        self.close_pending = True
        self.state = STATE_CLOSING

    def is_closed(self) -> Bool:
        return self.state == STATE_CLOSED

    def held(self) -> Int:
        """The bytes this connection's streams hold: what was written and is not yet
        acknowledged (a response the client gives no credit for, or does not
        acknowledge, stays here whole), and what arrived and was not yet read.
        Include TLS and its CRYPTO queues once per connection."""
        var n = tls_held(self.tls)
        for level in range(len(self.crypto_rx)):
            n += self.crypto_rx[level].buf.readable() + self.crypto_tx[level].buf.readable()
        for i in range(len(self.streams)):
            n += self.streams[i].send.buf.readable() + self.streams[i].recv.buf.readable()
        return n

    # ------------------------------------------------------------ receiving

    def on_datagram(mut self, data: Int, n: Int, peer: Int, now: Int, ecn: Int = 0):
        """A datagram from the client, at the address `peer` (a sockaddr's
        address), with these ECN bits: each coalesced packet in it."""
        if self.state == STATE_DRAINING or self.state == STATE_CLOSED:
            return
        var change = _address_change(Int(self.peer.unsafe_ptr()), peer)
        if change != SAME_ADDRESS and not self.handshake_done:
            return  # a client may not move before the handshake is over (RFC 9000 9)
        if self.state == STATE_CLOSING:
            self.close_pending = True  # answer with the close again
            return
        if change == SAME_ADDRESS:
            self.bytes_received += n
        self.rx_peer = peer
        self.rx_size = n
        var at = 0
        while at < n:
            var h = Header.empty()
            if parse_header(data + at, n - at, CID_LEN, h) != HEADER_OK:
                return  # the rest is unreadable
            var packet = data + at
            at += h.end
            var level = _level_of(h.type)
            if level < 0:
                continue  # 0-RTT (not accepted), Retry, Version Negotiation
            # An Initial may still be in the version the client started in.
            var first = level == QUIC_INITIAL and h.version != self.version
            if h.type != ONE_RTT and h.version != self.version and not (first and self.rx_first.ready()):
                continue
            if not self.rx[level].ready():
                continue  # keys not there yet, or already dropped
            if level == QUIC_APP and not self.handshake_done:
                # Not read before the client's Finished (RFC 9001 5.7): acknowledged, a
                # 1-RTT packet tells the client the handshake is confirmed (4.1.2), and a
                # lost Finished would never come again. A few are kept, to read once the
                # Finished comes: a request that came with a lost Finished isn't lost too.
                if len(self.early_app) < _EARLY_APP:
                    var copy = List[UInt8](length=data + n - packet, fill=0)
                    copy_bytes(Int(copy.unsafe_ptr()), packet, len(copy))
                    self.early_app.append(copy^)
                continue  # a short header packet runs to the datagram's end
            var pn = 0
            var header_len = 0
            var largest = self.recovery.spaces[_space(level)].received.highest()
            var plen: Int
            if level == QUIC_APP:
                plen = self._open_app(packet, h.end, h.pn_offset, largest, pn, header_len, now)
            elif first:
                plen = self.rx_first.open(packet, h.end, h.pn_offset, largest, pn, header_len)
            else:
                plen = self.rx[level].open(packet, h.end, h.pn_offset, largest, pn, header_len)
            if plen < 0:
                if level == QUIC_APP and self._is_stateless_reset(data, n):
                    self.state = STATE_DRAINING
                    self.drain_deadline = now + self._drain_ns()
                    return
                continue  # not authentic: dropped (RFC 9001 5.5)
            if self.recovery.is_duplicate(_space(level), pn):
                # Dropped before its frames are read (RFC 9000 12.3): they were acted on
                # again for every copy, and only then was the copy noticed.
                continue
            if level == QUIC_HANDSHAKE and self.rx[QUIC_INITIAL].ready():
                # Its address is proven, if a token hadn't already (RFC 9000 8.1), and
                # the client has left Initial (RFC 9001 4.9.1): what we sent there may
                # never be acknowledged, and would go on being sent.
                self.validated = True
                self._drop_keys(QUIC_INITIAL)
            # Reserved bits are protected. Only act on them after both
            # header removal and authentication (RFC 9000 17.2 and 17.3).
            var reserved = 0x18 if h.type == ONE_RTT else 0x0C
            if (_byte(packet) & reserved) != 0 or plen == 0:
                # Even a packet with nothing to say needs a frame (12.4).
                self.close(PROTOCOL_VIOLATION)
                return
            self.idle_deadline = now + self.idle_ns
            self.rx_cid = packet + h.dcid
            var eliciting = False
            var moving = False
            self.crypto_progress = False
            var code = self._frames(packet + header_len, plen, h.type, level, now, eliciting, moving)
            if code != 0:
                self.close(code)
                return
            if eliciting and level != QUIC_APP and not self.crypto_progress:
                self._client_waiting()
            if change != SAME_ADDRESS and moving and level == QUIC_APP and pn > largest:
                self._migrate(peer, change, n, now)
                change = SAME_ADDRESS
            if not self.recovery.on_packet_received(_space(level), pn, eliciting, now):
                continue
            if ecn != 0:
                self._count_ecn(_space(level), ecn)
            if eliciting and level == QUIC_APP and self.ack_deadline == 0:
                self.ack_deadline = now + (0 if ecn == _CE else ACK_DELAY_NS)
            if self.state >= STATE_CLOSING:
                return
        if self.handshake_done and len(self.early_app) > 0:
            var early = List[List[UInt8]]()
            swap(early, self.early_app)
            for i in range(len(early)):
                self.on_datagram(Int(early[i].unsafe_ptr()), len(early[i]), Int(self.peer.unsafe_ptr()), now)

    def _open_app(mut self, packet: Int, end: Int, pn_offset: Int, largest: Int, mut pn: Int, mut header_len: Int, now: Int) -> Int:
        """A 1-RTT packet opened under the keys its key phase bit names
        (one try: decryption is in place): the current phase's; the one
        before's, for a packet sent before the client's update (a lower
        number) and arriving late; or the next one's, which then becomes
        current (the client's update, or its answer to ours)."""
        if not self.rx[QUIC_APP].open_header(packet, end, pn_offset, largest, pn, header_len):
            return -1
        var phase = (_byte(packet) >> 2) & 1
        if phase == self.rx_phase:
            return self.rx[QUIC_APP].open_payload(packet, end, header_len, pn)
        if self.rx_prev.ready() and pn < self.phase_first_pn:
            if now >= self.rx_prev_until:
                return -1
            return self.rx_prev.open_payload(packet, end, header_len, pn)
        if not self.rx_next.ready():
            return -1
        var n = self.rx_next.open_payload(packet, end, header_len, pn)
        if n < 0:
            return -1
        if not self._rx_advance(pn, now):
            return -1
        return n

    def _rx_advance(mut self, pn: Int, now: Int) -> Bool:
        """The client's packet `pn` opened under the next phase's keys: they
        become current, the current ones previous; our send keys follow
        unless they're there already (we updated first). False if the keys
        after can't be made."""
        var current = PacketKeys()
        swap(current, self.rx[QUIC_APP])
        var next = PacketKeys()
        swap(next, self.rx_next)
        self.rx[QUIC_APP] = next^
        self.rx_prev = current^
        self.rx_prev_until = now + 3 * self._pto()
        self.rx_phase ^= 1
        self.phase_first_pn = pn
        for i in range(MAX_HASH):
            self.secret_c[i] = self.secret_c_next[i]
        if not next_secret(self.app_cipher, Int(self.secret_c.unsafe_ptr()), Int(self.secret_c_next.unsafe_ptr()), self.version):
            return False
        try:
            self.rx_next = self.rx[QUIC_APP].updated(self.app_cipher, Int(self.secret_c_next.unsafe_ptr()), self.version)
        except:
            return False
        if self.tx_phase != self.rx_phase:
            return self._tx_advance()
        return True

    def _tx_advance(mut self) -> Bool:
        """Our send keys to the next phase (answering the client's update,
        or starting one: `_maybe_update`)."""
        if not next_secret(self.app_cipher, Int(self.secret_s.unsafe_ptr()), Int(self.secret_s.unsafe_ptr()), self.version):
            return False
        try:
            self.tx[QUIC_APP] = self.tx[QUIC_APP].updated(self.app_cipher, Int(self.secret_s.unsafe_ptr()), self.version)
        except:
            return False
        self.tx_phase ^= 1
        self.tx_phase_first_pn = self.recovery.spaces[_space(QUIC_APP)].next_pn
        self.tx_phase_packets = 0
        return True

    def _maybe_update(mut self):
        """Start a key update of our own once the send keys have protected
        _KEY_UPDATE_PACKETS packets, well before AES-GCM's confidentiality
        limit (2^23 packets, RFC 9001 6.6), if allowed: the handshake
        confirmed, the client's last update answered (both phases equal),
        and a packet of this phase acknowledged (6.1)."""
        if self.tx_phase_packets < _KEY_UPDATE_PACKETS or self.tx_phase != self.rx_phase:
            return
        if not self.handshake_done or not self.rx_next.ready():
            return
        if self.recovery.spaces[_space(QUIC_APP)].largest_acked < self.tx_phase_first_pn:
            return
        if not self._tx_advance():
            self.close(INTERNAL_ERROR)

    def _frames(mut self, payload: Int, n: Int, packet_type: Int, level: Int, now: Int, mut eliciting: Bool, mut moving: Bool) -> Int:
        """Handle a packet's frames: 0, or the transport error to close with.
        `moving`: it isn't only probing a path (RFC 9000 9.1)."""
        var at = 0
        while at < n:
            var f = Frame.empty()
            var next = read_frame(payload, n, at, f)
            if next < 0:
                return -next
            if not frame_allowed(f.type, packet_type):
                return PROTOCOL_VIOLATION
            at = next
            var t = f.type
            if t != PADDING and t != ACK and t != ACK_ECN and t != CONNECTION_CLOSE and t != CONNECTION_CLOSE_APP:
                eliciting = True
            if t != PADDING and t != PATH_CHALLENGE and t != PATH_RESPONSE and t != NEW_CONNECTION_ID:
                moving = True
            var code = 0
            if t == ACK or t == ACK_ECN:
                code = self._on_ack(payload, n, f, level, now)
            elif t == CRYPTO:
                code = self._on_crypto(payload, f, level, now)
            elif t == STREAM:
                code = self._on_stream(payload, f)
            elif t == MAX_DATA:
                self.max_data_peer = max(self.max_data_peer, f.a)
            elif t == RESET_STREAM:
                code = self._on_reset(f)
            elif t == STREAM_DATA_BLOCKED:
                var i = -1
                code = self._open_client_stream(f.a, i)
            elif t == STOP_SENDING or t == MAX_STREAM_DATA:
                var i = -1
                code = self._send_stream(f.a, i)
                if i >= 0:
                    if t == MAX_STREAM_DATA:
                        self.streams[i].send_limit = max(self.streams[i].send_limit, f.b)
                    else:
                        self.streams[i].stopped = True
                        # STOP_SENDING can precede the first response byte.
                        # Only a fully acknowledged FIN ends our side (3.5).
                        if not self.streams[i].send.fin or not self.streams[i].send.all_acked():
                            self.stream_reset(i, f.b)
            elif t == PATH_CHALLENGE:
                self._on_challenge(payload + f.data)
            elif t == PATH_RESPONSE:
                self._on_path_response(payload + f.data)
            elif t == NEW_CONNECTION_ID:
                code = self._on_new_cid(payload, f)
            elif t == RETIRE_CONNECTION_ID:
                code = self._on_retire_cid(f.a)
            elif t == CONNECTION_CLOSE or t == CONNECTION_CLOSE_APP:
                self.state = STATE_DRAINING
                self.drain_deadline = now + self._drain_ns()
                return 0
            # PING, DATA_BLOCKED, STREAMS_BLOCKED and MAX_STREAMS need nothing more here.
            if code != 0:
                return code
        return 0

    def _pto(self) -> Int:
        return self.recovery.smoothed_rtt + max(4 * self.recovery.rttvar, 1_000_000) + self.recovery.max_ack_delay

    def _drain_ns(self) -> Int:
        """How long a closing or draining connection stays: three PTOs, within a bound."""
        var d = 3 * self._pto()
        return d if d > 0 and d < _DRAIN_MAX_NS else _DRAIN_MAX_NS

    def _on_ack(mut self, payload: Int, n: Int, f: Frame, level: Int, now: Int) -> Int:
        var ranges = RangeSet()
        swap(ranges, self.ack_ranges)
        ranges.clear()
        var code = self._on_ack_ranges(payload, n, f, level, now, ranges)
        swap(ranges, self.ack_ranges)
        return code

    def _on_ack_ranges(mut self, payload: Int, n: Int, f: Frame, level: Int, now: Int, mut ranges: RangeSet) -> Int:
        var largest = f.a
        var smallest = f.a - f.first_range
        ranges.add(smallest, largest + 1)
        var at = f.data
        for _ in range(f.c):
            if not next_ack_range(payload, n, at, largest, smallest):
                return PROTOCOL_VIOLATION
            ranges.add(smallest, largest + 1)
        var exponent = self.peer_params.ack_delay_exponent if self.have_peer_params else 3
        # The field is any varint and the exponent up to 20: shifted and scaled as they
        # came, the product wrapped, and a negative delay made the RTT estimate whatever
        # the client liked (years). A delay past an hour says nothing more than an hour.
        var delay = min(f.b, _ACK_DELAY_MAX_US >> exponent) << exponent
        delay = min(delay, _ACK_DELAY_MAX_US) * 1000
        var acked = List[SentPacket]()
        var lost = List[SentPacket]()
        swap(acked, self.acked)
        swap(lost, self.lost)
        acked.clear()
        lost.clear()
        var largest_before = self.recovery.spaces[_space(level)].largest_acked
        var ok = self.recovery.on_ack(_space(level), ranges, delay, now, acked, lost)
        if ok:
            # Their records stay in the recovery's lists until the next
            # packet is sent: read them now.
            self._items(acked, True)
            self._items(lost, False)
            self._black_hole()
            # One arriving after a newer one has smaller counts, and that's no failure.
            if level == QUIC_APP and self.recovery.spaces[_space(level)].largest_acked > largest_before:
                self._ecn_feedback(f, acked, now)
        swap(acked, self.acked)
        swap(lost, self.lost)
        return 0 if ok else PROTOCOL_VIOLATION

    def _items(mut self, packets: List[SentPacket], acked: Bool):
        """Process the recovery records of acknowledged or lost packets.
        A single ACK may cover many packets in sequence. Their records
        stay in send order until the next packet is sent in this space."""
        var i = 0
        while i < len(packets):
            var space = packets[i].space
            var at = packets[i].item_at
            var n = packets[i].item_n
            i += 1
            # Never include a record skipped by the ACK.
            while acked and i < len(packets) and packets[i].space == space and packets[i].item_at == at + n:
                n += packets[i].item_n
                i += 1
            self._item_range(space, at, n, acked)

    def _item_range(mut self, space: Int, at: Int, n: Int, acked: Bool):
        var k = 0
        while k + 3 < n:
            var kind = self.recovery.item(space, at + k)
            var a = self.recovery.item(space, at + k + 1)
            var b = self.recovery.item(space, at + k + 2)
            var c = self.recovery.item(space, at + k + 3)
            k += 4
            if kind == _ITEM_CRYPTO:
                if acked:
                    self.crypto_tx[a].on_acked(b, c, False)
                else:
                    self.crypto_tx[a].on_lost(b, c, False)
            elif kind == _ITEM_STREAM or kind == _ITEM_STREAM_FIN:
                # One continuous stream range, even when it spans packets.
                # Stop on FIN, gaps, duplicates, or any intervening frame.
                while acked and kind == _ITEM_STREAM and k + 3 < n:
                    var next = self.recovery.item(space, at + k)
                    if next != _ITEM_STREAM and next != _ITEM_STREAM_FIN:
                        break
                    if self.recovery.item(space, at + k + 1) != a:
                        break
                    if self.recovery.item(space, at + k + 2) != b + c:
                        break
                    c += self.recovery.item(space, at + k + 3)
                    kind = next
                    k += 4
                var i = self.find_stream(a)
                if i >= 0:
                    if acked:
                        self.streams[i].send.on_acked(b, c, kind == _ITEM_STREAM_FIN)
                    else:
                        self.streams[i].send.on_lost(b, c, kind == _ITEM_STREAM_FIN)
            elif kind == _ITEM_HANDSHAKE_DONE and not acked:
                self.handshake_done_pending = True
            elif kind == _ITEM_MAX_DATA and not acked:
                self.max_data_pending = True
            elif kind == _ITEM_MAX_STREAM_DATA and not acked:
                var i = self.find_stream(a)
                if i >= 0:
                    self.streams[i].recv_limit_sent = False
                    self.stream_frames_due = True
            elif kind == _ITEM_MAX_STREAMS and not acked:
                self.max_streams_pending = True
            elif kind == _ITEM_NEW_TOKEN:
                if acked:
                    self.new_token = List[UInt8]()
                elif len(self.new_token) > 0:
                    self.new_token_pending = True
            elif kind == _ITEM_PMTU:
                self._pmtu_result(a, acked)
            elif kind == _ITEM_NEW_CID and not acked:
                for i in range(len(self.local_cids)):
                    if self.local_cids[i].seq == a:
                        self.local_cids[i].pending = True
            elif kind == _ITEM_RETIRE_CID and not acked:
                self.retiring.append(a)
            elif kind == _ITEM_RESET:
                var i = self.find_stream(a)
                if i >= 0:
                    if acked:
                        self.streams[i].reset_acked = True
                    else:
                        self.streams[i].reset_pending = True
                        self.stream_frames_due = True

    def _on_crypto(mut self, payload: Int, f: Frame, level: Int, now: Int) -> Int:
        # The limit is counted from what TLS has taken, not from the frame's own offset
        # (which made it no limit: one byte at offset 2^62 was a 2^62-byte reservation).
        var limit = self.crypto_rx[level].read_offset + CRYPTO_WINDOW
        var code = self.crypto_rx[level].insert(f.a, payload + f.data, f.data_len, False, limit)
        if code != REASSEMBLY_OK:
            return CRYPTO_BUFFER_EXCEEDED
        while self.crypto_rx[level].readable() > 0:
            self.crypto_progress = True
            var r = self.crypto_rx[level].readable()
            var alert = quic_crypto(self.tls, level, self.crypto_rx[level].read_ptr(), r)
            self.crypto_rx[level].consume(r)
            if alert != 0:
                return CRYPTO_ERROR + alert
        return self._after_tls(now)

    def _after_tls(mut self, now: Int) -> Int:
        """Take what the TLS session made: keys, our handshake bytes, the
        client's transport parameters, the handshake's end."""
        var settled = self._settle_version()
        if settled != 0:
            return settled
        var cipher = quic_cipher(self.tls)
        if not self.tx[QUIC_HANDSHAKE].ready() and not self.handshake_done:
            if quic_secrets(self.tls, QUIC_HANDSHAKE, Int(self.secret_c.unsafe_ptr()), Int(self.secret_s.unsafe_ptr())) > 0:
                try:
                    self.rx[QUIC_HANDSHAKE] = PacketKeys(cipher, Int(self.secret_c.unsafe_ptr()), self.version)
                    self.tx[QUIC_HANDSHAKE] = PacketKeys(cipher, Int(self.secret_s.unsafe_ptr()), self.version)
                except:
                    return CRYPTO_ERROR + 80
        if not self.tx[QUIC_APP].ready():
            if quic_secrets(self.tls, QUIC_APP, Int(self.secret_c.unsafe_ptr()), Int(self.secret_s.unsafe_ptr())) > 0:
                try:
                    self.rx[QUIC_APP] = PacketKeys(cipher, Int(self.secret_c.unsafe_ptr()), self.version)
                    self.tx[QUIC_APP] = PacketKeys(cipher, Int(self.secret_s.unsafe_ptr()), self.version)
                    # The next phase's receive keys, ready for the client's
                    # first update (RFC 9001 6.3).
                    self.app_cipher = cipher
                    if not next_secret(cipher, Int(self.secret_c.unsafe_ptr()), Int(self.secret_c_next.unsafe_ptr()), self.version):
                        return CRYPTO_ERROR + 80
                    self.rx_next = self.rx[QUIC_APP].updated(cipher, Int(self.secret_c_next.unsafe_ptr()), self.version)
                except:
                    return CRYPTO_ERROR + 80
        for level in range(3):
            var made = quic_output(self.tls, level)
            if made[].readable() > 0:
                self.crypto_tx[level].write(made[].read_ptr(), made[].readable())
                made[].consume(made[].readable())
        if not self.have_peer_params and self.tx[QUIC_HANDSHAKE].ready():
            var wire = quic_peer_params(self.tls)
            var code = read_params(Int(wire.unsafe_ptr()), len(wire), True, self.peer_params)
            _ = wire^
            if code != 0:
                return code
            # The client's Source Connection ID must be what it said (7.3).
            if len(self.peer_params.initial_scid) != len(self.dcid):
                return TRANSPORT_PARAMETER_ERROR
            for i in range(len(self.dcid)):
                if self.peer_params.initial_scid[i] != self.dcid[i]:
                    return TRANSPORT_PARAMETER_ERROR
            self.have_peer_params = True
            self.max_data_peer = self.peer_params.initial_max_data
            self.recovery.max_ack_delay = self.peer_params.max_ack_delay_ms * 1_000_000
            if self.peer_params.max_idle_timeout_ms > 0:
                self.idle_ns = min(self.peer_params.max_idle_timeout_ms, IDLE_TIMEOUT_MS) * 1_000_000
                self.idle_deadline = now + self.idle_ns
        if quic_handshake_done(self.tls) and not self.handshake_done:
            self.handshake_done = True
            self.handshake_done_pending = True
            self._pmtu_start()
            self.state = STATE_OPEN
            self.recovery.handshake_confirmed = True  # a server's is (RFC 9001 4.1.2)
            self._drop_keys(QUIC_HANDSHAKE)
        return 0

    def _settle_version(mut self) -> Int:
        """Once the client's transport parameters are in, before anything of ours goes
        out: the version we'll use, as `_choose_version` told it. 0, or the error to
        close with."""
        if self.version_settled:
            return 0
        var wire = quic_peer_params(self.tls)
        if len(wire) == 0:
            return 0
        self.version_settled = True
        var theirs = TransportParams()
        var code = read_params(Int(wire.unsafe_ptr()), len(wire), True, theirs)
        _ = wire^
        if code != 0:
            return code
        var info = theirs.version_information.copy()
        if len(info) > 0 and _version_at(Int(info.unsafe_ptr())) != self.first_version:
            return VERSION_NEGOTIATION_ERROR  # not the version it's using
        var chosen = _chosen_version(info, self.version)
        if chosen == self.version:
            return 0
        var secrets = List[UInt8](length=2 * INITIAL_SECRET_LEN, fill=0)
        if not initial_secrets(Int(self.odcid.unsafe_ptr()), len(self.odcid), Int(secrets.unsafe_ptr()), Int(secrets.unsafe_ptr()) + 32, chosen):
            return CRYPTO_ERROR + 80
        try:
            var rx_new = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secrets.unsafe_ptr()), chosen)
            swap(rx_new, self.rx[QUIC_INITIAL])
            self.rx_first = rx_new^
            self.tx[QUIC_INITIAL] = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secrets.unsafe_ptr()) + 32, chosen)
        except:
            return CRYPTO_ERROR + 80
        _ = secrets^
        self.version = chosen
        return 0

    def _drop_keys(mut self, level: Int):
        if level == QUIC_INITIAL:
            self.rx_first = PacketKeys()
        self.rx[level] = PacketKeys()
        self.tx[level] = PacketKeys()
        self.recovery.discard_space(_space(level))

    def find_stream(self, id: Int) -> Int:
        """The index of stream `id` in `streams`, or -1. Eight IDs a
        compare: the application asks for its streams by ID every turn
        (their indexes move as streams are retired), and a connection
        holds a hundred or so while a client keeps 64 requests going."""
        var n = len(self.stream_ids)
        var ids = Pointer[Scalar[DType.int], ImmUntrackedOrigin](unsafe_from_address=Int(self.stream_ids.unsafe_ptr()))
        var want = SIMD[DType.int, 8](id)
        var i = 0
        while i + 8 <= n:
            var hit = Int(pack_bits(ids.unsafe_load[width=8](i).eq(want)))
            if hit != 0:
                return i + Int(count_trailing_zeros(hit))
            i += 8
        while i < n:
            if Int(ids.unsafe_load(i)) == id:
                return i
            i += 1
        return -1

    def _send_stream(mut self, id: Int, mut index: Int) -> Int:
        """Our sending side for MAX_STREAM_DATA and STOP_SENDING. Either
        can open a client's bidirectional stream (RFC 9000 3.2). We open
        only unidirectional streams, in order, up to `next_uni`."""
        if (id & 3) == 0:
            return self._open_client_stream(id, index)
        if (id & 3) != 3 or id >= self.next_uni:
            return STREAM_STATE_ERROR
        index = self.find_stream(id)  # -1 if already retired
        return 0

    def _open_client_stream(mut self, id: Int, mut index: Int) -> Int:
        """The client's stream `id`, opened by its first frame: 0, or the
        error to close with."""
        if (id & 1) != 0:
            return STREAM_STATE_ERROR  # ours: send-only or never opened
        index = self.find_stream(id)
        if index >= 0:
            return 0
        var uni = (id & 2) != 0
        var number = id >> 2
        # Ignored only if it was here and is over (`retired_*`). A stream
        # below the highest seen may simply be late: reordered, or its
        # first packet lost and sent again (RFC 9000 3.2 opens it along
        # with the higher one). Taking every lower number for finished
        # dropped such a request for good (tests/h3/h3_check.py, `Lossy`).
        if uni:
            if number >= self.max_uni_local:
                return STREAM_LIMIT_ERROR
            if self.retired_uni.contains(number):
                return 0
            self.opened_uni = max(self.opened_uni, number + 1)
        else:
            if number >= self.max_bidi_local:
                return STREAM_LIMIT_ERROR
            if self.retired_bidi.contains(number):
                return 0
            self.opened_bidi = max(self.opened_bidi, number + 1)
        var send_limit = 0 if uni else (self.peer_params.initial_max_stream_data_bidi_local if self.have_peer_params else 0)
        self._new_stream(id, STREAM_WINDOW, send_limit)
        index = len(self.streams) - 1
        return 0

    def _new_stream(mut self, id: Int, recv_limit: Int, send_limit: Int):
        """Stream `id`, appended to `streams`: a spare one if there is."""
        if len(self.spare) > 0:
            var s = self.spare.pop()
            self.spare_bytes -= s.recv.buf.cap + s.send.buf.cap
            s.reuse(id, recv_limit, send_limit)
            self.streams.append(s^)
        else:
            self.streams.append(QStream(id, recv_limit, send_limit))
        self.stream_ids.append(id)

    def _on_stream(mut self, payload: Int, f: Frame) -> Int:
        var i = -1
        var code = self._open_client_stream(f.a, i)
        if code != 0 or i < 0:
            return code
        var before = self.streams[i].recv.highest
        var r = self.streams[i].recv.insert(f.b, payload + f.data, f.data_len, f.fin, self.streams[i].recv_limit)
        if r == REASSEMBLY_OVER:
            return FLOW_CONTROL_ERROR
        if r == REASSEMBLY_FINAL_SIZE:
            return FINAL_SIZE_ERROR
        self.recv_data += max(self.streams[i].recv.highest - before, 0)
        if self.recv_data > self.max_data_local:
            return FLOW_CONTROL_ERROR
        return 0

    def _on_reset(mut self, f: Frame) -> Int:
        var i = -1
        var code = self._open_client_stream(f.a, i)
        if code != 0 or i < 0:
            return code
        if self.streams[i].recv.final_size >= 0 and self.streams[i].recv.final_size != f.c:
            return FINAL_SIZE_ERROR
        if f.c < self.streams[i].recv.highest:
            return FINAL_SIZE_ERROR
        # A final size counts against flow control as the bytes would have (RFC 9000
        # 4.5): unchecked, three of 2^62 wrapped `recv_data` negative, and the
        # connection's limit never fired again.
        if f.c > self.streams[i].recv_limit:
            return FLOW_CONTROL_ERROR
        self.recv_data += f.c - self.streams[i].recv.highest
        self.streams[i].recv.highest = f.c
        self.streams[i].recv.final_size = f.c
        var first = not self.streams[i].reset
        self.streams[i].reset = True
        if self.recv_data > self.max_data_local:
            return FLOW_CONTROL_ERROR
        if first:
            # What the stream had left to read goes back to the connection's
            # window here, all of it, the bytes that never came with the
            # rest: the application may never read on, and what it does
            # read after this is not counted again (`stream_consume`). Left
            # out, every stream a client reset mid-upload took its unread
            # tail out of the connection's window for good.
            self._return_credit(f.c - self.streams[i].recv.read_offset)
        return 0

    # ------------------------------------------------------------ the application

    def stream_readable(self, i: Int) -> Int:
        return self.streams[i].recv.readable()

    def stream_read_ptr(self, i: Int) -> Int:
        return self.streams[i].recv.read_ptr()

    def stream_consume(mut self, i: Int, n: Int):
        """The application took `n` bytes: the windows move on."""
        self.streams[i].recv.consume(n)
        var s = Pointer(to=self.streams[i])
        if s[].reset:
            return  # its whole length went back at the reset (`_on_reset`)
        if s[].recv.final_size < 0 and s[].recv_limit - s[].recv.read_offset < STREAM_WINDOW // 2:
            s[].recv_limit = s[].recv.read_offset + STREAM_WINDOW
            s[].recv_limit_sent = False
            self.stream_frames_due = True
        self._return_credit(n)

    @always_inline
    def _return_credit(mut self, n: Int):
        """`n` more of the connection's window is the client's to use again."""
        self.consumed_data += n
        if self.max_data_local - self.consumed_data < CONN_WINDOW // 2:
            self.max_data_local = self.consumed_data + CONN_WINDOW
            self.max_data_pending = True

    def stream_finished(self, i: Int) -> Bool:
        """The client's side ended (all read) or was reset."""
        return self.streams[i].recv.finished() or self.streams[i].reset

    def stream_write(mut self, i: Int, data: Int, n: Int):
        self.streams[i].send.write(data, n)

    def stream_write_shared(mut self, i: Int, block: Int, offset: Int, n: Int):
        """`n` bytes of a shared block onto stream `i`, by reference (the
        block is kept until they're acknowledged: SendBuffer.write_shared)."""
        self.streams[i].send.write_shared(block, offset, n)

    def stream_room(mut self, i: Int, n: Int) -> Int:
        """Where `n` bytes for stream `i` can be put directly (then
        `stream_wrote`)."""
        return self.streams[i].send.room(n)

    def stream_wrote(mut self, i: Int, n: Int):
        self.streams[i].send.wrote(n)

    def stream_finish(mut self, i: Int):
        self.streams[i].send.finish()

    def stream_unsent(self, i: Int) -> Int:
        return self.streams[i].send.unsent()

    def stream_unacked(self, i: Int) -> Int:
        """Bytes written to stream `i` that the client hasn't acknowledged."""
        return self.streams[i].send.end - self.streams[i].send.base

    def has_client_requests(self) -> Bool:
        """Whether any of the client's bidirectional streams is still here
        (not yet over both ways and retired)."""
        for i in range(len(self.streams)):
            if (self.streams[i].id & 3) == 0:
                return True
        return False

    def stream_reset(mut self, i: Int, code: Int):
        """Abandon our side of stream `i` (RESET_STREAM with `code`): what
        wasn't sent never will be."""
        if self.streams[i].reset_code >= 0:
            return
        self.streams[i].reset_code = code
        self.streams[i].reset_pending = True
        self.stream_frames_due = True

    def open_uni_stream(mut self) -> Int:
        """A server-initiated unidirectional stream (HTTP/3's control
        stream): its index, or -1 if the client allows none."""
        var allowed = self.peer_params.initial_max_streams_uni if self.have_peer_params else 0
        if (self.next_uni >> 2) >= allowed:
            return -1
        var limit = self.peer_params.initial_max_stream_data_uni if self.have_peer_params else 0
        self._new_stream(self.next_uni, 0, limit)
        self.next_uni += 4
        return len(self.streams) - 1

    def retire_done_streams(mut self):
        """Free the streams that are over both ways and that the
        application let go of (`app` 0, or -1: released), opening room for more
        (MAX_STREAMS). Stream indexes move: the application looks streams
        up by ID afterwards."""
        # The streams that stay move down over those that go, in one pass (removing each
        # in place would move every stream after it, once per stream gone).
        var kept = 0
        for j in range(len(self.streams)):
            if self.streams[j].is_done() and self.streams[j].app <= 0:
                continue
            if kept != j:
                self.streams.swap_elements(kept, j)
                self.stream_ids.swap_elements(kept, j)
            kept += 1
        var removed = kept < len(self.streams)
        while len(self.streams) > kept:
            var s = self.streams.pop()
            _ = self.stream_ids.pop()
            if (s.id & 1) == 0:  # the client's
                var number = s.id >> 2
                if (s.id & 2) == 0:
                    self.closed_bidi += 1
                    self.retired_bidi.add(number, number + 1)
                else:
                    self.closed_uni += 1
                    self.retired_uni.add(number, number + 1)
                self.max_streams_pending = True
            var held = s.recv.buf.cap + s.send.buf.cap
            if (
                len(self.spare) < _SPARE_STREAMS
                and s.recv.buf.cap <= _SPARE_BUF
                and s.send.buf.cap <= _SPARE_BUF
                and self.spare_bytes + held <= _SPARE_BYTES
            ):
                self.spare_bytes += held
                self.spare.append(s^)
        if removed:
            self.max_bidi_local = self.closed_bidi + MAX_STREAMS
            self.max_uni_local = self.closed_uni + MAX_UNI_STREAMS

    # ------------------------------------------------------------ timers

    def deadline(self) -> Int:
        """When to call `on_timer` next (0: nothing scheduled)."""
        if self.state == STATE_CLOSED:
            return 0
        if self.state == STATE_DRAINING:
            return self.drain_deadline
        var t = self.idle_deadline
        var loss = self.recovery.timer_deadline()
        if loss != 0:
            t = min(t, loss)
        if self.ack_deadline != 0:
            t = min(t, self.ack_deadline)
        if self.challenge_deadline != 0:
            t = min(t, self.challenge_deadline)
        return t

    def on_timer(mut self, now: Int):
        if self.state == STATE_DRAINING:
            if now >= self.drain_deadline:
                self.state = STATE_CLOSED
            return
        if now >= self.idle_deadline:
            self.state = STATE_CLOSED  # silently (RFC 9000 10.1)
            return
        if self.challenge_deadline != 0 and now >= self.challenge_deadline:
            self._challenge_unanswered(now)
            if self.state == STATE_CLOSED:
                return
        var loss = self.recovery.timer_deadline()
        if loss != 0 and now >= loss:
            var lost = List[SentPacket]()
            swap(lost, self.lost)
            lost.clear()
            var what = self.recovery.on_timeout(now, lost)
            self._items(lost, False)
            swap(lost, self.lost)
            self._black_hole()
            if what == TIMEOUT_PROBE:
                self.probe_ping = True
                if self.recovery.probe_space != APP_SPACE:
                    self._crypto_again()
                    self.probe_again = 1
                else:
                    self._streams_again()

    def _streams_again(mut self):
        """An application probe carries what the oldest two packets still unacknowledged
        carried of the streams, not a PING alone (RFC 9002 6.2.4). After a PING, a lost
        response waits for the PING's acknowledgment and then loss detection, and under
        loss the response's every copy can go while the small PINGs get through, past the
        client's patience; this way each timeout sends it again."""
        var packets = 0
        for i in range(self.recovery.spaces[APP_SPACE].sent_from, len(self.recovery.spaces[APP_SPACE].sent)):
            if packets == 2:
                return
            var p = self.recovery.spaces[APP_SPACE].sent[i]
            var carried = False
            var k = 0
            while k + 3 < p.item_n:
                var kind = self.recovery.item(APP_SPACE, p.item_at + k)
                if kind == _ITEM_STREAM or kind == _ITEM_STREAM_FIN:
                    var j = self.find_stream(self.recovery.item(APP_SPACE, p.item_at + k + 1))
                    if j >= 0:
                        var off = self.recovery.item(APP_SPACE, p.item_at + k + 2)
                        var n = self.recovery.item(APP_SPACE, p.item_at + k + 3)
                        self.streams[j].send.on_lost(off, n, kind == _ITEM_STREAM_FIN)
                        carried = True
                k += 4
            if carried:
                packets += 1

    def _client_waiting(mut self):
        """The client sent an Initial or Handshake packet that brought nothing new: its
        own probe, or its first flight again. Either way it's waiting for ours, so ours
        goes again now rather than at our timeout (RFC 9002 6.2.3), a limited number of
        times so that two peers can't keep each other at it."""
        if self.early_resends >= _EARLY_RESENDS:
            return
        for space in [INITIAL_SPACE, HANDSHAKE_SPACE]:
            if self.recovery.spaces[space].eliciting_in_flight > 0 and not self.recovery.spaces[space].discarded:
                self.early_resends += 1
                self._crypto_again()
                return

    def _crypto_again(mut self):
        """A probe during the handshake carries every CRYPTO byte not yet acknowledged,
        at both levels (RFC 9002 6.2.4), not a PING: after a PING, a lost flight waits for
        the PING's acknowledgment and then loss detection, and under loss either can be
        lost too, past a client's patience for the handshake."""
        for level in [QUIC_INITIAL, QUIC_HANDSHAKE]:
            var space = _space(level)
            for i in range(self.recovery.spaces[space].sent_from, len(self.recovery.spaces[space].sent)):
                var p = self.recovery.spaces[space].sent[i]
                var k = 0
                while k + 3 < p.item_n:
                    if self.recovery.item(space, p.item_at + k) == _ITEM_CRYPTO:
                        var off = self.recovery.item(space, p.item_at + k + 2)
                        var n = self.recovery.item(space, p.item_at + k + 3)
                        self.crypto_tx[level].on_lost(off, n, False)
                    k += 4

    # ------------------------------------------------------------ ECN

    def _count_ecn(mut self, space: Int, ecn: Int):
        if ecn == _ECT0:
            self.recovery.spaces[space].ect0 += 1
        elif ecn == _ECT1:
            self.recovery.spaces[space].ect1 += 1
        elif ecn == _CE:
            self.recovery.spaces[space].ce += 1

    def ecn_begin_send(mut self) -> Bool:
        """Whether what's built from now until the next call goes out ECT(0)."""
        self.tx_marked = self.handshake_done and (
            self.ecn == _ECN_CAPABLE or (self.ecn == _ECN_TESTING and self.ecn_testing_sent < _ECN_TESTING_PACKETS)
        )
        return self.tx_marked

    def _ecn_feedback(mut self, f: Frame, acked: List[SentPacket], now: Int):
        """What an ACK frame that advances the largest acknowledged says of our marks (RFC
        9000 13.4.2.1): it must count at least every marked packet it newly acknowledges,
        and its counts never go down.
        If not, something on the path is clearing them, or the client isn't counting."""
        var newly = 0
        var largest_sent = -1
        for i in range(len(acked)):
            if acked[i].marked:
                newly += 1
            if acked[i].pn == f.a:
                largest_sent = acked[i].time_sent
        if f.type != ACK_ECN:
            if newly > 0:
                self.ecn = _ECN_FAILED
            return
        if f.ect0 < self.peer_ect0 or f.ect1 < self.peer_ect1 or f.ce < self.peer_ce:
            self.ecn = _ECN_FAILED
            return
        var more_ce = f.ce > self.peer_ce
        if f.ect0 - self.peer_ect0 + f.ce - self.peer_ce < newly:
            self.ecn = _ECN_FAILED
        elif newly > 0 and self.ecn == _ECN_TESTING:
            self.ecn = _ECN_CAPABLE
        self.peer_ect0 = f.ect0
        self.peer_ect1 = f.ect1
        self.peer_ce = f.ce
        if more_ce and largest_sent >= 0:
            self.recovery.on_ce(largest_sent, now)

    # ------------------------------------------------------------ connection IDs

    def wants_cid(self) -> Bool:
        """Whether the client should be given another connection ID (`add_cid`)."""
        if not self.handshake_done or self.state != STATE_OPEN or not self.have_peer_params:
            return False
        if self.next_local_seq >= _ISSUED_CIDS_MAX:
            return False
        return len(self.local_cids) < min(self.peer_params.active_connection_id_limit, _LOCAL_CIDS)

    def add_cid(mut self, var cid: List[UInt8], var token: List[UInt8]):
        self.local_cids.append(_LocalCid(self.next_local_seq, cid^, token^, True))
        self.next_local_seq += 1

    def _on_new_cid(mut self, payload: Int, f: Frame) -> Int:
        """A connection ID from the client (RFC 9000 19.15): `a` its sequence number,
        `b` the Retire Prior To."""
        if len(self.dcid) == 0:
            return PROTOCOL_VIOLATION  # it said it wouldn't have any
        for i in range(len(self.peer_cids)):
            var same = len(self.peer_cids[i].cid) == f.data_len and _same_bytes(
                Int(self.peer_cids[i].cid.unsafe_ptr()), payload + f.data, f.data_len
            )
            if self.peer_cids[i].seq == f.a:
                return 0 if same else PROTOCOL_VIOLATION  # a resend, or a contradiction
            if same:
                return PROTOCOL_VIOLATION  # one ID, two sequence numbers
        if f.a < self.retire_prior:
            self.retiring.append(f.a)  # already out of date
        else:
            var cid = List[UInt8](capacity=f.data_len)
            for i in range(f.data_len):
                cid.append(UInt8(_byte(payload + f.data + i)))
            var token = List[UInt8](capacity=RESET_TOKEN_LEN)
            for i in range(RESET_TOKEN_LEN):
                token.append(UInt8(_byte(payload + f.token + i)))
            self.peer_cids.append(_PeerCid(f.a, cid^, token^))
        if f.b > self.retire_prior:
            self.retire_prior = f.b
            self._retire_peer_cids()
        if len(self.peer_cids) > _PEER_CIDS or len(self.retiring) > _RETIRING_CIDS_MAX:
            return CONNECTION_ID_LIMIT_ERROR
        return 0

    def _retire_peer_cids(mut self):
        """Stop using the client's IDs before `retire_prior`, moving on from the
        one in use if it's among them."""
        var i = 0
        while i < len(self.peer_cids):
            if self.peer_cids[i].seq < self.retire_prior:
                self.retiring.append(self.peer_cids[i].seq)
                _ = self.peer_cids.pop(i)
            else:
                i += 1
        if self.dcid_seq < self.retire_prior:
            self._use_next_peer_cid()

    def _use_next_peer_cid(mut self):
        """The client's lowest ID not yet used becomes the one we send to."""
        var best = -1
        for i in range(len(self.peer_cids)):
            if self.peer_cids[i].seq > self.dcid_seq and (best < 0 or self.peer_cids[i].seq < self.peer_cids[best].seq):
                best = i
        if best >= 0:
            self.dcid = self.peer_cids[best].cid.copy()
            self.dcid_seq = self.peer_cids[best].seq

    def _on_retire_cid(mut self, seq: Int) -> Int:
        """The client is done with one of ours (RFC 9000 19.16)."""
        if seq >= self.next_local_seq:
            return PROTOCOL_VIOLATION
        for i in range(len(self.local_cids)):
            if self.local_cids[i].seq == seq:
                if _same_bytes(Int(self.local_cids[i].cid.unsafe_ptr()), self.rx_cid, CID_LEN):
                    return PROTOCOL_VIOLATION  # retired in a packet sent to it
                self.cids_gone.append(self.local_cids.pop(i))
                break
        return 0

    def _cid_frames_due(self) -> Bool:
        if len(self.retiring) > 0:
            return True
        for i in range(len(self.local_cids)):
            if self.local_cids[i].pending:
                return True
        return False

    def _cid_frames(mut self, budget: Int, mut items: List[Int], mut eliciting: Bool):
        for i in range(len(self.local_cids)):
            if self.local_cids[i].pending and budget - self.payload.readable() > 24 + CID_LEN + RESET_TOKEN_LEN:
                _put_var(self.payload, NEW_CONNECTION_ID)
                _put_var(self.payload, self.local_cids[i].seq)
                _put_var(self.payload, 0)
                self.payload.append_byte(UInt8(CID_LEN))
                self.payload.append(Int(self.local_cids[i].cid.unsafe_ptr()), CID_LEN)
                self.payload.append(Int(self.local_cids[i].token.unsafe_ptr()), RESET_TOKEN_LEN)
                self.local_cids[i].pending = False
                items.append(_ITEM_NEW_CID)
                items.append(self.local_cids[i].seq)
                items.append(0)
                items.append(0)
                eliciting = True
        while len(self.retiring) > 0 and budget - self.payload.readable() > 16:
            var seq = self.retiring.pop()
            _put_var(self.payload, RETIRE_CONNECTION_ID)
            _put_var(self.payload, seq)
            items.append(_ITEM_RETIRE_CID)
            items.append(seq)
            items.append(0)
            items.append(0)
            eliciting = True

    def _is_stateless_reset(self, data: Int, n: Int) -> Bool:
        """A datagram that doesn't open: is it ending in a token the client gave
        us (RFC 9000 10.3.1)?"""
        if n < 21:
            return False
        for i in range(len(self.peer_cids)):
            if len(self.peer_cids[i].token) == RESET_TOKEN_LEN and _same_bytes(
                Int(self.peer_cids[i].token.unsafe_ptr()), data + n - RESET_TOKEN_LEN, RESET_TOKEN_LEN
            ):
                return True
        return False

    # ------------------------------------------------------------ paths

    def _migrate(mut self, peer: Int, change: Int, n: Int, now: Int):
        """The client has moved to `peer` (RFC 9000 9.3): what we send goes there
        from now on, as far as that address has earned, until it proves itself."""
        var back = len(self.old_peer) > 0 and _address_change(Int(self.old_peer.unsafe_ptr()), peer) == SAME_ADDRESS
        if self.validated:
            self.old_peer = self.peer.copy()
        _copy(Int(self.peer.unsafe_ptr()), peer, len(self.peer))
        if change == NEW_ADDRESS:
            self.recovery.new_path(now)
            self.pmtu = MAX_DATAGRAM
            self.pmtu_probe = 0
            self.pmtu_pending = False
            self.pmtu_restart = True
            self.ecn = _ECN_TESTING
            self.ecn_testing_sent = 0
        # A client that moved by itself uses a new ID, so as not to be followed
        # (9.5), and we use a new one of its too. A NAT's rebinding changes neither.
        if not _same_bytes(Int(self.last_rx_cid.unsafe_ptr()), self.rx_cid, CID_LEN):
            var was = self.dcid_seq
            self._use_next_peer_cid()
            if self.dcid_seq != was:
                self.retiring.append(was)
                for i in range(len(self.peer_cids)):
                    if self.peer_cids[i].seq == was:
                        _ = self.peer_cids.pop(i)
                        break
            for i in range(CID_LEN):
                self.last_rx_cid[i] = UInt8(_byte(self.rx_cid + i))
        if back:
            self.validated = True  # it proved this one before
            self.challenge_pending = False
            self.challenge_deadline = 0
            self.old_peer.clear()
            self._path_proven()
            return
        self.validated = False
        self.bytes_received = n
        self.bytes_sent = 0
        if random_bytes(Int(self.challenge.unsafe_ptr()), 8):
            self.challenge_pending = True
            self.challenge_tries = 1
            self.challenge_deadline = now + self._challenge_wait()

    def _challenge_wait(self) -> Int:
        return max(self._pto(), _PATH_RETRY_NS)

    def _challenge_unanswered(mut self, now: Int):
        if self.challenge_tries < _PATH_TRIES:
            self.challenge_tries += 1
            self.challenge_pending = True
            self.challenge_deadline = now + self._challenge_wait()
            return
        self.challenge_pending = False
        self.challenge_deadline = 0
        if len(self.old_peer) == 0:
            self.state = STATE_CLOSED  # nowhere proven to go (RFC 9000 9.3.2): silently
            return
        self.peer = self.old_peer.copy()
        self.old_peer.clear()
        self.validated = True

    def _on_challenge(mut self, data: Int):
        """Answered to where it came from, and only as much as it's earned there."""
        self.path_response.clear()
        for k in range(8):
            self.path_response.append(UInt8(_byte(data + k)))
        self.response_to.clear()
        for k in range(len(self.peer)):
            self.response_to.append(UInt8(_byte(self.rx_peer + k)))
        var here = _address_change(Int(self.peer.unsafe_ptr()), self.rx_peer) == SAME_ADDRESS
        self.response_limit = MIN_INITIAL_DATAGRAM if here and self.validated else min(3 * self.rx_size, MIN_INITIAL_DATAGRAM)

    def _on_path_response(mut self, data: Int):
        """It may come by any path (RFC 9000 8.2.3); one we didn't ask for means nothing."""
        if self.challenge_deadline == 0 or not _same_bytes(Int(self.challenge.unsafe_ptr()), data, 8):
            return
        self.validated = True
        self.challenge_pending = False
        self.challenge_deadline = 0
        self.old_peer.clear()
        self._path_proven()

    def _path_proven(mut self):
        if self.pmtu_restart:
            self.pmtu_restart = False
            self._pmtu_start()

    def path_datagram(mut self, buf: Int, room: Int, now: Int) -> Int:
        """A datagram of path validation, if one is due, into `buf`, to go alone to
        `path_to`: its length, or 0. An answer first, then a challenge of ours."""
        if self.state != STATE_OPEN or not self.tx[QUIC_APP].ready():
            return 0
        var size = min(room, MIN_INITIAL_DATAGRAM)
        if len(self.path_response) > 0:
            size = min(size, self.response_limit)
            if size < _PATH_DATAGRAM_MIN:
                self.path_response.clear()  # too little earned: it can ask again
                return 0
            self.path_to = self.response_to.copy()
            self.path_sending = PATH_RESPONSE
        elif self.challenge_pending:
            if not self.validated:
                size = min(size, 3 * self.bytes_received - self.bytes_sent)
            if size < _PATH_DATAGRAM_MIN:
                return 0
            self.path_to = self.peer.copy()
            self.path_sending = PATH_CHALLENGE
        else:
            return 0
        var ours = self.path_sending == PATH_CHALLENGE  # it counts on this path
        var n = self._packet(QUIC_APP, buf, size, size, now)
        self.path_sending = 0
        if ours:
            self.bytes_sent += n
        return n

    # ------------------------------------------------------------ path MTU

    def _pmtu_start(mut self):
        var top = _path_max(self.peer)
        if self.have_peer_params:
            top = min(top, self.peer_params.max_udp_payload_size)
        if top - self.pmtu <= _PMTU_STEP:
            return
        self.pmtu_top = top
        self.pmtu_hi = top + 1
        self._pmtu_next()

    def _pmtu_next(mut self):
        """The next size to try: the largest first (most paths carry it),
        then halfway between what's known to pass and what isn't."""
        self.pmtu_tries = 0
        if self.pmtu_hi - self.pmtu <= _PMTU_STEP:
            self.pmtu_probe = 0
            self.pmtu_pending = False
            return
        self.pmtu_probe = self.pmtu_top if self.pmtu_hi == self.pmtu_top + 1 else (self.pmtu + self.pmtu_hi) // 2
        self.pmtu_pending = True

    def _pmtu_result(mut self, size: Int, acked: Bool):
        """A probe of `size` bytes was acknowledged, or lost."""
        if size != self.pmtu_probe:
            return  # an old one (the search moved on)
        if acked:
            if size > self.pmtu:
                self.pmtu = size
                self.recovery.max_datagram = size
            self._pmtu_next()
            return
        self.pmtu_tries += 1
        if self.pmtu_tries < _PMTU_TRIES:
            self.pmtu_pending = True
            return
        self.pmtu_hi = size
        self._pmtu_next()

    def _black_hole(mut self):
        """Persistent congestion at a raised size: the path may have
        stopped carrying it. Back to the starting size, and no more
        probes."""
        if not self.recovery.persistent:
            return
        self.recovery.persistent = False
        if self.pmtu > MAX_DATAGRAM:
            self.pmtu = MAX_DATAGRAM
            self.recovery.max_datagram = MAX_DATAGRAM
            self.pmtu_probe = 0
            self.pmtu_pending = False

    def probe_datagram(mut self, buf: Int, room: Int, now: Int) -> Int:
        """A path MTU probe, if one is due, into `buf`: its length (sent
        on its own, at its size), or 0."""
        if not self.pmtu_pending or self.state != STATE_OPEN or not self.tx[QUIC_APP].ready() or not self.validated:
            return 0
        var size = self.pmtu_probe
        if size > room or self.recovery.window() < size:
            return 0
        self.pmtu_sending = True
        var n = self._packet(QUIC_APP, buf, size, size, now)
        self.pmtu_sending = False
        if n > 0:
            self.pmtu_pending = False
            self.bytes_sent += n
        return n

    # ------------------------------------------------------------ sending

    def _wants(self, level: Int, now: Int, mut first_stream: Int) -> Bool:
        """Whether a packet at `level` has something to carry."""
        if not self.tx[level].ready():
            return False
        if self.close_pending:
            return True
        var space = _space(level)
        if self.recovery.spaces[space].ack_pending:
            if level != QUIC_APP or self.recovery.spaces[space].eliciting_unacked >= 2:
                return True
            if self.ack_deadline != 0 and now >= self.ack_deadline:
                return True
        if self.crypto_tx[level].has_data():
            return True
        if self.probe_ping and self.recovery.probe_space == space:
            return True
        if level == QUIC_APP:
            if self.handshake_done_pending or self.max_data_pending or self.max_streams_pending or self.new_token_pending:
                return True
            if self._cid_frames_due():
                return True
            if self.stream_frames_due:
                return True
            for i in range(first_stream, len(self.streams)):
                if self._stream_can_send(i):
                    first_stream = i
                    return True
        return False

    def _stream_can_send(self, i: Int) -> Bool:
        var s = Pointer(to=self.streams[i])
        if s[].stopped or s[].reset_code >= 0 or not s[].send.has_data():
            return False
        if not s[].send.lost.is_empty():
            return True
        if s[].send.next_new < s[].send.end:
            return s[].send.next_new < s[].send_limit and self.sent_data < self.max_data_peer
        return True  # a FIN alone

    def datagram_size(self) -> Int:
        """The size of a full datagram to this client."""
        if self.have_peer_params:
            return min(self.pmtu, max(self.peer_params.max_udp_payload_size, MIN_INITIAL_DATAGRAM))
        return MIN_INITIAL_DATAGRAM

    def next_datagram(mut self, buf: Int, room: Int, now: Int, fill: Bool = False) -> Int:
        """The next datagram to send into `buf` (at most `room` bytes): its
        length, or 0 when there's nothing to send now. With `fill`, a 1-RTT
        packet that is nearly full is padded to exactly full, so that a
        burst's datagrams share one size (for GSO)."""
        var first_stream = 0
        return self._burst_datagram(buf, room, now, first_stream, fill)

    def _burst_datagram(mut self, buf: Int, room: Int, now: Int, mut first_stream: Int, fill: Bool = False) -> Int:
        """One datagram in an uninterrupted flush. No stream can acquire
        data, credit or a retransmission, or move in the list, while the
        server is only sending. Start each new flush at stream zero."""
        if self.state == STATE_DRAINING or self.state == STATE_CLOSED:
            return 0
        self.fill = fill
        var limit = min(room, self.datagram_size())
        if not self.validated:
            limit = min(limit, 3 * self.bytes_received - self.bytes_sent)
        if limit < 64:
            return 0
        # The levels with something to send, in order (on the stack: this
        # runs for every datagram).
        var levels = Array[Int, 3](fill=0)
        var count = 0
        for level in range(3):
            if self._wants(level, now, first_stream):
                levels[count] = level
                count += 1
        if count == 0:
            return 0
        var pad = False
        if levels[0] == QUIC_INITIAL and (self.crypto_tx[QUIC_INITIAL].has_data() or self.probe_ping):
            pad = True  # an ack-eliciting Initial: 1200 bytes (14.1)
            if limit < MIN_INITIAL_DATAGRAM:
                return 0
        var total = 0
        for k in range(count):
            var last = k == count - 1
            var pad_to = MIN_INITIAL_DATAGRAM - total if pad and last else 0
            var n = self._packet(levels[k], buf + total, limit - total, pad_to, now, first_stream)
            total += n
            if limit - total < 64:
                break
        if self.close_pending and total > 0:
            self.close_pending = False
            self.state = STATE_DRAINING  # one close, then quiet
            self.drain_deadline = now + self._drain_ns()
        if self.probe_again > 0 and total > 0:
            self.probe_again -= 1
            self._crypto_again()  # the next datagram carries the flight once more
        self.bytes_sent += total
        return total

    def _ack_frame(mut self, space: Int, now: Int):
        var r = Pointer(to=self.recovery.spaces[space].received)
        var count = len(r[])
        if count == 0:
            return
        var largest = r[].highest()
        var delay = (now - self.recovery.spaces[space].largest_received_time) // 1000 >> 3
        var counts = self.recovery.spaces[space].ect0 + self.recovery.spaces[space].ect1 + self.recovery.spaces[space].ce > 0
        _put_var(self.payload, ACK_ECN if counts else ACK)
        _put_var(self.payload, largest)
        _put_var(self.payload, max(delay, 0))
        _put_var(self.payload, count - 1)
        _put_var(self.payload, largest - r[].start(count - 1))
        var prev_smallest = r[].start(count - 1)
        var i = count - 2
        while i >= 0:
            var hi = r[].end(i) - 1
            var lo = r[].start(i)
            _put_var(self.payload, prev_smallest - hi - 2)
            _put_var(self.payload, hi - lo)
            prev_smallest = lo
            i -= 1
        if counts:
            _put_var(self.payload, self.recovery.spaces[space].ect0)
            _put_var(self.payload, self.recovery.spaces[space].ect1)
            _put_var(self.payload, self.recovery.spaces[space].ce)
        self.recovery.spaces[space].ack_pending = False
        self.recovery.spaces[space].eliciting_unacked = 0
        if space == APP_SPACE:
            self.ack_deadline = 0

    def _packet(mut self, level: Int, dst: Int, room: Int, pad_to: Int, now: Int, first_stream: Int = 0) -> Int:
        """Build and protect one packet at `level` into `dst`: its length,
        or 0."""
        var space = _space(level)
        var long = level != QUIC_APP
        var pn = self.recovery.spaces[space].next_pn
        var pn_len = 2 if pn - self.recovery.spaces[space].largest_acked < 16000 else 4
        # The header: long (type, version, both IDs, a token length for an
        # Initial, a two-byte Length) or short (our peer's ID), written in
        # place (the payload goes after it, once built).
        var hlen = (7 + len(self.dcid) + len(self.scid) + (1 if level == QUIC_INITIAL else 0)) if long else 1 + len(self.dcid)
        var fixed = hlen + (2 if long else 0) + pn_len + TAG_LEN
        var budget = room - fixed
        if budget < 16:
            return 0
        var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
        if long:
            var kind = 0 if level == QUIC_INITIAL else 2
            if self.version == QUIC_V2:
                kind += 1  # Initial 1, Handshake 3
            p[unsafe_offset=0] = UInt8(0xC0 | (kind << 4) | (pn_len - 1))
            _set_version(dst + 1, self.version)
            p[unsafe_offset=5] = UInt8(len(self.dcid))
            _copy(dst + 6, Int(self.dcid.unsafe_ptr()), len(self.dcid))
            var at = 6 + len(self.dcid)
            p[unsafe_offset=at] = UInt8(len(self.scid))
            _copy(dst + at + 1, Int(self.scid.unsafe_ptr()), len(self.scid))
            if level == QUIC_INITIAL:
                p[unsafe_offset=at + 1 + len(self.scid)] = 0  # no token
        else:
            if level == QUIC_APP:
                self._maybe_update()
            p[unsafe_offset=0] = UInt8(0x40 | (self.tx_phase << 2) | (pn_len - 1))
            _copy(dst + 1, Int(self.dcid.unsafe_ptr()), len(self.dcid))
        self.payload.clear()
        # What the packet carries (records, four Ints each): the
        # connection's list, kept with its capacity (`on_packet_sent`
        # copies it).
        var items = List[Int]()
        swap(items, self.pkt_items)
        items.clear()
        var size = self._fill(level, space, dst, budget, fixed, hlen, pn, pn_len, pad_to, now, long, items, first_stream)
        swap(items, self.pkt_items)
        return size

    def _fill(
        mut self,
        level: Int,
        space: Int,
        dst: Int,
        budget: Int,
        fixed: Int,
        hlen: Int,
        pn: Int,
        pn_len: Int,
        pad_to: Int,
        now: Int,
        long: Bool,
        mut items: List[Int],
        first_stream: Int,
    ) -> Int:
        """`_packet`'s frames, then the packet protected after the header
        at `dst`: its length, or 0."""
        var eliciting = False
        var streams = 0
        # fixed includes the header up to the packet number, the packet
        # number itself and the tag. The payload starts just past the header.
        var body = dst + (fixed - TAG_LEN)
        if self.close_pending:
            self._close_frame(level)
        elif self.path_sending != 0:
            # Lost, a new one goes: `_challenge_unanswered`, or the client asks again.
            _put_var(self.payload, self.path_sending)
            if self.path_sending == PATH_RESPONSE:
                self.payload.append(Int(self.path_response.unsafe_ptr()), 8)
                self.path_response.clear()
            else:
                self.payload.append(Int(self.challenge.unsafe_ptr()), 8)
                self.challenge_pending = False
            eliciting = True
        elif self.pmtu_sending:
            # A probe: PING alone (and padding), so that its loss costs
            # nothing to send again.
            _put_var(self.payload, PING)
            items.append(_ITEM_PMTU)
            items.append(self.pmtu_probe)
            items.append(0)
            items.append(0)
            eliciting = True
        else:
            if self.recovery.spaces[space].ack_pending or (level != QUIC_APP and not self.recovery.spaces[space].received.is_empty() and self.crypto_tx[level].has_data()):
                self._ack_frame(space, now)
            var cc = self.recovery.window() >= self.pmtu or self.probe_ping
            # CRYPTO: the handshake's bytes at this level.
            while cc and self.crypto_tx[level].has_data() and budget - self.payload.readable() > 24:
                var off = 0
                var n = 0
                if not self.crypto_tx[level].next_chunk(budget - self.payload.readable() - 16, off, n):
                    break
                _put_var(self.payload, CRYPTO)
                _put_var(self.payload, off)
                _put_var(self.payload, n)
                self.payload.append(self.crypto_tx[level].at(off), n)
                self.crypto_tx[level].sent(off, n)
                items.append(_ITEM_CRYPTO)
                items.append(level)
                items.append(off)
                items.append(n)
                eliciting = True
            if level == QUIC_APP and cc:
                streams = self._app_frames(body, budget, items, eliciting, first_stream)
            if self.probe_ping and self.recovery.probe_space == space and not eliciting:
                _put_var(self.payload, PING)
                eliciting = True
        # STREAM frames are already in the packet, after any control
        # frames. If any went out, the packet is eliciting and there's
        # no probe PING to insert before them.
        var prefix = self.payload.readable()
        var plen = prefix + streams
        if plen == 0:
            return 0
        if eliciting and self.recovery.probe_space == space and not self.pmtu_sending and self.path_sending == 0:
            self.probe_ping = False
        # Padding: room for the header protection sample, and the 1200
        # bytes an ack-eliciting Initial's datagram needs.
        var want = max(plen, 4 - pn_len)
        if pad_to > 0:
            want = max(want, pad_to - fixed)
        if self.fill and not long and plen >= budget - 48:
            want = budget  # exactly full: the burst keeps one size
        want = min(want, budget)
        if want > plen:
            unsafe_memset(Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=body + plen), 0, want - plen)
            plen = want
        # After the header: Length, packet number; then the payload; then
        # seal.
        var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
        var at = hlen
        if long:
            at += put_varint(dst + at, pn_len + plen + TAG_LEN, 2)
        for i in range(pn_len):
            p[unsafe_offset=at] = UInt8((pn >> (8 * (pn_len - 1 - i))) & 0xFF)
            at += 1
        var header_len = at
        if prefix > 0:
            _copy(body, self.payload.read_ptr(), prefix)
        var size = self.tx[level].seal(dst, header_len, pn_len, pn, plen)
        if size < 0:
            return 0
        _ = self.recovery.take_pn(space)
        var marked = level == QUIC_APP and self.tx_marked and self.path_sending == 0 and not self.pmtu_sending
        if marked:
            self.ecn_testing_sent += 1
        self.recovery.on_packet_sent(space, pn, now, size, eliciting, items, marked)
        if level == QUIC_APP:
            self.tx_phase_packets += 1
        return size

    def _close_frame(mut self, level: Int):
        """CONNECTION_CLOSE: an application close only in 1-RTT; in the
        handshake's packets it becomes APPLICATION_ERROR (RFC 9000 10.2.3)."""
        if self.close_app and level == QUIC_APP:
            _put_var(self.payload, CONNECTION_CLOSE_APP)
            _put_var(self.payload, self.close_code)
        else:
            _put_var(self.payload, CONNECTION_CLOSE)
            _put_var(self.payload, 0x0C if self.close_app else self.close_code)
            _put_var(self.payload, self.close_frame)
        _put_var(self.payload, 0)  # no reason phrase

    def _stream_frames(mut self, budget: Int, mut items: List[Int], mut eliciting: Bool):
        """The MAX_STREAM_DATA and RESET_STREAM frames streams owe, as many as fit:
        `stream_frames_due` stays set while any is left."""
        var left = False
        for i in range(len(self.streams)):
            if self.streams[i].recv_limit_sent:
                continue
            if budget - self.payload.readable() <= 24:
                left = True
                continue
            _put_var(self.payload, MAX_STREAM_DATA)
            _put_var(self.payload, self.streams[i].id)
            _put_var(self.payload, self.streams[i].recv_limit)
            self.streams[i].recv_limit_sent = True
            items.append(_ITEM_MAX_STREAM_DATA)
            items.append(self.streams[i].id)
            items.append(0)
            items.append(0)
            eliciting = True
        for i in range(len(self.streams)):
            if not self.streams[i].reset_pending:
                continue
            if budget - self.payload.readable() <= 32:
                left = True
                continue
            _put_var(self.payload, RESET_STREAM)
            _put_var(self.payload, self.streams[i].id)
            _put_var(self.payload, self.streams[i].reset_code)
            _put_var(self.payload, self.streams[i].send.next_new)
            self.streams[i].reset_pending = False
            items.append(_ITEM_RESET)
            items.append(self.streams[i].id)
            items.append(0)
            items.append(0)
            eliciting = True
        self.stream_frames_due = left

    def _app_frames(mut self, body: Int, budget: Int, mut items: List[Int], mut eliciting: Bool, first_stream: Int) -> Int:
        """Stage control frames in payload. Put STREAM frames directly
        in the datagram after them and return just the latter's length."""
        if self.handshake_done_pending:
            _put_var(self.payload, HANDSHAKE_DONE)
            self.handshake_done_pending = False
            items.append(_ITEM_HANDSHAKE_DONE)
            items.append(0)
            items.append(0)
            items.append(0)
            eliciting = True
        if self.new_token_pending and budget - self.payload.readable() > len(self.new_token) + 8:
            _put_var(self.payload, NEW_TOKEN)
            _put_var(self.payload, len(self.new_token))
            self.payload.append(Int(self.new_token.unsafe_ptr()), len(self.new_token))
            self.new_token_pending = False
            items.append(_ITEM_NEW_TOKEN)
            items.append(0)
            items.append(0)
            items.append(0)
            eliciting = True
        self._cid_frames(budget, items, eliciting)
        if self.max_data_pending:
            _put_var(self.payload, MAX_DATA)
            _put_var(self.payload, self.max_data_local)
            self.max_data_pending = False
            items.append(_ITEM_MAX_DATA)
            items.append(0)
            items.append(0)
            items.append(0)
            eliciting = True
        if self.max_streams_pending:
            _put_var(self.payload, MAX_STREAMS_BIDI)
            _put_var(self.payload, self.max_bidi_local)
            _put_var(self.payload, MAX_STREAMS_UNI)
            _put_var(self.payload, self.max_uni_local)
            self.max_streams_pending = False
            items.append(_ITEM_MAX_STREAMS)
            items.append(0)
            items.append(0)
            items.append(0)
            eliciting = True
        if self.stream_frames_due:
            self._stream_frames(budget, items, eliciting)
        # STREAM frames: each stream's lost bytes, then new ones, within
        # the client's limits for it and for the connection.
        var prefix = self.payload.readable()
        var at = prefix
        for i in range(first_stream, len(self.streams)):
            while True:
                # A full packet has no room for any further stream.
                if budget - at <= 32:
                    return at - prefix
                if not self._stream_can_send(i):
                    break
                var s = Pointer(to=self.streams[i])
                # The frame's header, at most: its type, the stream ID, an
                # offset no larger than the stream's end, a length of two
                # bytes (a packet holds less than 16 KiB).
                comptime assert PMTU_MAX < 16384, "a STREAM length fits in two bytes"
                var room = budget - at - 3 - varint_size(s[].id) - varint_size(s[].send.end)
                var off = 0
                var n = 0
                if not s[].send.next_range(room, off, n):
                    break
                var is_new = off + n > s[].send.next_new
                if is_new:
                    var allowed = min(s[].send_limit, off + (self.max_data_peer - self.sent_data))
                    if off + n > allowed:
                        n = max(allowed - off, 0)
                        if n == 0 and not (s[].send.fin and off == s[].send.end):
                            break
                var fin = s[].send.fin_with(off, n)
                # off <= end, and n <= room. Even a retransmission
                # cannot need more bytes than the header allowed above.
                var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=body + at)
                p[] = UInt8(STREAM | (0x04 if off != 0 else 0) | 0x02 | Int(fin))
                at += 1
                at += put_varint(body + at, s[].id)
                if off != 0:
                    at += put_varint(body + at, off)
                at += put_varint(body + at, n)
                if n > 0:
                    s[].send.copy_range(body + at, off, n)
                    at += n
                if is_new:
                    self.sent_data += off + n - max(off, s[].send.next_new)
                s[].send.sent(off, n)
                var record: Array[Int, 4] = [_ITEM_STREAM_FIN if fin else _ITEM_STREAM, s[].id, off, n]
                items.extend(Span(record))
                eliciting = True
        return at - prefix
