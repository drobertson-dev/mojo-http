# A QUIC endpoint (`mojo_http/quic/server.mojo`) and the connections it holds: a
# datagram that looks like a client's first Initial opens one, until
# `RETRY_HALF_OPEN` of the endpoint's connections are half open (their handshake
# not complete); while they are, a new client gets a Retry instead, whether or not
# `retry` is set, and only the Initial that brings its token back opens another.
# Connections whose handshake is complete don't count, however many. One whose
# handshake ends any other way (closed by either side, timed out) is counted for as
# long as the endpoint holds it, its closing or draining period included, and not
# after: an Initial that closes the connection it opens, which anyone can seal,
# opens no more connections than one that says nothing.
#
# The endpoint is given its datagrams directly (`_datagram`); what it sends goes to
# its own socket, where the test reads it. No client here completes a handshake: the
# test says of a connection that it has (`handshake_done`) and the endpoint finds it
# so at the connection's next datagram. A real client's handshakes, more than the
# threshold of them held at once, are tests/h3/h3_check.py's (`many_connections`).
#
# And the token a connection gives its client for the next one (NEW_TOKEN): it is
# made when the handshake is complete, and proves the address once. The first
# Initial that brings it opens a connection with its address validated and is not
# asked for a Retry, at the threshold either; any later one is an Initial without a
# token (asked for a Retry at the threshold; under it, a connection whose address is
# not validated), on whichever endpoint of the process it arrives, and so is a token
# that as many newer ones as the log holds have followed.

from std.testing import assert_equal, TestSuite

from mojo_http.net.udp import NO_DATAGRAM, PEER_SIZE, UdpSocket
from mojo_http.platform.socket import SockAddrIn6, parse_ipv4
from mojo_http.quic.conn import CID_LEN, IDLE_TIMEOUT_MS, STATE_CLOSING, STATE_DRAINING
from mojo_http.quic.protection import INITIAL_SECRET_LEN, PacketKeys, initial_secrets
from mojo_http.quic.server import RETRY_HALF_OPEN, ConnPtr, QuicServer
from mojo_http.quic.token import TOKEN_KEY_LEN, TokenLog
from mojo_http.runtime import Runtime
from mojo_http.tls.keys import TLS_AES_128_GCM_SHA256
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
    # are held, and counted while they are.
    if failed == 0:
        for n in range(_ESTABLISHED + 2, _ESTABLISHED + 5):
            ConnPtr(unsafe_from_address=server.conns[n])[].close(0x0A)
            _send(server, n, at)
        if server.connection_count() != _ESTABLISHED + RETRY_HALF_OPEN + 2 or server.half_open != RETRY_HALF_OPEN:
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


def _sealed_initial(n: Int, frames: List[UInt8]) raises -> List[UInt8]:
    """Client `n`'s first Initial as a client would send it: `frames`, padded to 1200
    bytes, sealed with the Initial keys of the Destination Connection ID it made up
    (which is all they come from: nothing here proves who sent it). Empty if it
    couldn't be sealed."""
    var dcid = _first_id(n)
    var secrets = List[UInt8](length=2 * INITIAL_SECRET_LEN, fill=0)
    if not initial_secrets(Int(dcid.unsafe_ptr()), len(dcid), Int(secrets.unsafe_ptr()), Int(secrets.unsafe_ptr()) + 32):
        return List[UInt8]()
    var keys = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secrets.unsafe_ptr()))
    var p = List[UInt8]()
    for b in [0xC0, 0, 0, 0, 1, len(dcid)]:  # Initial, v1, a one-byte packet number
        p.append(UInt8(b))
    for b in dcid:
        p.append(b)
    p.append(8)
    for i in range(8):
        p.append(UInt8((n >> (8 * i)) & 0xFF))
    p.append(0)  # no token
    var payload_len = _SIZE - (len(p) + 2 + 1) - 16
    var length = 1 + payload_len + 16
    p.append(UInt8(0x40 | (length >> 8)))
    p.append(UInt8(length & 0xFF))
    p.append(0)  # packet number 0
    var header_len = len(p)
    for b in frames:
        p.append(b)
    for _ in range(payload_len - len(frames) + 16):
        p.append(0)  # PADDING, and room for the tag
    if keys.seal(Int(p.unsafe_ptr()), header_len, 1, 0, payload_len) <= 0:
        p.clear()
    _ = secrets^
    _ = dcid^
    return p^


comptime _CLOSERS = 3 * RETRY_HALF_OPEN


