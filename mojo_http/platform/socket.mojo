"""BSD socket bindings (macOS and Linux) via `external_call`.

Only what the runtime needs: IPv4 and IPv6 TCP sockets and Unix-domain
stream sockets, nonblocking mode, the usual options, and `recv`/`send` (not `read`/`write`, which the stdlib already
declares with its own signatures; a mismatched redeclaration fails to link).
All functions return the raw C result; callers read `errno()` on failure.
"""

from std.ffi import external_call, c_int, c_uint, get_errno
from std.sys.info import CompilationTarget, platform_map
from std.bit import byte_swap

comptime socklen_t = c_uint

comptime AF_UNIX = c_int(1)
comptime AF_INET = c_int(2)
comptime AF_INET6 = c_int(platform_map["AF_INET6", linux=10, macos=30]())
comptime IPPROTO_IPV6 = c_int(41)
comptime IPV6_V6ONLY = c_int(platform_map["IPV6_V6ONLY", linux=26, macos=27]())
comptime SOCK_STREAM = c_int(1)
comptime SOCK_DGRAM = c_int(2)
comptime IPPROTO_TCP = c_int(6)
comptime TCP_NODELAY = c_int(1)
comptime TCP_QUICKACK = c_int(12)  # Linux only
comptime SOL_SOCKET = c_int(platform_map["SOL_SOCKET", linux=1, macos=0xFFFF]())
comptime SO_REUSEADDR = c_int(platform_map["SO_REUSEADDR", linux=2, macos=4]())
comptime SO_REUSEPORT = c_int(platform_map["SO_REUSEPORT", linux=15, macos=0x200]())
comptime SO_ERROR = c_int(platform_map["SO_ERROR", linux=4, macos=0x1007]())
comptime SO_NOSIGPIPE = c_int(0x1022)  # macOS only
comptime SO_SNDBUF = c_int(platform_map["SO_SNDBUF", linux=7, macos=0x1001]())
comptime SO_RCVBUF = c_int(platform_map["SO_RCVBUF", linux=8, macos=0x1002]())
comptime MSG_NOSIGNAL = c_int(platform_map["MSG_NOSIGNAL", linux=0x4000, macos=0x80000]())
"""No SIGPIPE from this send. Set on every send because SO_NOSIGPIPE alone
isn't enough on macOS: XNU refuses socket options (EINVAL) on a socket
already shut down both ways, so a client that resets before it is accepted
leaves a socket without the option."""
comptime MSG_DONTWAIT = c_int(platform_map["MSG_DONTWAIT", linux=0x40, macos=0x80]())
"""This send doesn't wait for room, whatever the socket's mode."""
comptime F_GETFL = c_int(3)
comptime F_SETFL = c_int(4)
comptime O_NONBLOCK = c_int(platform_map["O_NONBLOCK", linux=0o4000, macos=4]())
comptime SHUT_WR = c_int(1)
comptime SHUT_RDWR = c_int(2)
comptime SO_LINGER = c_int(platform_map["SO_LINGER", linux=13, macos=0x0080]())
comptime _SIOCOUTQ = platform_map["SIOCOUTQ", linux=0x5411, macos=0x40047473]()
comptime _FIONREAD = platform_map["FIONREAD", linux=0x541B, macos=0x4004667F]()


@always_inline
def errno() -> Int:
    return Int(get_errno().value)


comptime EAGAIN = platform_map["EAGAIN", linux=11, macos=35]()
comptime EINTR = 4
comptime EINPROGRESS = platform_map["EINPROGRESS", linux=115, macos=36]()
comptime ECONNRESET = platform_map["ECONNRESET", linux=104, macos=54]()
comptime EPIPE = 32
comptime EBADF = 9
comptime ECONNREFUSED = platform_map["ECONNREFUSED", linux=111, macos=61]()
comptime EADDRINUSE = platform_map["EADDRINUSE", linux=98, macos=48]()


