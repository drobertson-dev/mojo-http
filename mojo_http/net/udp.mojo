"""UDP sockets on a worker's executor, for QUIC.

A `UdpSocket` is registered with the running executor's poller like a TCP
stream (an `IoSource`, edge-triggered readiness). Datagrams are read and
sent without waiting (`recv_from`, `send_to`); the one awaitable is
`wait`, which suspends the task until a datagram may be there or a
deadline passes, so one task can drive many QUIC connections and their
timers from one socket.

    var sock = UdpSocket.bind("0.0.0.0", 4433, reuse_port=True)
    while True:
        var n = sock.recv_from(buf, room, peer)    # >= 0, or NO_DATAGRAM
        ...
        if n == NO_DATAGRAM:
            _ = __await sock.wait(next_timer_ns)    # 0 or ERR_TIMED_OUT

Buffers and peer addresses are passed as addresses (a peer's is a
`SockAddrIn6`'s, PEER_SIZE bytes), so a task keeps only Ints across its
waits (docs/ASYNC-ENVELOPE.md).

A send the kernel can't take now (its buffer full) is dropped and
reported (`SEND_DROPPED`): QUIC's loss recovery resends what mattered.
"""

from std.ffi import c_int, external_call
from std.sys.info import CompilationTarget

from mojo_http.platform.socket import (
    AF_INET,
    AF_INET6,
    EAGAIN,
    EINTR,
    IPPROTO_IPV6,
    IPV6_V6ONLY,
    SO_RCVBUF,
    SO_REUSEADDR,
    SO_REUSEPORT,
    SO_SNDBUF,
    SOL_SOCKET,
    SockAddrIn,
    SockAddrIn6,
    Ipv6,
    errno,
    parse_ipv4,
    parse_ipv6,
    set_nonblocking,
    sys_bind,
    sys_bind6,
    sys_close,
    sys_getsockname,
    sys_recvfrom,
    sys_sendto,
    sys_setsockopt_int,
    sys_udp_socket,
)
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import ExecPtr, current_executor, exec_at
from mojo_http.runtime.io import ERR_CLOSED, IO_PENDING, errno_code, src_at
from mojo_http.runtime.io_wait import io_begin_wait, io_slot, io_wake_check

comptime NO_DATAGRAM = -1
"""`recv_from`: none waiting (wait, then try again)."""
comptime SEND_DROPPED = -2
"""`send_to`: the kernel's send buffer is full; the datagram was dropped."""
comptime PEER_SIZE = 32
"""Room for a peer's address (`SockAddrIn6`, either family)."""
comptime GSO_UNSUPPORTED = -3
"""`send_segments`: the kernel won't segment (no UDP GSO): send one by one."""
comptime GSO_MAX = 64
"""Datagrams one `send_segments` may carry (Linux's UDP_MAX_SEGMENTS)."""
comptime _SENDMSG_WORDS = 15
"""`_sendmsg`'s struct msghdr (7 words), struct iovec (2) and two cmsghdrs (3 each)."""
comptime CONTROL_SIZE = 64
"""Room for one datagram's ancillary data in a `recv_batch`."""
comptime ECT0 = 2
"""ECN's ECT(0) codepoint, in the IP header's two low traffic class bits."""
comptime _IP_TOS = 1
comptime _IP_RECVTOS = 13
comptime _IPV6_RECVTCLASS = 66
comptime _IPV6_TCLASS = 67
comptime _IPPROTO_IP = 0
comptime _IPPROTO_IPV6 = 41
comptime MMSG_SIZE = 64
"""Bytes of a `struct mmsghdr` (Linux, 64-bit)."""
comptime IOV_SIZE = 16
comptime _SOL_UDP = 17
comptime _SO_ATTACH_REUSEPORT_CBPF = 51
comptime _UDP_SEGMENT = 103
comptime _EIO = 5
comptime _EINVAL = 22
comptime SOCKET_BUFFER = 4 * 1024 * 1024
"""Receive and send buffer sizes asked for: a burst of datagrams waits in
the kernel rather than being dropped (the kernel may cap it)."""


