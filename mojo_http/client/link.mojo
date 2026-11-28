"""A client's connection to a server, below its protocol: the name looked up,
each address tried in turn, the TCP stream, a TLS session over it, and the
bytes each way.

Redis, PostgreSQL, the reverse proxy's upstreams and the HTTP/2 client each
keep a pool of connections on every worker, and each had its own copy of
this, word for word in most places (a fix to one, such as asking a TLS
session for its room before its room's length, had to be made in four). Now
each embeds a `Link` in its connection record and calls these functions,
which return what happened and never call back: the protocol decides what a
failure means for what it has queued, and says it in its own words.

Everything here is synchronous and works on a `LinkPtr` into the record
(the async envelope: the drivers' frames hold Ints; a `mut` struct passed by
value is copied field by field on this compiler).
"""

from std.memory import unsafe_memmove

from mojo_http.client.dns import lookup_count, lookup_failed, lookup_ip, lookup_notice, lookup_v6, release_lookup, start_lookup
from mojo_http.net.tcp import Connect, ConnectResult, IPV6, TcpStream, connect_address
from mojo_http.platform.socket import EAGAIN, EINTR, Ipv6, errno, parse_ipv4, parse_ipv6, sys_recv, sys_send
from mojo_http.runtime.io import ERR_CANCELLED, ERR_TIMED_OUT, src_at
from mojo_http.runtime.task import WaitToken
from mojo_http.tls.client import (
    tls_client_free,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_sent_part,
)

comptime LINK_ROOM = 65536
"""What a link's input buffer starts at, and keeps a quarter of free."""

# What the functions below return when they don't give a count.
comptime LINK_OK = 0
comptime LINK_EOF = -1
"""The server closed the connection."""
comptime LINK_ERROR = -2
"""A system call failed: `Link.errno` says how."""
comptime LINK_TLS = -3
"""The TLS session failed (`tls_why(link.tls)`); `Link.was_open` says
whether its handshake had finished."""
comptime LINK_CANCELLED = -4
"""The worker is stopping."""
comptime LINK_LATE = -5
"""The connection's deadline passed (the lookup, or the connect)."""
comptime LINK_NO_NAME = -6
"""The host's name didn't resolve."""
comptime LINK_NEXT = -7
"""That address refused; there is another to try."""
comptime LINK_REFUSED = -8
"""Every address refused: `Link.errno` is the last one's error."""


struct Link(Movable):
    """The transport of one client connection (module docs)."""

    var lookup: Int
    """A name lookup under way (`start_lookup`), or 0."""
    var ips: List[Int]
    var v6s: List[Ipv6]
    """The addresses the lookup gave (or the literal one), in order."""
    var next_addr: Int
    """The next of them to try."""
    var stream: TcpStream
    var tls: Int
    """The TLS session over the stream, or 0."""
    var inbuf: List[UInt8]
    var in_start: Int
    var in_end: Int
    """What has arrived and isn't taken yet: `inbuf[in_start:in_end]` (what a
    TLS session's records carried, decrypted)."""
    var errno: Int
    """The error of the last call that returned LINK_ERROR or LINK_REFUSED."""
    var was_open: Bool
    """For LINK_TLS: whether the handshake had finished."""
    var opened: Bool
    """Set by `link_recv` when that call finished the TLS handshake; the
    protocol clears it once it has looked (ALPN, a readiness flag)."""

    def __init__(out self):
        self.lookup = 0
        self.ips = List[Int]()
        self.v6s = List[Ipv6]()
        self.next_addr = 0
        self.stream = TcpStream(0, 0)
        self.tls = 0
        self.inbuf = List[UInt8]()
        self.in_start = 0
        self.in_end = 0
        self.errno = 0
        self.was_open = False
        self.opened = False


comptime LinkPtr = Pointer[Link, MutUntrackedOrigin]


# ------------------------------------------------------- lookup and connect


def link_begin(l: LinkPtr, host: StringSpan) -> Bool:
    """Where to connect: an IPv4 or IPv6 literal is the one address; a name
    starts a lookup (True: the driver waits for `link_lookup_notice`, then
    calls `link_looked`)."""
    var v6 = Ipv6(0, 0)
    if parse_ipv6(host, v6):
        l[].ips.append(IPV6)
        l[].v6s.append(v6)
        return False
    var v4 = parse_ipv4(host)
    if v4 >= 0:
        l[].ips.append(v4)
        l[].v6s.append(v6)
        return False
    l[].lookup = start_lookup(host)
    return True