@fieldwise_init
struct SockAddrIn(TrivialRegisterPassable):
    """`struct sockaddr_in` (16 bytes). On macOS the first two bytes are
    `sin_len` and `sin_family`; on Linux one little-endian `u16` family."""

    var len_family: UInt16
    var port_be: UInt16
    var addr_be: UInt32
    var zero: UInt64

    @staticmethod
    def ipv4(addr_host_order: UInt32, port: Int) -> Self:
        var lf: UInt16
        comptime if CompilationTarget.is_macos():
            lf = UInt16(16) | (UInt16(2) << 8)
        else:
            lf = UInt16(2)
        return Self(lf, byte_swap(UInt16(port)), byte_swap(addr_host_order), 0)

    def port(self) -> Int:
        return Int(byte_swap(self.port_be))

    def addr_host_order(self) -> UInt32:
        return byte_swap(self.addr_be)


@fieldwise_init
struct SockAddrIn6(TrivialRegisterPassable):
    """`struct sockaddr_in6` (28 bytes; the struct pads to 32), also the
    storage `accept` fills for either family: a `sockaddr_in` is its first
    16 bytes, with the IPv4 address where `flowinfo` is. The first two
    bytes are as in `SockAddrIn`."""

    var len_family: UInt16
    var port_be: UInt16
    var flowinfo: UInt32
    var hi_be: UInt64
    """The address's first eight bytes, as loaded (network order)."""
    var lo_be: UInt64
    var scope_id: UInt32

    @staticmethod
    def ipv6(addr: Ipv6, port: Int) -> Self:
        var lf: UInt16
        comptime if CompilationTarget.is_macos():
            lf = UInt16(28) | (UInt16(Int(AF_INET6)) << 8)
        else:
            lf = UInt16(Int(AF_INET6))
        return Self(lf, byte_swap(UInt16(port)), 0, byte_swap(addr.hi), byte_swap(addr.lo), 0)

    @staticmethod
    def ipv4(addr_host_order: UInt32, port: Int) -> Self:
        """A `sockaddr_in` in this storage (`sys_sendto` sends 16 bytes)."""
        var v4 = SockAddrIn.ipv4(addr_host_order, port)
        return Self(v4.len_family, v4.port_be, v4.addr_be, 0, 0, 0)

    def family(self) -> Int:
        comptime if CompilationTarget.is_macos():
            return Int(self.len_family >> 8)
        else:
            return Int(self.len_family)

    def port(self) -> Int:
        return Int(byte_swap(self.port_be))

    def ipv4_host_order(self) -> UInt32:
        """The address of an AF_INET one."""
        return byte_swap(self.flowinfo)

    def address(self) -> Ipv6:
        """The address of an AF_INET6 one."""
        return Ipv6(byte_swap(self.hi_be), byte_swap(self.lo_be))


@fieldwise_init
struct Ipv6(TrivialRegisterPassable):
    """An IPv6 address as two host-order halves: `hi` holds its first eight
    bytes, most significant first."""

    var hi: UInt64
    var lo: UInt64

    def mapped_ipv4(self) -> Int:
        """The IPv4 address of an IPv4-mapped one (::ffff:a.b.c.d), else -1."""
        if self.hi == 0 and (self.lo >> 32) == 0xFFFF:
            return Int(self.lo & 0xFFFFFFFF)
        return -1


def parse_ipv6(text: StringSpan, mut out: Ipv6) -> Bool:
    """An IPv6 address's text (RFC 4291 2.2: hex groups, one "::", an IPv4
    tail) into `out`; False if malformed. No zone ("%eth0"). The text is
    read as bytes and never cut as text: whatever bytes it holds, this
    returns."""
    var b = text.as_bytes()
    var n = len(b)
    if n < 2 or n > 45:
        return False
    var groups = List[Int]()
    var gap = -1
    var i = 0
    if b[0] == 58:
        if b[1] != 58:
            return False
        gap = 0
        i = 2
    while i < n:
        # A dotted IPv4 tail: two groups.
        var j = i
        var dots = False
        while j < n and b[j] != 58:
            dots = dots or b[j] == 46
            j += 1
        if dots:
            if j != n:
                return False
            var v4 = _dotted_quad(b, i, n)
            if v4 < 0:
                return False
            groups.append(v4 >> 16)
            groups.append(v4 & 0xFFFF)
            break
        if j == i or j - i > 4:
            return False
        var v = 0
        for k in range(i, j):
            var d = _hex(b[k])
            if d < 0:
                return False
            v = v * 16 + d
        groups.append(v)
        i = j
        if i < n:
            i += 1  # the colon
            if i < n and b[i] == 58:
                if gap >= 0:
                    return False
                gap = len(groups)
                i += 1
            elif i == n:
                return False  # a trailing single colon
    if gap >= 0:
        if len(groups) > 7:
            return False
        var full = List[Int]()
        for k in range(gap):
            full.append(groups[k])
        for _ in range(8 - len(groups)):
            full.append(0)
        for k in range(gap, len(groups)):
            full.append(groups[k])
        groups = full^
    if len(groups) != 8:
        return False
    var hi = UInt64(0)
    var lo = UInt64(0)
    for k in range(4):
        hi = (hi << 16) | UInt64(groups[k])
        lo = (lo << 16) | UInt64(groups[k + 4])
    out = Ipv6(hi, lo)
    return True


