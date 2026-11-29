# A QUIC endpoint (`mojo_http/quic/server.mojo`) and the connections it holds: a
# datagram that looks like a client's first Initial opens one, until
# `RETRY_HALF_OPEN` of the endpoint's connections are half open (their handshake
# neither complete nor failed); while they are, a new client gets a Retry instead,
# whether or not `retry` is set, and only the Initial that brings its token back
# opens another. Connections whose handshake is complete don't count, however many,
# and a connection leaves the count whichever way its handshake ends: complete,
# closed, timed out.
#
# The endpoint is given its datagrams directly (`_datagram`); what it sends goes to
# its own socket, where the test reads it. No client here completes a handshake: the
# test says of a connection that it has (`handshake_done`) and the endpoint finds it
# so at the connection's next datagram. A real client's handshakes, more than the
# threshold of them held at once, are tests/h3/h3_check.py's (`many_connections`).

from std.testing import assert_equal, TestSuite

from mojo_http.net.udp import NO_DATAGRAM, PEER_SIZE, UdpSocket
from mojo_http.platform.socket import SockAddrIn6, parse_ipv4
from mojo_http.quic.conn import CID_LEN, IDLE_TIMEOUT_MS
from mojo_http.quic.server import RETRY_HALF_OPEN, ConnPtr, QuicServer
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


comptime _ESTABLISHED = 4 * RETRY_HALF_OPEN
"""Connections with their handshake complete that the endpoint holds throughout."""
comptime _T0 = 1000
"""When the datagrams come (ns)."""


def _send(mut server: QuicServer, n: Int, at: Int):
    """Client `n`'s first Initial, without a token (again, if it was sent before:
    the connection it opened then takes it, and makes nothing of it)."""
    var d = _initial(n, _first_id(n), List[UInt8]())
    server._datagram(Int(d.unsafe_ptr()), len(d), at, _T0)
    _ = d^


def _quiet(sock: UdpSocket, mut back: List[UInt8], mut from_: List[UInt8]) -> Bool:
    """The endpoint has sent nothing."""
    return sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr())) == NO_DATAGRAM


def _is_retry(back: List[UInt8], got: Int, n: Int) -> Bool:
    """A Retry (long header, type 3), to client `n`'s own ID, from a new one."""
    if got < 7 + 8 + 1 + CID_LEN + 16 or Int(back[0]) != 0xF0 or Int(back[5]) != 8 or Int(back[14]) != CID_LEN:
        return False
    return Int(back[6]) == (n & 0xFF) and Int(back[7]) == ((n >> 8) & 0xFF)