@no_inline
def udp_bound_fd(host: StringSpan, port: Int, reuse_port: Bool = False) raises -> Int:
    """A nonblocking datagram socket on `host:port`, not yet on any executor
    (`UdpSocket.adopt`). Its place in a SO_REUSEPORT group is the order of these
    calls (`route_by_connection_id`)."""
    var v6 = Ipv6(0, 0)
    var bare = host
    if host.byte_length() >= 2 and host.startswith("[") and host.endswith("]"):
        bare = host[byte = 1 : host.byte_length() - 1]
    var six = parse_ipv6(bare, v6)
    var ip = -1 if six else parse_ipv4(host)
    if not six and ip < 0:
        raise Error("invalid IP address: ", host)
    var fd = sys_udp_socket(AF_INET6 if six else AF_INET)
    if fd < 0:
        raise Error("socket(SOCK_DGRAM) failed: errno ", errno())
    _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_REUSEADDR, 1)
    if reuse_port:
        _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_REUSEPORT, 1)
    if six:
        _ = sys_setsockopt_int(fd, IPPROTO_IPV6, IPV6_V6ONLY, 0)
    _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_RCVBUF, SOCKET_BUFFER)
    _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_SNDBUF, SOCKET_BUFFER)
    _dont_fragment(fd, six)
    var bound = sys_bind6(fd, SockAddrIn6.ipv6(v6, port)) if six else sys_bind(fd, SockAddrIn.ipv4(UInt32(ip), port))
    if bound != 0:
        var e = errno()
        _ = sys_close(fd)
        raise Error("bind(", host, ":", port, ") failed: errno ", e)
    if not set_nonblocking(fd):
        _ = sys_close(fd)
        raise Error("fcntl(O_NONBLOCK) failed")
    return Int(fd)


@always_inline
def _bpf(code: Int, jump_true: Int, jump_false: Int, k: Int) -> UInt64:
    """One classic BPF instruction, `struct sock_filter` as a little-endian word."""
    return UInt64(code | (jump_true << 16) | (jump_false << 24) | (k << 32))


def report_ecn(fd: Int):
    """Have `recv_batch` say how each datagram was marked for ECN (Linux; best effort:
    a socket that refuses reads as if nothing were marked)."""
    comptime if CompilationTarget.is_linux():
        _ = sys_setsockopt_int(c_int(fd), c_int(_IPPROTO_IP), c_int(_IP_RECVTOS), 1)
        _ = sys_setsockopt_int(c_int(fd), c_int(_IPPROTO_IPV6), c_int(_IPV6_RECVTCLASS), 1)


def route_by_connection_id(fd: Int) -> Bool:
    """Have the kernel give each QUIC packet to the SO_REUSEPORT socket its
    connection ID names: the first two bytes of a server's IDs say its place in the
    group (`fd` is any socket of it, all bound). Hashing the addresses alone would
    send a client whose address changed to another worker, which wouldn't know the
    connection. A client's first Initial and 0-RTT packets carry an ID the client chose,
    and go by the hash as before (an index no socket has means that). False where
    it can't be done: Linux only."""
    comptime if CompilationTarget.is_linux():
        var program = List[UInt64](capacity=9)
        program.append(_bpf(0x30, 0, 0, 0))  # ldb [0]: the first byte
        program.append(_bpf(0x45, 2, 0, 0x80))  # jset 0x80: a long header, 2 on
        program.append(_bpf(0x28, 0, 0, 1))  # ldh [1]: a short header's ID comes next
        program.append(_bpf(0x16, 0, 0, 0))  # ret a
        program.append(_bpf(0x54, 0, 0, 0x30))  # and 0x30: the long header's type
        program.append(_bpf(0x15, 0, 2, 0x20))  # jeq Handshake, else 2 on
        program.append(_bpf(0x28, 0, 0, 6))  # ldh [6]: the first byte, version, length, ID
        program.append(_bpf(0x16, 0, 0, 0))  # ret a
        program.append(_bpf(0x06, 0, 0, 0xFFFFFFFF))  # ret: no socket has it, so the hash
        var fprog = List[Int](capacity=2)
        fprog.append(len(program))
        fprog.append(Int(program.unsafe_ptr()))
        var r = external_call["setsockopt", c_int](c_int(fd), SOL_SOCKET, c_int(_SO_ATTACH_REUSEPORT_CBPF), fprog.unsafe_ptr(), c_int(16))
        _ = program^  # alive through the call (rule 8)
        _ = fprog^
        return r == 0
    else:
        return False