def _hex(c: UInt8) -> Int:
    if c >= 48 and c <= 57:
        return Int(c) - 48
    if c >= 97 and c <= 102:
        return Int(c) - 87
    if c >= 65 and c <= 70:
        return Int(c) - 55
    return -1


def format_ipv6(addr: Ipv6) -> String:
    """RFC 5952 text: lowercase, no leading zeros, the longest run of two
    or more zero groups (the first, on a tie) as "::"; IPv4-mapped ones as
    ::ffff:a.b.c.d."""
    var v4 = addr.mapped_ipv4()
    if v4 >= 0:
        return "::ffff:" + format_ipv4(UInt32(v4))
    var g = List[Int]()
    for k in range(4):
        g.append(Int((addr.hi >> UInt64(48 - 16 * k)) & 0xFFFF))
    for k in range(4):
        g.append(Int((addr.lo >> UInt64(48 - 16 * k)) & 0xFFFF))
    var best = -1
    var best_len = 1
    var k = 0
    while k < 8:
        if g[k] == 0:
            var e = k
            while e < 8 and g[e] == 0:
                e += 1
            if e - k > best_len:
                best = k
                best_len = e - k
            k = e
        else:
            k += 1
    var out = String()
    k = 0
    while k < 8:
        if k == best:
            out += "::"
            k += best_len
            continue
        if out.byte_length() > 0 and not out.endswith(":"):
            out += ":"
        out += _hex_group(g[k])
        k += 1
    return out^


def _hex_group(v: Int) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    var started = False
    for shift in range(12, -4, -4):
        var d = (v >> shift) & 0xF
        if d != 0 or started or shift == 0:
            out += digits[byte=d : d + 1]
            started = True
    return out^


def unix_address(path: StringSpan, mut out: List[UInt8]) -> Int:
    """`struct sockaddr_un` for `path` into `out`: its length, or -1 if the
    path is empty, has a NUL, or doesn't fit (107 bytes on Linux, 103 on
    macOS). On macOS the first byte is the length, then the family; on
    Linux a 16-bit family."""
    var n = path.byte_length()
    comptime room = 108 if CompilationTarget.is_linux() else 104
    if n == 0 or n >= room:
        return -1
    out = List[UInt8](length=2 + room, fill=0)
    comptime if CompilationTarget.is_macos():
        out[0] = UInt8(2 + n + 1)
        out[1] = UInt8(Int(AF_UNIX))
    else:
        out[0] = UInt8(Int(AF_UNIX))
    for i in range(n):
        var b = path.as_bytes()[i]
        if b == 0:
            return -1
        out[2 + i] = b
    return 2 + n + 1


def c_path(path: StringSpan) -> List[UInt8]:
    """`path` with a NUL after it, for the C calls."""
    var out = List[UInt8](capacity=path.byte_length() + 1)
    for b in path.as_bytes():
        out.append(b)
    out.append(0)
    return out^


def sys_unlink(path: StringSpan) -> c_int:
    var p = c_path(path)
    return external_call["unlink", c_int](p.unsafe_ptr())


