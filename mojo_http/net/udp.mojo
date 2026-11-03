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

from std.ffi import c_int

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
comptime SOCKET_BUFFER = 4 * 1024 * 1024
"""Receive and send buffer sizes asked for: a burst of datagrams waits in
the kernel rather than being dropped (the kernel may cap it)."""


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
        var bound = sys_bind6(fd, SockAddrIn6.ipv6(v6, port)) if six else sys_bind(fd, SockAddrIn.ipv4(UInt32(ip), port))
        if bound != 0:
            var e = errno()
            _ = sys_close(fd)
            raise Error("bind(", host, ":", port, ") failed: errno ", e)
        if not set_nonblocking(fd):
            _ = sys_close(fd)
            raise Error("fcntl(O_NONBLOCK) failed")
        var src = ex[].io.open(Int(fd), Int(ex), want_write=False)
        if src == 0:
            _ = sys_close(fd)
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

    def wait(self, deadline_ns: Int) -> UdpWait:
        """Awaitable: 0 once a datagram may be waiting (or straight away if
        the last `recv_from` didn't drain the socket), ERR_TIMED_OUT at
        `deadline_ns` (-1: none), or ERR_CANCELLED."""
        return UdpWait(self.src, self.gen, deadline_ns)

    def close(self):
        """Close the socket. A task waiting on it wakes with ERR_CLOSED."""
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