@fieldwise_init
struct UdpSocket(TrivialRegisterPassable):
    var src: Int
    var gen: Int

    @staticmethod
    @no_inline
    def bind(host: StringSpan, port: Int, reuse_port: Bool = False) raises -> UdpSocket:
        """A datagram socket on `host:port` (IPv4, or IPv6 for an IPv6
        literal, `::` taking both families; port 0 = any), registered on the
        running executor. With `reuse_port`, each worker binds its own and
        the kernel spreads the peers between them (on Linux)."""
        return UdpSocket.bind_on(current_executor(), host, port, reuse_port)

    @staticmethod
    @no_inline
    def bind_on(ex: ExecPtr, host: StringSpan, port: Int, reuse_port: Bool = False) raises -> UdpSocket:
        return UdpSocket.adopt(ex, udp_bound_fd(host, port, reuse_port))

    @staticmethod
    @no_inline
    def adopt(ex: ExecPtr, fd: Int) raises -> UdpSocket:
        """A socket `udp_bound_fd` made, registered on `ex`."""
        return UdpSocket._register(ex, fd, borrowed=False)

    @staticmethod
    def _register(ex: ExecPtr, fd: Int, borrowed: Bool) raises -> UdpSocket:
        """Register `fd` on `ex`. An owner lending a socket must keep it
        open through deregistration and close it even if registration fails."""
        var src = ex[].io.open(fd, Int(ex), want_write=False, borrowed=borrowed)
        if src == 0:
            if not borrowed:
                _ = sys_close(c_int(fd))
            raise Error("poller registration failed")
        return UdpSocket(src, src_at(src)[].gen)

    def local_port(self) -> Int:
        return sys_getsockname(Int32(src_at(self.src)[].fd)).port()

    def recv_from(self, buf: Int, room: Int, peer: Int) -> Int:
        """The next datagram into `buf` (cut to `room` bytes), its sender's
        address at `peer`: its length, NO_DATAGRAM, or an error code
        (< 0)."""
        var s = src_at(self.src)
        if s[].gen != self.gen or not s[].open:
            return ERR_CLOSED
        while True:
            var n = sys_recvfrom(Int32(s[].fd), buf, room, peer)
            if n >= 0:
                return n
            var e = errno()
            if e == EAGAIN:
                s[].readable = False
                return NO_DATAGRAM
            if e != EINTR:
                return errno_code(e)

    def send_marked(self, data: Int, n: Int, peer: Int) -> Int:
        """`send_to`, marked ECT(0): `n`, SEND_DROPPED, or an error code (< 0). Off Linux,
        unmarked."""
        comptime if not CompilationTarget.is_linux():
            return self.send_to(data, n, peer)
        var r = self._sendmsg(data, n, 0, True, peer)
        return r if r != GSO_UNSUPPORTED else self.send_to(data, n, peer)

    def send_to(self, data: Int, n: Int, peer: Int) -> Int:
        """Send one datagram: `n`, SEND_DROPPED, or an error code (< 0)."""
        var s = src_at(self.src)
        if s[].gen != self.gen or not s[].open:
            return ERR_CLOSED
        while True:
            var sent = sys_sendto(Int32(s[].fd), data, n, peer)
            if sent >= 0:
                return sent
            var e = errno()
            if e == EAGAIN:
                return SEND_DROPPED
            if e != EINTR:
                return errno_code(e)

    def send_segments(self, data: Int, total: Int, segment: Int, peer: Int, marked: Bool = False) -> Int:
        """Send the `total` bytes at `data` as datagrams of `segment` bytes
        (the last may be shorter), to one peer, in one `sendmsg` with
        UDP_SEGMENT (Linux's GSO), ECT(0) if `marked`: the bytes sent, SEND_DROPPED,
        GSO_UNSUPPORTED (send them one by one), or an error code. Elsewhere
        always GSO_UNSUPPORTED."""
        comptime if not CompilationTarget.is_linux():
            return GSO_UNSUPPORTED
        return self._sendmsg(data, total, segment, marked, peer)

    def _sendmsg(self, data: Int, total: Int, segment: Int, marked: Bool, peer: Int) -> Int:
        """`sendmsg` with whichever of UDP_SEGMENT (`segment` not 0) and an ECN mark
        apply, each a cmsghdr of three words."""
        var s = src_at(self.src)
        if s[].gen != self.gen or not s[].open:
            return ERR_CLOSED
        # struct msghdr, struct iovec, then the cmsghdrs.
        var room = Array[Int, _SENDMSG_WORDS](fill=0)
        var scratch = Int(room.unsafe_ptr())
        var hdr = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=scratch)
        var iov = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=scratch + 7 * 8)
        var cmsg = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=scratch + 9 * 8)
        var sa = Pointer[SockAddrIn6, ImmUntrackedOrigin](unsafe_from_address=peer)
        var family = sa[].family()
        iov[unsafe_offset=0] = data
        iov[unsafe_offset=1] = total
        var words = 0
        if segment != 0:
            cmsg[unsafe_offset=0] = 18  # CMSG_LEN(2)
            cmsg[unsafe_offset=1] = _SOL_UDP | (_UDP_SEGMENT << 32)
            cmsg[unsafe_offset=2] = segment
            words = 3
        if marked:
            # An IPv4-mapped address goes out as IPv4, under IPv4's option.
            var six = family == Int(AF_INET6) and sa[].address().mapped_ipv4() < 0
            cmsg[unsafe_offset=words] = 20  # CMSG_LEN(4)
            cmsg[unsafe_offset=words + 1] = (_IPPROTO_IPV6 | (_IPV6_TCLASS << 32)) if six else (_IPPROTO_IP | (_IP_TOS << 32))
            cmsg[unsafe_offset=words + 2] = ECT0
            words += 3
        hdr[unsafe_offset=0] = peer
        hdr[unsafe_offset=1] = 28 if family == Int(AF_INET6) else 16
        hdr[unsafe_offset=2] = Int(iov)
        hdr[unsafe_offset=3] = 1
        hdr[unsafe_offset=4] = Int(cmsg)
        hdr[unsafe_offset=5] = words * 8  # CMSG_SPACE of each is three words
        hdr[unsafe_offset=6] = 0  # the flags
        var r: Int
        while True:
            var n = external_call["sendmsg", Int](c_int(s[].fd), scratch, c_int(0))
            if n >= 0:
                r = n
                break
            var e = errno()
            if e == EINTR:
                continue
            if e == EAGAIN:
                r = SEND_DROPPED
            elif e == _EIO or e == _EINVAL:
                r = GSO_UNSUPPORTED
            else:
                r = errno_code(e)
            break
        _ = room^
        return r

    def recv_batch(self, hdrs: Int, iovs: Int, bufs: Int, slot: Int, peers: Int, count: Int, controls: Int = 0) -> Int:
        """Up to `count` datagrams in one `recvmmsg` (Linux): datagram i into
        `bufs + i * slot` (cut to `slot`), its sender at `peers + i *
        PEER_SIZE`, its length at `batch_length(hdrs, i)`; `hdrs` and `iovs`
        are scratch for `count` mmsghdrs and iovecs, `controls` (if not 0)
        for CONTROL_SIZE bytes each, for `batch_ecn`. How many came,
        NO_DATAGRAM, or an error code. Elsewhere: one, by `recv_from`."""
        comptime if not CompilationTarget.is_linux():
            var n = self.recv_from(bufs, slot, peers)
            if n >= 0:
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=hdrs + 56)[] = UInt32(n)
                return 1
            return n
        var s = src_at(self.src)
        if s[].gen != self.gen or not s[].open:
            return ERR_CLOSED
        for i in range(count):
            var iv = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=iovs + i * IOV_SIZE)
            iv[] = bufs + i * slot
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=iovs + i * IOV_SIZE + 8)[] = slot
            var h = hdrs + i * MMSG_SIZE
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=h)[] = peers + i * PEER_SIZE
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=h + 8)[] = 28
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=h + 16)[] = iovs + i * IOV_SIZE
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=h + 24)[] = 1
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=h + 32)[] = controls + i * CONTROL_SIZE if controls != 0 else 0
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=h + 40)[] = CONTROL_SIZE if controls != 0 else 0
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=h + 48)[] = 0
            Pointer[Int, MutUntrackedOrigin](unsafe_from_address=h + 56)[] = 0
        while True:
            var n = external_call["recvmmsg", c_int](c_int(s[].fd), hdrs, c_int(count), c_int(0), 0)
            if n > 0:
                return Int(n)
            if n == 0:
                return NO_DATAGRAM
            var e = errno()
            if e == EAGAIN:
                s[].readable = False
                return NO_DATAGRAM
            if e != EINTR:
                return errno_code(e)

    def wait(self, deadline_ns: Int) -> UdpWait:
        """Awaitable: 0 once a datagram may be waiting (or straight away if
        the last `recv_from` didn't drain the socket), ERR_TIMED_OUT at
        `deadline_ns` (-1: none), or ERR_CANCELLED."""
        return UdpWait(self.src, self.gen, deadline_ns)

    def close(self):
        """Close the socket, or just deregister it if borrowed. A task
        waiting on it wakes with ERR_CLOSED."""
        var s = src_at(self.src)
        if s[].gen != self.gen or not s[].open:
            return
        var ex = exec_at(s[].executor)
        var woken = ex[].io.close(self.src)
        for tok in woken:
            _ = ex[].wake(tok, 1)