def sys_chmod(path: StringSpan, mode: Int) -> c_int:
    var p = c_path(path)
    return external_call["chmod", c_int](p.unsafe_ptr(), c_uint(mode))


def parse_ipv4(text: StringSpan) -> Int:
    """Dotted-quad to host-order address; -1 if malformed. `localhost` is
    accepted as 127.0.0.1. Read as bytes, like `parse_ipv6`."""
    if text == "localhost":
        return 0x7F000001
    var b = text.as_bytes()
    return _dotted_quad(b, 0, len(b))


def _dotted_quad(b: Span[UInt8, _], start: Int, end: Int) -> Int:
    """The host-order address of the dotted quad in `b[start:end]`, or -1:
    four decimal numbers of one to three digits, none over 255."""
    var parts = 0
    var octet = 0
    var digits = 0
    var result = 0
    for i in range(start, end):
        var c = b[i]
        if c == UInt8(ord(".")):
            if digits == 0 or octet > 255:
                return -1
            result = (result << 8) | octet
            parts += 1
            octet = 0
            digits = 0
        elif c >= UInt8(ord("0")) and c <= UInt8(ord("9")):
            octet = octet * 10 + Int(c - UInt8(ord("0")))
            digits += 1
            if digits > 3:
                return -1
        else:
            return -1
    if digits == 0 or octet > 255 or parts != 3:
        return -1
    return (result << 8) | octet


def ends_in_number(host: StringSpan) -> Bool:
    """Whether the host's last label is a number as `inet_aton` reads one:
    digits only, or `0x` and hexadecimal digits, in either case (the URL
    Standard's "ends in a number": such a host is an IPv4 address or
    nothing, never a name, to a URL and to a certificate alike)."""
    var b = host.as_bytes()
    var start = len(b)
    while start > 0 and b[start - 1] != 0x2E:
        start -= 1
    if start == len(b):
        return False
    var hex = len(b) - start >= 2 and b[start] == 0x30 and (b[start + 1] | 0x20) == 0x78
    for i in range(start + 2 if hex else start, len(b)):
        var c = b[i]
        if not ((c >= 0x30 and c <= 0x39) or (hex and (c | 0x20) >= 0x61 and (c | 0x20) <= 0x66)):
            return False
    return True


def format_ipv4(addr: UInt32) -> String:
    var a = Int(addr)
    return String(
        (a >> 24) & 0xFF, ".", (a >> 16) & 0xFF, ".", (a >> 8) & 0xFF, ".", a & 0xFF
    )


@always_inline
def sys_socket(family: c_int = AF_INET) -> c_int:
    return external_call["socket", c_int](family, SOCK_STREAM, c_int(0))


def sys_udp_socket(family: c_int = AF_INET) -> c_int:
    return external_call["socket", c_int](family, SOCK_DGRAM, c_int(0))


def sys_recvfrom(fd: c_int, buf: Int, len: Int, peer: Int) -> Int:
    """recvfrom(2): a datagram's bytes (cut to `len`), the sender's address
    of either family into the `SockAddrIn6` at `peer`; or -1 (errno)."""
    var l = socklen_t(28)
    var n = external_call["recvfrom", Int](fd, buf, len, c_int(0), peer, Int(Pointer(to=l)))
    _ = l  # must outlive the call
    return n


def sys_sendto(fd: c_int, buf: Int, len: Int, peer: Int) -> Int:
    """sendto(2) one datagram to the address of either family in the
    `SockAddrIn6` at `peer` (as `sys_recvfrom` gave it): the bytes sent, or
    -1 (errno)."""
    var family = Pointer[SockAddrIn6, ImmUntrackedOrigin](unsafe_from_address=peer)[].family()
    var alen = 28 if family == Int(AF_INET6) else 16
    return external_call["sendto", Int](fd, buf, len, c_int(0), peer, socklen_t(alen))


@always_inline
def sys_close(fd: c_int) -> c_int:
    return external_call["close", c_int](fd)


@always_inline
def sys_setsockopt_int(fd: c_int, level: c_int, name: c_int, value: Int) -> c_int:
    var v = c_int(value)
    return external_call["setsockopt", c_int](
        fd, level, name, Pointer(to=v), socklen_t(4)
    )


