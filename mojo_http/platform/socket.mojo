"""BSD socket bindings (macOS and Linux) via `external_call`.

Only what the runtime needs: IPv4 TCP sockets, nonblocking mode, the usual
options, and `recv`/`send` (not `read`/`write`, which the stdlib already
declares with its own signatures; a mismatched redeclaration fails to link).
All functions return the raw C result; callers read `errno()` on failure.
"""

from std.ffi import external_call, c_int, c_uint, get_errno
from std.sys.info import CompilationTarget, platform_map
from std.bit import byte_swap

comptime socklen_t = c_uint

comptime AF_INET = c_int(2)
comptime SOCK_STREAM = c_int(1)
comptime IPPROTO_TCP = c_int(6)
comptime TCP_NODELAY = c_int(1)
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
comptime F_GETFL = c_int(3)
comptime F_SETFL = c_int(4)
comptime O_NONBLOCK = c_int(platform_map["O_NONBLOCK", linux=0o4000, macos=4]())
comptime SHUT_WR = c_int(1)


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


def parse_ipv4(text: StringSpan) -> Int:
    """Dotted-quad to host-order address; -1 if malformed. `localhost` is
    accepted as 127.0.0.1."""
    if text == "localhost":
        return 0x7F000001
    var parts = 0
    var octet = 0
    var digits = 0
    var result = 0
    for b in text.as_bytes():
        if b == UInt8(ord(".")):
            if digits == 0 or octet > 255:
                return -1
            result = (result << 8) | octet
            parts += 1
            octet = 0
            digits = 0
        elif b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
            octet = octet * 10 + Int(b - UInt8(ord("0")))
            digits += 1
            if digits > 3:
                return -1
        else:
            return -1
    if digits == 0 or octet > 255 or parts != 3:
        return -1
    return (result << 8) | octet


def format_ipv4(addr: UInt32) -> String:
    var a = Int(addr)
    return String(
        (a >> 24) & 0xFF, ".", (a >> 16) & 0xFF, ".", (a >> 8) & 0xFF, ".", a & 0xFF
    )


@always_inline
def sys_socket() -> c_int:
    return external_call["socket", c_int](AF_INET, SOCK_STREAM, c_int(0))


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
def sys_listen(fd: c_int, backlog: Int) -> c_int:
    return external_call["listen", c_int](fd, c_int(backlog))


@always_inline
def sys_accept(fd: c_int, mut peer: SockAddrIn) -> c_int:
    """accept(2), with the peer's address in `peer`."""
    var l = socklen_t(16)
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


def sys_getsockname(fd: c_int) -> SockAddrIn:
    var out = SockAddrIn(0, 0, 0, 0)
    var l = socklen_t(16)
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
def sys_shutdown(fd: c_int, how: c_int) -> c_int:
    return external_call["shutdown", c_int](fd, how)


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


def prepare_stream_socket(fd: c_int) -> Bool:
    """Nonblocking, no Nagle delay, and on macOS SO_NOSIGPIPE as well
    (best effort: sends pass MSG_NOSIGNAL, which is what's relied on)."""
    if not set_nonblocking(fd):
        return False
    comptime if CompilationTarget.is_macos():
        _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
    _ = sys_setsockopt_int(fd, IPPROTO_TCP, TCP_NODELAY, 1)
    return True