@always_inline
def link_lookup_notice(l: LinkPtr) -> Int:
    """The notice the driver waits on while the name is looked up (0 if
    there's no lookup)."""
    return lookup_notice(l[].lookup) if l[].lookup != 0 else 0


def link_looked(l: LinkPtr, status: Int) -> Int:
    """The lookup's wait ended with `status` (0: it finished; 1: the worker
    is stopping; else its deadline): LINK_OK with the addresses taken, or
    LINK_CANCELLED, LINK_NO_NAME, LINK_LATE. The lookup is let go either
    way."""
    var lk = l[].lookup
    l[].lookup = 0
    if status == 0 and lookup_failed(lk) == 0:
        for i in range(lookup_count(lk)):
            l[].ips.append(lookup_ip(lk, i))
            l[].v6s.append(lookup_v6(lk, i))
        release_lookup(lk)
        return LINK_OK
    release_lookup(lk)
    if status == 1:
        return LINK_CANCELLED
    if status == 0:
        return LINK_NO_NAME
    return LINK_LATE


def address_is_local(ip: Int, v6: Ipv6) -> Bool:
    """Whether an address (as `Link` holds them: `ip` an IPv4 address in
    host order, or IPV6 and `v6`) is this machine's own: 127.0.0.0/8, ::1,
    or the first as an IPv4-mapped address. Nobody on a network is between
    a client and a server there."""
    if ip != IPV6:
        return (ip >> 24) == 127
    if v6.hi != 0:
        return False
    return v6.lo == 1 or ((v6.lo >> 32) == 0xFFFF and ((v6.lo >> 24) & 0xFF) == 127)


def link_is_local(l: LinkPtr) -> Bool:
    """Whether the address the link connected to, the last one tried, is
    this machine's own (`address_is_local`)."""
    var i = l[].next_addr - 1
    if i < 0 or i >= len(l[].ips):
        return False
    return address_is_local(l[].ips[i], l[].v6s[i])


@always_inline
def link_has_address(l: LinkPtr) -> Bool:
    """Whether an address is left to try."""
    return l[].next_addr < len(l[].ips)


def link_connect(l: LinkPtr, port: Int, deadline: Int) -> Connect:
    """The connect to the next address (`link_has_address` first)."""
    var i = l[].next_addr
    l[].next_addr += 1
    return connect_address(l[].ips[i], l[].v6s[i], port, deadline)


def link_connected(l: LinkPtr, result: ConnectResult) -> Int:
    """The connect ended: LINK_OK with the stream kept; or LINK_CANCELLED,
    LINK_LATE, LINK_NEXT (try `link_connect` again), LINK_REFUSED
    (`errno` set)."""
    if result.ok():
        l[].stream = result.stream
        return LINK_OK
    if result.err == ERR_CANCELLED:
        return LINK_CANCELLED
    if result.err == ERR_TIMED_OUT:
        return LINK_LATE
    if link_has_address(l):
        return LINK_NEXT
    l[].errno = result.err
    return LINK_REFUSED


def link_close(l: LinkPtr):
    """Let go of everything: the stream closed, the TLS session and a
    lookup under way freed. Safe to call twice."""
    if l[].stream.is_valid():
        l[].stream.close()
    if l[].tls != 0:
        tls_client_free(l[].tls)
        l[].tls = 0
    if l[].lookup != 0:
        release_lookup(l[].lookup)
        l[].lookup = 0


# ---------------------------------------------------------------- reading


def link_room(l: LinkPtr, reset_when_empty: Bool = True) -> Int:
    """Make room in the input buffer for a read, when less than a quarter of
    `LINK_ROOM` is free (`link_compact`). Returns how far the unread bytes
    moved, for offsets of the protocol's own into them. (`reset_when_empty`:
    an empty buffer starts again at 0, unless the protocol still points
    into it.)"""
    if reset_when_empty and l[].in_start == l[].in_end:
        l[].in_start = 0
        l[].in_end = 0
    if len(l[].inbuf) - l[].in_end >= LINK_ROOM // 4:
        return 0
    return link_compact(l)


def link_compact(l: LinkPtr) -> Int:
    """Move what's unread to the front of the input buffer, and grow it if a
    quarter of `LINK_ROOM` still isn't free: how far the bytes moved."""
    var shift = l[].in_start
    var live = l[].in_end - shift
    if shift > 0:
        if live > 0:
            unsafe_memmove(
                dest=l[].inbuf.unsafe_ptr(),
                src=l[].inbuf.unsafe_ptr().unsafe_offset(shift),
                count=live,
            )
        l[].in_start = 0
        l[].in_end = live
    if len(l[].inbuf) - live < LINK_ROOM // 4:
        l[].inbuf.resize(max(len(l[].inbuf) * 2, live + LINK_ROOM), 0)
    return shift