@always_inline
def sys_getsockopt_int(fd: c_int, level: c_int, name: c_int) -> Int:
    var v = c_int(0)
    var l = socklen_t(4)
    var rc = external_call["getsockopt", c_int](
        fd, level, name, Pointer(to=v), Pointer(to=l)
    )
    if rc != 0:
        return -errno()
    return Int(v)


@always_inline
def sys_bind(fd: c_int, addr: SockAddrIn) -> c_int:
    var a = addr
    return external_call["bind", c_int](fd, Pointer(to=a), socklen_t(16))


@always_inline
def sys_bind_unix(fd: c_int, addr: List[UInt8], len: Int) -> c_int:
    """bind(2) to the first `len` bytes of `addr` (`unix_address`), which
    the call keeps alive."""
    return external_call["bind", c_int](fd, Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(addr.unsafe_ptr())), socklen_t(len))


@always_inline
def sys_connect_unix(fd: c_int, addr: List[UInt8], len: Int) -> c_int:
    return external_call["connect", c_int](fd, Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(addr.unsafe_ptr())), socklen_t(len))


@always_inline
def sys_bind6(fd: c_int, addr: SockAddrIn6) -> c_int:
    var a = addr
    return external_call["bind", c_int](fd, Pointer(to=a), socklen_t(28))


@always_inline
def sys_listen(fd: c_int, backlog: Int) -> c_int:
    return external_call["listen", c_int](fd, c_int(backlog))


@always_inline
def sys_accept(fd: c_int, mut peer: SockAddrIn6) -> c_int:
    """accept(2), with the peer's address in `peer`, of either family
    (`SockAddrIn6.family`)."""
    var l = socklen_t(28)
    var fd2 = external_call["accept", c_int](
        fd,
        Int(Pointer(to=peer)),
        Int(Pointer(to=l)),
    )
    _ = l  # must outlive the call
    return fd2


@always_inline
def sys_connect(fd: c_int, addr: SockAddrIn) -> c_int:
    var a = addr
    return external_call["connect", c_int](fd, Pointer(to=a), socklen_t(16))


@always_inline
def sys_connect6(fd: c_int, addr: SockAddrIn6) -> c_int:
    var a = addr
    return external_call["connect", c_int](fd, Pointer(to=a), socklen_t(28))


def sys_getsockname(fd: c_int) -> SockAddrIn6:
    """Either family's (`SockAddrIn6.family`); the port is in the same place."""
    var out = SockAddrIn6(0, 0, 0, 0, 0, 0)
    var l = socklen_t(28)
    _ = external_call["getsockname", c_int](fd, Pointer(to=out), Pointer(to=l))
    return out


def sys_getpeername(fd: c_int) -> SockAddrIn:
    var out = SockAddrIn(0, 0, 0, 0)
    var l = socklen_t(16)
    _ = external_call["getpeername", c_int](fd, Pointer(to=out), Pointer(to=l))
    return out


@always_inline
def sys_recv(fd: c_int, buf: Int, len: Int) -> Int:
    return external_call["recv", Int](fd, buf, len, c_int(0))


comptime MSG_PEEK = c_int(2)
comptime PEEK_DATA = 1
comptime PEEK_EOF = 0
comptime PEEK_NONE = -1
comptime PEEK_ERROR = -2


def sys_peek(fd: c_int) -> Int:
    """What a read would find, without taking it: PEEK_DATA (bytes),
    PEEK_EOF (the peer finished sending), PEEK_NONE (nothing yet) or
    PEEK_ERROR (a reset or another error)."""
    var b = UInt8(0)
    var n = external_call["recv", Int](fd, Int(Pointer(to=b)), 1, MSG_PEEK)
    _ = b  # must outlive the call
    if n > 0:
        return PEEK_DATA
    if n == 0:
        return PEEK_EOF
    var e = errno()
    return PEEK_NONE if e == EAGAIN or e == EINTR else PEEK_ERROR


@always_inline
def sys_send(fd: c_int, buf: Int, len: Int) -> Int:
    return external_call["send", Int](fd, buf, len, MSG_NOSIGNAL)