@no_inline
def _half_open_connections(config: Int) -> Int:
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
    var next = 0  # the next client's number
    # Many connections, a few at a time, each one's handshake then complete: four
    # times the threshold are held, none is half open, and nobody was asked for a Retry.
    for _ in range(_ESTABLISHED // 50):
        for n in range(next, next + 50):
            _send(server, n, at)
        if server.connection_count() != next + 50 or server.half_open != 50:
            failed = 2  # one of them was asked for a Retry, or left the count early
            break
        for n in range(next, next + 50):
            ConnPtr(unsafe_from_address=server.conns[n])[].handshake_done = True
            _send(server, n, at)
        next += 50
    if failed == 0 and (server.connection_count() != _ESTABLISHED or server.half_open != 0):
        failed = 3
    if failed == 0 and not _quiet(sock, back, from_):
        failed = 4
    # Then clients that go no further than their first datagram: up to the threshold
    # each opens a connection and nothing is sent.
    if failed == 0:
        for n in range(next, next + RETRY_HALF_OPEN):
            _send(server, n, at)
        next += RETRY_HALF_OPEN
        if server.connection_count() != _ESTABLISHED + RETRY_HALF_OPEN or server.half_open != RETRY_HALF_OPEN:
            failed = 5
        elif not _quiet(sock, back, from_):
            failed = 6
    # From there: no connection for the next ones, however many, and a Retry each.
    var got = 0
    if failed == 0:
        for n in range(next, next + 8):
            _send(server, n, at)
            got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
            if server.connection_count() != _ESTABLISHED + RETRY_HALF_OPEN:
                failed = 7
                break
            if not _is_retry(back, got, n):
                failed = 8
                break
        next += 8
    # A client that answers the Retry (the new ID, the token) is taken as before,
    # and is one more whose handshake isn't over.
    if failed == 0:
        var id = List[UInt8]()
        for i in range(CID_LEN):
            id.append(back[15 + i])
        var token = List[UInt8]()
        for i in range(15 + CID_LEN, got - 16):
            token.append(back[i])
        if len(token) == 0 or len(token) >= 64:
            failed = 9
        else:
            var d = _initial(next - 1, id, token)
            server._datagram(Int(d.unsafe_ptr()), len(d), at, _T0)
            _ = d^
            if server.connection_count() != _ESTABLISHED + RETRY_HALF_OPEN + 1 or server.half_open != RETRY_HALF_OPEN + 1:
                failed = 10
            elif not _quiet(sock, back, from_):
                failed = 11
    # It stops when fewer are half open. Two complete their handshake: one below the
    # threshold, so the next client is taken without a Retry, and is the one that
    # brings it back.
    if failed == 0:
        for n in range(_ESTABLISHED, _ESTABLISHED + 2):
            ConnPtr(unsafe_from_address=server.conns[n])[].handshake_done = True
            _send(server, n, at)
        if server.half_open != RETRY_HALF_OPEN - 1:
            failed = 12
    if failed == 0:
        _send(server, next, at)
        _send(server, next + 1, at)
        next += 2
        got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
        if server.connection_count() != _ESTABLISHED + RETRY_HALF_OPEN + 2 or server.half_open != RETRY_HALF_OPEN:
            failed = 13
        elif not _is_retry(back, got, next - 1):
            failed = 14
    # Three fail theirs (the connection closes, and stays a while to say so): they
    # are held and not counted.
    if failed == 0:
        for n in range(_ESTABLISHED + 2, _ESTABLISHED + 5):
            ConnPtr(unsafe_from_address=server.conns[n])[].close(0x0A)
            _send(server, n, at)
        if server.connection_count() != _ESTABLISHED + RETRY_HALF_OPEN + 2 or server.half_open != RETRY_HALF_OPEN - 3:
            failed = 15
    # The rest time out, in a turn of the endpoint's own (as do the others here:
    # nobody sends anything more). Every connection is gone, and none is counted:
    # a count left behind would ask for a Retry for ever.
    if failed == 0:
        for k in range(server.connection_count()):
            ConnPtr(unsafe_from_address=server.conns[k])[].on_timer(_T0 + (IDLE_TIMEOUT_MS + 1000) * 1_000_000)
        _ = server.step()
        if server.connection_count() != 0:
            failed = 16
        elif server.half_open != 0:
            failed = 17
    # So the threshold's worth of new clients are taken again, and the one after
    # them is asked.
    if failed == 0:
        _ = _quiet(sock, back, from_)  # what the turn sent, if anything
        for n in range(next, next + RETRY_HALF_OPEN):
            _send(server, n, at)
        next += RETRY_HALF_OPEN
        if server.connection_count() != RETRY_HALF_OPEN or server.half_open != RETRY_HALF_OPEN:
            failed = 18
        elif not _quiet(sock, back, from_):
            failed = 19
    if failed == 0:
        _send(server, next, at)
        got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
        if server.connection_count() != RETRY_HALF_OPEN or not _is_retry(back, got, next):
            failed = 20
    _ = server^  # its connections go with it
    sock.close()
    _ = back^
    _ = from_^
    _ = peer^
    return failed


__async def _run(config: Int) -> Int:
    return _half_open_connections(config)


def test_an_endpoint_with_many_half_open_connections_asks_for_a_retry() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var rt = Runtime()
    assert_equal(rt.block_on(_run(Int(Pointer(to=config)))), 0)
    _ = config^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