@no_inline
def _wait_step(src: Int, gen: Int, deadline: Int, resumed: Bool) -> Int:
    var s = src_at(src)
    if s[].gen != gen or not s[].open:
        return ERR_CLOSED
    if resumed:
        var w = io_wake_check(s[].executor)
        if w != 0:
            return w
        return 0
    if s[].readable:
        return 0
    return io_begin_wait[False](src, deadline)


struct UdpWait:
    var src: Int
    var gen: Int
    var deadline: Int

    def __init__(out self, src: Int, gen: Int, deadline: Int):
        self.src = src
        self.gen = gen
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Int:
        var code = _wait_step(self.src, self.gen, self.deadline, False)
        while code == IO_PENDING:  # as every awaitable here: a loop, not an `if`
            suspend_into(io_slot(src_at(self.src)[].executor))
            code = _wait_step(self.src, self.gen, self.deadline, True)
        return code


@always_inline
def _dont_fragment(fd: c_int, six: Bool):
    """Don't Fragment on what the socket sends (IPv4 and, on a dual-stack
    socket, IPv6 too): a datagram too big for the path is dropped, not cut
    up, as QUIC's path MTU probes need (RFC 9000 14). Linux's
    IP_PMTUDISC_PROBE also leaves its own path MTU estimate out of it (the
    connection keeps its own); one larger than the interface's fails at
    once. Best effort: a socket that refuses goes on as it was."""
    comptime if CompilationTarget.is_linux():
        _ = sys_setsockopt_int(fd, c_int(0), c_int(10), 3)  # IPPROTO_IP, IP_MTU_DISCOVER, IP_PMTUDISC_PROBE
        if six:
            _ = sys_setsockopt_int(fd, IPPROTO_IPV6, c_int(23), 3)  # IPV6_MTU_DISCOVER, IPV6_PMTUDISC_PROBE
    else:
        if six:
            _ = sys_setsockopt_int(fd, IPPROTO_IPV6, c_int(62), 1)  # IPV6_DONTFRAG
        _ = sys_setsockopt_int(fd, c_int(0), c_int(28), 1)  # IPPROTO_IP, IP_DONTFRAG


def batch_ecn(hdrs: Int, i: Int) -> Int:
    """How datagram `i` of a `recv_batch` was marked: its IP header's ECN bits, 0 if
    it says nothing (`report_ecn`)."""
    var h = hdrs + i * MMSG_SIZE
    var at = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=h + 32)[]
    var left = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=h + 40)[]
    while at != 0 and left >= 16:
        var length = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=at)[]
        if length < 16 or length > left:
            return 0
        var level = Int(Pointer[Int32, ImmUntrackedOrigin](unsafe_from_address=at + 8)[])
        var kind = Int(Pointer[Int32, ImmUntrackedOrigin](unsafe_from_address=at + 12)[])
        if (level == _IPPROTO_IP and kind == _IP_TOS) or (level == _IPPROTO_IPV6 and kind == _IPV6_TCLASS):
            return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=at + 16)[]) & 3
        var step = (length + 7) & ~7
        at += step
        left -= step
    return 0


def batch_length(hdrs: Int, i: Int) -> Int:
    """The length of datagram `i` of a `recv_batch` (msg_len)."""
    return Int(Pointer[UInt32, ImmUntrackedOrigin](unsafe_from_address=hdrs + i * MMSG_SIZE + 56)[])