@no_inline
def _closed_before_the_handshake(config: Int) -> Int:
    """0, or the step that failed."""
    var sock: UdpSocket
    try:
        sock = UdpSocket.bind("127.0.0.1", 0)
    except:
        return 1
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    Pointer[SockAddrIn6, MutUntrackedOrigin](unsafe_from_address=Int(peer.unsafe_ptr()))[] = SockAddrIn6.ipv4(
        UInt32(parse_ipv4("127.0.0.1")), sock.local_port()
    )
    var at = Int(peer.unsafe_ptr())
    var server = QuicServer(sock, config, _no_app)
    var back = List[UInt8](length=2048, fill=0)
    var from_ = List[UInt8](length=PEER_SIZE, fill=0)
    var failed = 0
    # Clients whose one datagram is an Initial with a CONNECTION_CLOSE in it. Each
    # opens a connection, which reads the close and drains: nothing is sent, and it
    # is held for its draining period. Every third one sends a frame an Initial may
    # not carry instead, so that it is the endpoint that closes.
    var close: List[UInt8] = [UInt8(0x1C), UInt8(0), UInt8(0), UInt8(0)]
    var refused: List[UInt8] = [UInt8(0x1D), UInt8(0), UInt8(0)]
    var retries = 0
    for n in range(_CLOSERS):
        var d = List[UInt8]()
        try:
            d = _sealed_initial(n, refused if n % 3 == 2 else close)
        except:
            pass
        if len(d) != _SIZE:
            failed = 2
            break
        server._datagram(Int(d.unsafe_ptr()), len(d), at, _T0)
        _ = d^
        var got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
        if _is_retry(back, got, n):
            retries += 1
    # The packets were read: the connections they opened are draining, or closing.
    if failed == 0 and server.connection_count() < 3:
        failed = 3
    if failed == 0:
        for k in range(3):
            var want = STATE_CLOSING if k == 2 else STATE_DRAINING
            if ConnPtr(unsafe_from_address=server.conns[k])[].state != want:
                failed = 4
    # They are counted while they are held: the threshold's worth of connections
    # and no more, and a Retry for every client after those.
    if failed == 0:
        if server.connection_count() != RETRY_HALF_OPEN:
            failed = 5
        elif server.half_open != RETRY_HALF_OPEN:
            failed = 6
        elif retries != _CLOSERS - RETRY_HALF_OPEN:
            failed = 7
    # So is a client that says nothing wrong, while they are held.
    if failed == 0:
        _send(server, _CLOSERS, at)
        var got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
        if server.connection_count() != RETRY_HALF_OPEN or not _is_retry(back, got, _CLOSERS):
            failed = 8
    # Their periods over, a turn of the endpoint lets go of them, and of the count:
    # nothing but their removal takes these out of it.
    if failed == 0:
        for k in range(server.connection_count()):
            ConnPtr(unsafe_from_address=server.conns[k])[].on_timer(_T0 + (IDLE_TIMEOUT_MS + 1000) * 1_000_000)
        _ = server.step()
        if server.connection_count() != 0:
            failed = 9
        elif server.half_open != 0:
            failed = 10
    # And the next client is taken without a Retry.
    if failed == 0:
        while not _quiet(sock, back, from_):
            pass  # what the turn sent
        _send(server, _CLOSERS + 1, at)
        if server.connection_count() != 1 or server.half_open != 1:
            failed = 11
        elif not _quiet(sock, back, from_):
            failed = 12
    _ = server^
    sock.close()
    _ = back^
    _ = from_^
    _ = peer^
    return failed


__async def _run_closed(config: Int) -> Int:
    return _closed_before_the_handshake(config)


def test_a_connection_closed_before_its_handshake_is_counted_while_held() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var rt = Runtime()
    assert_equal(rt.block_on(_run_closed(Int(Pointer(to=config)))), 0)
    _ = config^


def _token_of(mut server: QuicServer, n: Int, at: Int) -> List[UInt8]:
    """Client `n` opens a connection and completes its handshake: the token it is
    given for its next one."""
    _send(server, n, at)
    var c = ConnPtr(unsafe_from_address=server.conns[server.connection_count() - 1])
    c[].handshake_done = True
    _send(server, n, at)
    return c[].new_token.copy()


def _present(mut server: QuicServer, n: Int, token: List[UInt8], at: Int):
    """Client `n`'s first Initial, with `token`."""
    var d = _initial(n, _first_id(n), token)
    server._datagram(Int(d.unsafe_ptr()), len(d), at, _T0)
    _ = d^


def _last_validated(server: QuicServer) -> Bool:
    return ConnPtr(unsafe_from_address=server.conns[server.connection_count() - 1])[].validated


comptime _REPLAYS = 5000


