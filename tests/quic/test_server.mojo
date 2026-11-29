# A QUIC endpoint (`mojo_http/quic/server.mojo`) and the connections it holds: a
# datagram that looks like a client's first Initial opens one, until the endpoint
# holds `_RETRY_ABOVE`; from there a new client gets a Retry instead, whether or not
# `retry` is set, and only the Initial that brings its token back opens another.
#
# The endpoint is given its datagrams directly (`_datagram`); what it sends goes to
# its own socket, where the test reads it.

from std.testing import assert_equal, TestSuite

from mojo_http.net.udp import NO_DATAGRAM, PEER_SIZE, UdpSocket
from mojo_http.platform.socket import SockAddrIn6, parse_ipv4
from mojo_http.quic.conn import CID_LEN
from mojo_http.quic.server import _RETRY_ABOVE, QuicServer
from mojo_http.runtime import Runtime
from mojo_http.tls.session import TlsConfig

comptime _CERT = "tests/tls/data/test_ecdsa_cert.pem"
comptime _KEY = "tests/tls/data/test_ecdsa_key.pem"
comptime _SIZE = 1200


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _no_app(app_ctx: Int, conn: Int):
    pass


def _initial(n: Int, dcid: List[UInt8], token: List[UInt8]) -> List[UInt8]:
    """A datagram of 1200 bytes that says it is a client's first Initial for `dcid`,
    from the client numbered `n` (its own connection ID), with `token`. What follows
    the header is nothing a key would open: the endpoint doesn't look before it
    makes the connection."""
    var p = List[UInt8]()
    for b in [0xC0, 0, 0, 0, 1, len(dcid)]:
        p.append(UInt8(b))
    for b in dcid:
        p.append(b)
    p.append(8)
    for i in range(8):
        p.append(UInt8((n >> (8 * i)) & 0xFF))
    p.append(UInt8(len(token)))  # under 64: a one-byte varint
    for b in token:
        p.append(b)
    var length = _SIZE - (len(p) + 2)
    p.append(UInt8(0x40 | (length >> 8)))
    p.append(UInt8(length & 0xFF))
    for i in range(length):
        p.append(UInt8((n * 31 + i * 7) & 0xFF))
    return p^


def _first_id(n: Int) -> List[UInt8]:
    """The Destination Connection ID client `n` made up."""
    var id = List[UInt8]()
    for i in range(8):
        id.append(UInt8(0x80 ^ ((n >> (8 * i)) & 0xFF)))
    return id^


@no_inline
def _many_connections(config: Int) -> Int:
    """0, or the step that failed."""
    var sock: UdpSocket
    try:
        sock = UdpSocket.bind("127.0.0.1", 0)
    except:
        return 1
    # Where the "clients" are: the endpoint's own socket.
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    Pointer[SockAddrIn6, MutUntrackedOrigin](unsafe_from_address=Int(peer.unsafe_ptr()))[] = SockAddrIn6.ipv4(
        UInt32(parse_ipv4("127.0.0.1")), sock.local_port()
    )
    var at = Int(peer.unsafe_ptr())
    var server = QuicServer(sock, config, _no_app)  # `retry` not set
    var back = List[UInt8](length=2048, fill=0)
    var from_ = List[UInt8](length=PEER_SIZE, fill=0)
    var failed = 0
    # Up to the bound, each opens a connection and nothing is sent.
    for n in range(_RETRY_ABOVE):
        var d = _initial(n, _first_id(n), List[UInt8]())
        server._datagram(Int(d.unsafe_ptr()), len(d), at, 1000)
        _ = d^
    if server.connection_count() != _RETRY_ABOVE:
        failed = 2
    if failed == 0 and sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr())) != NO_DATAGRAM:
        failed = 3
    # From there: no connection for the next ones, however many, and a Retry each.
    var got = 0
    if failed == 0:
        for n in range(_RETRY_ABOVE, _RETRY_ABOVE + 8):
            var d = _initial(n, _first_id(n), List[UInt8]())
            server._datagram(Int(d.unsafe_ptr()), len(d), at, 1000)
            _ = d^
            got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
            if server.connection_count() != _RETRY_ABOVE:
                failed = 4
                break
            # A Retry (long header, type 3), to the client's own ID, from a new one.
            if got < 7 + 8 + 1 + CID_LEN + 16 or Int(back[0]) != 0xF0 or Int(back[5]) != 8 or Int(back[14]) != CID_LEN:
                failed = 5
                break
            if Int(back[6]) != (n & 0xFF) or Int(back[7]) != ((n >> 8) & 0xFF):
                failed = 6
                break
    # A client that answers the Retry (the new ID, the token) is taken as before.
    if failed == 0:
        var id = List[UInt8]()
        for i in range(CID_LEN):
            id.append(back[15 + i])
        var token = List[UInt8]()
        for i in range(15 + CID_LEN, got - 16):
            token.append(back[i])
        if len(token) == 0 or len(token) >= 64:
            failed = 7
        else:
            var n = _RETRY_ABOVE + 7
            var d = _initial(n, id, token)
            server._datagram(Int(d.unsafe_ptr()), len(d), at, 1000)
            _ = d^
            if server.connection_count() != _RETRY_ABOVE + 1:
                failed = 8
            elif sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr())) != NO_DATAGRAM:
                failed = 9
    _ = server^  # its connections go with it
    sock.close()
    _ = back^
    _ = from_^
    _ = peer^
    return failed


__async def _run(config: Int) -> Int:
    return _many_connections(config)


def test_an_endpoint_holding_many_connections_asks_for_a_retry() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var rt = Runtime()
    assert_equal(rt.block_on(_run(Int(Pointer(to=config)))), 0)
    _ = config^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