@always_inline
def sys_send_now(fd: c_int, buf: Int, len: Int) -> Int:
    """send(2) that doesn't wait for room, whatever the socket's own mode:
    the bytes taken, or -1 (errno; EAGAIN for none)."""
    return external_call["send", Int](fd, buf, len, MSG_NOSIGNAL | MSG_DONTWAIT)


@always_inline
def sys_shutdown(fd: c_int, how: c_int) -> c_int:
    return external_call["shutdown", c_int](fd, how)


def sys_abort(fd: c_int):
    """Give a connection up at once: nothing more is sent or read, what the kernel holds
    for it either way is dropped, and its close, when the descriptor's last user lets go,
    is a reset and not a wait for the peer to take what was queued. For a connection shed
    under memory pressure, whose buffers are the point."""
    var linger = Array[c_int, 2](uninitialized=True)
    linger[0] = c_int(1)  # l_onoff
    linger[1] = c_int(0)  # l_linger: none
    _ = external_call["setsockopt", c_int](fd, SOL_SOCKET, SO_LINGER, linger.unsafe_ptr(), socklen_t(8))
    _ = sys_shutdown(fd, SHUT_RDWR)


def sys_queued(fd: c_int) -> Int:
    """Bytes the kernel holds for a TCP socket: sent and not yet acknowledged or not yet
    sent, and received and not yet read. The payload, not the buffers' whole footprint."""
    var total = 0
    var n = c_int(0)
    if not CompilationTarget.is_linux():
        return 0  # (`ioctl` is variadic: called as written here it is right on Linux)
    if external_call["ioctl", c_int](fd, UInt(_SIOCOUTQ), Pointer(to=n)) == 0:
        total += Int(n)
    n = c_int(0)
    if external_call["ioctl", c_int](fd, UInt(_FIONREAD), Pointer(to=n)) == 0:
        total += Int(n)
    return total


def set_nonblocking(fd: c_int) -> Bool:
    var flags = external_call["fcntl", c_int, num_fixed_args=2](
        fd, F_GETFL, c_int(0)
    )
    if flags < 0:
        return False
    return (
        external_call["fcntl", c_int, num_fixed_args=2](
            fd, F_SETFL, flags | O_NONBLOCK
        )
        == 0
    )


comptime _F_DUPFD_CLOEXEC = c_int(1030)
comptime _RLIMIT_NOFILE = c_int(7)


def reserve_descriptors(fd: c_int, n: Int) -> Int:
    """Have this process's table of descriptors hold `n` of them now (or as many
    as its limit allows): how many it then holds room for, 0 if nothing was done
    (off Linux, or `fd` isn't one).

    The kernel doubles that table as descriptors are taken, and in a process
    with several threads each doubling waits out an RCU grace period, some 10
    to 16 ms, with every thread that needs a descriptor meanwhile waiting too:
    a server's workers all stood in `accept` four times over as a thousand
    connections arrived, and the first second's requests waited up to 90 ms
    (bench/README.md). Called before the workers start, it is done once, where
    nothing waits. `fd` is any open descriptor: a copy of it is made at the far
    end of the room and closed again."""
    comptime if CompilationTarget.is_linux():
        var limit = List[UInt64](length=2, fill=0)  # rlim_cur, rlim_max
        if external_call["getrlimit", c_int](_RLIMIT_NOFILE, Int(limit.unsafe_ptr())) != 0:
            return 0
        var room = min(n, Int(limit[0]))
        _ = limit^
        if room < 2:
            return 0
        var top = external_call["fcntl", c_int, num_fixed_args=2](fd, _F_DUPFD_CLOEXEC, c_int(room - 1))
        if top < 0:
            return 0
        _ = sys_close(top)
        return room
    else:
        return 0


def prepare_stream_socket(fd: c_int) -> Bool:
    """Nonblocking, no Nagle delay, and on macOS SO_NOSIGPIPE as well
    (best effort: sends pass MSG_NOSIGNAL, which is what's relied on)."""
    if not set_nonblocking(fd):
        return False
    comptime if CompilationTarget.is_macos():
        _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
    _ = sys_setsockopt_int(fd, IPPROTO_TCP, TCP_NODELAY, 1)
    return True