@no_inline
def _tokens_once(config: Int) -> Int:
    """0, or the step that failed."""
    var sock: UdpSocket
    var sock2: UdpSocket
    try:
        sock = UdpSocket.bind("127.0.0.1", 0)
        sock2 = UdpSocket.bind("127.0.0.1", 0)
    except:
        return 1
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    Pointer[SockAddrIn6, MutUntrackedOrigin](unsafe_from_address=Int(peer.unsafe_ptr()))[] = SockAddrIn6.ipv4(
        UInt32(parse_ipv4("127.0.0.1")), sock.local_port()
    )
    var at = Int(peer.unsafe_ptr())
    # Two endpoints of one process (two workers'): one key, one log, of 64 tokens here.
    var key = List[UInt8](length=TOKEN_KEY_LEN, fill=0x5C)
    var log = TokenLog(64)
    var server = QuicServer(sock, config, _no_app, token_key=Int(key.unsafe_ptr()), token_log=Int(Pointer(to=log)))
    var other = QuicServer(sock2, config, _no_app, token_key=Int(key.unsafe_ptr()), worker=1, token_log=Int(Pointer(to=log)))
    var back = List[UInt8](length=2048, fill=0)
    var from_ = List[UInt8](length=PEER_SIZE, fill=0)
    var failed = 0
    var next = 0
    # A connection has no token before its handshake is complete, and one after.
    _send(server, next, at)
    if len(ConnPtr(unsafe_from_address=server.conns[0])[].new_token) != 0 or _last_validated(server):
        failed = 2
    var first = _token_of(server, next + 1, at)
    next += 2
    if failed == 0 and (len(first) == 0 or len(first) >= 64 or Int(first[0]) != 1 or server.half_open != 1):
        failed = 3
    # Presented once: a connection, its address validated.
    if failed == 0:
        _present(server, next, first, at)
        next += 1
        if server.connection_count() != 3 or not _last_validated(server):
            failed = 4
    # Presented again, by as many clients as like: each is a client without a token.
    # Under the threshold that is a connection whose address is not validated.
    if failed == 0:
        for _ in range(3):
            _present(server, next, first, at)
            next += 1
            if _last_validated(server):
                failed = 5
        if server.connection_count() != 6 or server.half_open != 5:
            failed = 5
    if failed == 0 and not _quiet(sock, back, from_):
        failed = 6
    # At the threshold it is a Retry and no connection: the one token opens no more
    # than Initials without a token would, however often it comes.
    var second = List[UInt8]()
    var third = List[UInt8]()
    var held = 0
    if failed == 0:
        second = _token_of(server, next, at)  # for later; their connections aren't half open
        third = _token_of(server, next + 1, at)
        next += 2
        for n in range(next, next + RETRY_HALF_OPEN - 5):
            _send(server, n, at)
        next += RETRY_HALF_OPEN - 5
        held = server.connection_count()
        if held != RETRY_HALF_OPEN + 3 or server.half_open != RETRY_HALF_OPEN:
            failed = 7
        elif not _quiet(sock, back, from_):
            failed = 8
    var retries = 0
    if failed == 0:
        for n in range(next, next + _REPLAYS):
            _present(server, n, first, at)
            var got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
            if _is_retry(back, got, n):
                retries += 1
        next += _REPLAYS
        if server.connection_count() != held:
            failed = 9
        elif retries != _REPLAYS:
            failed = 10
    # A token not yet presented is still taken there, without a Retry: once.
    if failed == 0:
        _present(server, next, second, at)
        next += 1
        if server.connection_count() != held + 1 or not _last_validated(server):
            failed = 11
        elif not _quiet(sock, back, from_):
            failed = 12
    if failed == 0:
        _present(server, next, second, at)
        var got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
        if server.connection_count() != held + 1 or not _is_retry(back, got, next):
            failed = 13
        next += 1
    # The process's other endpoint: a token of this one's is taken there, and then
    # by neither; and the other way round.
    if failed == 0:
        _present(other, next + 1, third, at)
        if other.connection_count() != 1 or not _last_validated(other):
            failed = 14
        _present(other, next + 2, third, at)
        if other.connection_count() != 2 or _last_validated(other):
            failed = 15
        _present(server, next + 3, third, at)
        var got = sock.recv_from(Int(back.unsafe_ptr()), len(back), Int(from_.unsafe_ptr()))
        if server.connection_count() != held + 1 or not _is_retry(back, got, next + 3):
            failed = 16
        next += 4
    if failed == 0:
        var fourth = _token_of(other, next, at)
        _present(server, next + 1, fourth, at)
        if server.connection_count() != held + 2 or not _last_validated(server):
            failed = 17
        _present(other, next + 2, fourth, at)
        if other.connection_count() != 4 or _last_validated(other):
            failed = 18
        next += 3
    # The log holds 64: a token that 64 newer ones have followed is not taken,
    # though it was never presented, and the newest is.
    if failed == 0:
        var old = _token_of(other, next, at)
        next += 1
        var newest = List[UInt8]()
        for _ in range(64):
            newest = _token_of(other, next, at)
            next += 1
        var there = other.connection_count()
        _present(other, next, old, at)
        if other.connection_count() != there + 1 or _last_validated(other):
            failed = 19
        _present(other, next + 1, newest, at)
        if other.connection_count() != there + 2 or not _last_validated(other):
            failed = 20
        next += 2
        if log.size() != 64:
            failed = 21
    _ = server^
    _ = other^
    sock.close()
    sock2.close()
    _ = back^
    _ = from_^
    _ = peer^
    _ = key^
    return failed


__async def _run_tokens(config: Int) -> Int:
    return _tokens_once(config)


def test_a_new_token_token_proves_an_address_once() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var rt = Runtime()
    assert_equal(rt.block_on(_run_tokens(Int(Pointer(to=config)))), 0)
    _ = config^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