def link_recv(l: LinkPtr) -> Int:
    """Read what the socket has (`link_room` first): the bytes added to the
    input buffer (at least 1 for a TLS record that only moved the handshake
    on), 0 for nothing now, or LINK_EOF, LINK_ERROR, LINK_TLS. A TLS
    handshake finished by this read sets `opened`."""
    var s = src_at(l[].stream.src)
    if not s[].readable:
        return 0
    var n: Int
    if l[].tls != 0:
        # Records into the session; what they carry, into `inbuf`. (The room
        # first: making it is what says how much there is. Asked the other
        # way round, a full buffer read as no room, and a receive of
        # nothing as the server's close.)
        var tptr = tls_room(l[].tls)
        var troom = tls_room_len(l[].tls)
        n = sys_recv(Int32(s[].fd), tptr, troom)
        if n > 0:
            if n < troom and not s[].hup and not s[].err:
                s[].readable = False
            var before = l[].in_end
            var was_open = tls_open(l[].tls)
            if tls_received(l[].tls, n, l[].inbuf, l[].in_end) != 0:
                l[].was_open = was_open
                return LINK_TLS
            if not was_open and tls_open(l[].tls):
                l[].opened = True
            return max(l[].in_end - before, 1)
    else:
        var room = len(l[].inbuf) - l[].in_end
        n = sys_recv(Int32(s[].fd), Int(l[].inbuf.unsafe_ptr()) + l[].in_end, room)
        if n > 0:
            if n < room and not s[].hup and not s[].err:
                s[].readable = False
            l[].in_end += n
            return n
    if n == 0:
        return LINK_EOF
    var e = Int(errno())
    if e == EAGAIN:
        s[].readable = False
        return 0
    if e == EINTR:
        return 0
    l[].errno = e
    return LINK_ERROR


# ---------------------------------------------------------------- writing


def link_send(l: LinkPtr, base: Int, want: Int) -> Int:
    """Write the `want` bytes at `base` to the socket, as many as it takes
    now (no TLS: see `link_seal`): how many went, or LINK_ERROR."""
    var s = src_at(l[].stream.src)
    var sent = 0
    while sent < want and s[].writable:
        var n = sys_send(Int32(s[].fd), base + sent, want - sent)
        if n >= 0:
            if n < want - sent and not s[].hup and not s[].err:
                s[].writable = False
            sent += n
        else:
            var e = Int(errno())
            if e == EAGAIN:
                s[].writable = False
            elif e != EINTR:
                l[].errno = e
                return LINK_ERROR
    return sent


def link_seal(l: LinkPtr, base: Int, n: Int) -> Int:
    """Over TLS: the `n` bytes at `base` sealed into records, once the
    handshake has finished (`n` taken, or 0 if it hasn't, so the caller
    keeps them), or LINK_TLS."""
    if n == 0 or not tls_open(l[].tls):
        return 0
    if not tls_seal(l[].tls, base, n):
        l[].was_open = True
        return LINK_TLS
    return n


def link_send_records(l: LinkPtr) -> Int:
    """Over TLS: the session's records written, as many as the socket takes
    now: LINK_OK, or LINK_ERROR."""
    var s = src_at(l[].stream.src)
    while tls_out_len(l[].tls) > 0 and s[].writable:
        var want = tls_out_len(l[].tls)
        var n = sys_send(Int32(s[].fd), tls_out(l[].tls), want)
        if n >= 0:
            if n < want and not s[].hup and not s[].err:
                s[].writable = False
            tls_sent_part(l[].tls, n)
        else:
            var e = Int(errno())
            if e == EAGAIN:
                s[].writable = False
            elif e != EINTR:
                l[].errno = e
                return LINK_ERROR
    return LINK_OK


@always_inline
def link_records_pending(l: LinkPtr) -> Bool:
    """Over TLS: records not yet written."""
    return tls_out_len(l[].tls) > 0


# ---------------------------------------------------------------- waiting


@always_inline
def link_readable(l: LinkPtr) -> Bool:
    return src_at(l[].stream.src)[].readable


@always_inline
def link_writable(l: LinkPtr) -> Bool:
    return src_at(l[].stream.src)[].writable


def link_wait(l: LinkPtr, tok: WaitToken, writing: Bool):
    """Have the socket wake `tok` when it can be read (and written, with
    `writing`)."""
    var s = src_at(l[].stream.src)
    s[].set_reader(tok)
    if writing:
        s[].set_writer(tok)
