"""Nonblocking macOS/Linux stream sockets with explicit errno results.

The syscall selection and IPv4 layout draw on the user's parallel experiment,
mojo-http/mojo_http/platform/socket.mojo (inspected 26 September 2026). This
version adds close-on-exec, checked setup, and consistent error preservation.
No source in that project or the installed toolchain is modified.

Data/fd queries return a nonnegative result or -errno. Setup/control operations
return errno, with zero meaning success. Nothing retries EINTR behind the caller.
Integer buffer addresses do not retain their allocation: callers must retain
the owner explicitly until after send/recv returns. Only synchronous calls use
these addresses; the kernel does not retain the supplied buffer after return.
"""

from std.bit import byte_swap
from std.ffi import c_int, c_uint, external_call, get_errno
from std.sys import CompilationTarget

comptime AF_UNIX = 1
comptime AF_INET = 2
comptime SOCK_STREAM = 1
comptime IPPROTO_TCP = 6
comptime TCP_NODELAY = 1
comptime SOL_SOCKET = 1 if CompilationTarget.is_linux() else 0xFFFF
comptime SO_REUSEADDR = 2 if CompilationTarget.is_linux() else 0x0004
comptime SO_REUSEPORT = 15 if CompilationTarget.is_linux() else 0x0200
comptime SO_SNDBUF = 7 if CompilationTarget.is_linux() else 0x1001
comptime SO_RCVBUF = 8 if CompilationTarget.is_linux() else 0x1002
comptime SO_ERROR = 4 if CompilationTarget.is_linux() else 0x1007
comptime SO_NOSIGPIPE = 0x1022
# MSG_NOSIGNAL is available on both supported platforms. Keep SO_NOSIGPIPE
# as well, but every send must be safe even when a reset prevented socket
# options from being installed (or a caller disabled that option).
comptime SEND_FLAGS = 0x4000 if CompilationTarget.is_linux() else 0x80000
comptime MSG_PEEK = 2
comptime F_GETFD = 1
comptime F_SETFD = 2
comptime F_GETFL = 3
comptime F_SETFL = 4
comptime F_DUPFD_CLOEXEC = 1030 if CompilationTarget.is_linux() else 67
comptime FD_CLOEXEC = 1
comptime O_NONBLOCK = 0x800 if CompilationTarget.is_linux() else 4
comptime SHUT_RD = 0
comptime SHUT_WR = 1
comptime SHUT_RDWR = 2

comptime EINTR = 4
comptime EBADF = 9
comptime ENOMEM = 12
comptime EBUSY = 16
comptime EINVAL = 22
comptime EPIPE = 32
comptime EAGAIN = 11 if CompilationTarget.is_linux() else 35
comptime EWOULDBLOCK = EAGAIN
comptime EINPROGRESS = 115 if CompilationTarget.is_linux() else 36
comptime EALREADY = 114 if CompilationTarget.is_linux() else 37
comptime ECONNABORTED = 103 if CompilationTarget.is_linux() else 53
comptime ECONNRESET = 104 if CompilationTarget.is_linux() else 54
comptime EISCONN = 106 if CompilationTarget.is_linux() else 56
comptime ENOTCONN = 107 if CompilationTarget.is_linux() else 57
comptime ECONNREFUSED = 111 if CompilationTarget.is_linux() else 61
comptime ENOENT = 2


@always_inline
def errno() -> Int:
    comptime assert (
        CompilationTarget.is_macos() or CompilationTarget.is_linux()
    ), "macOS/Linux socket ABI only"
    return Int(get_errno().value)


@always_inline
def valid_descriptor(fd: Int) -> Bool:
    comptime assert (
        CompilationTarget.is_macos() or CompilationTarget.is_linux()
    ), "macOS/Linux socket ABI only"
    return fd >= 0 and fd <= 0x7FFFFFFF


@fieldwise_init
struct SockAddrIn(TrivialRegisterPassable):
    """16-byte sockaddr_in; port/address use network order on both platforms.

    Linux starts with a native UInt16 family. Apple Silicon macOS starts with
    UInt8 length then UInt8 family, represented as one little-endian word.
    """

    var family_word: UInt16
    var port_be: UInt16
    var address_be: UInt32
    var zero0: UInt32
    var zero1: UInt32

    @staticmethod
    def loopback(port: Int) -> Self:
        return Self(
            UInt16(
                AF_INET if CompilationTarget.is_linux() else 16 | (AF_INET << 8)
            ),
            byte_swap(UInt16(port)),
            byte_swap(UInt32(0x7F000001)),
            0,
            0,
        )

    def port(self) -> Int:
        return Int(byte_swap(self.port_be))

    def family(self) -> Int:
        comptime if CompilationTarget.is_linux():
            return Int(self.family_word)
        else:
            return Int(self.family_word >> 8)


struct PeerAddress(ImplicitlyCopyable):
    """Lazy IPv4 peer metadata, owned by one connection, never keyed by fd.

    A failed lookup is cached too. A new connection needs a new cache even if
    the operating system reuses its descriptor. No syscall on native paths
    that do not ask for this metadata.
    """

    var checked: Bool
    var valid: Bool
    var address: SockAddrIn

    def __init__(out self):
        self.checked = False
        self.valid = False
        self.address = SockAddrIn.loopback(0)

    def resolve(mut self, fd: Int) -> Bool:
        if not self.checked:
            self.checked = True
            var length = c_uint(16)
            self.valid = (
                fd >= 0
                and external_call["getpeername", c_int](
                    c_int(fd),
                    Int(Pointer(to=self.address)),
                    Int(Pointer(to=length)),
                )
                == 0
                and length == 16
                and self.address.family() == AF_INET
            )
        return self.valid


def close(fd: Int) -> Int:
    """Close once. A failed close is reported, never retried on a recycled fd.
    """
    if not valid_descriptor(fd):
        return EBADF
    var rc = external_call["close", c_int](c_int(fd))
    return errno() if rc < 0 else 0


def descriptor_flags(fd: Int) -> Int:
    if not valid_descriptor(fd):
        return -EBADF
    var rc = external_call["fcntl", c_int, num_fixed_args=2](
        c_int(fd), c_int(F_GETFD), c_int(0)
    )
    return -errno() if rc < 0 else Int(rc)


def status_flags(fd: Int) -> Int:
    if not valid_descriptor(fd):
        return -EBADF
    var rc = external_call["fcntl", c_int, num_fixed_args=2](
        c_int(fd), c_int(F_GETFL), c_int(0)
    )
    return -errno() if rc < 0 else Int(rc)


def set_cloexec(fd: Int) -> Int:
    var flags = descriptor_flags(fd)
    if flags < 0:
        return -flags
    var rc = external_call["fcntl", c_int, num_fixed_args=2](
        c_int(fd), c_int(F_SETFD), c_int(flags | FD_CLOEXEC)
    )
    return errno() if rc < 0 else 0


def duplicate_cloexec(fd: Int) -> Int:
    """Duplicate with CLOEXEC atomically; the caller owns the returned fd."""
    if not valid_descriptor(fd):
        return -EBADF
    var result = external_call["fcntl", c_int, num_fixed_args=2](
        c_int(fd), c_int(F_DUPFD_CLOEXEC), c_int(0)
    )
    return -errno() if result < 0 else Int(result)


def set_nonblocking(fd: Int) -> Int:
    var flags = status_flags(fd)
    if flags < 0:
        return -flags
    var rc = external_call["fcntl", c_int, num_fixed_args=2](
        c_int(fd), c_int(F_SETFL), c_int(flags | O_NONBLOCK)
    )
    return errno() if rc < 0 else 0


def set_option_int(fd: Int, level: Int, name: Int, value: Int) -> Int:
    if not valid_descriptor(fd):
        return EBADF
    var native = c_int(value)
    var rc = external_call["setsockopt", c_int](
        c_int(fd), c_int(level), c_int(name), Int(Pointer(to=native)), c_uint(4)
    )
    var error = errno() if rc < 0 else 0
    _ = native
    return error


def get_option_int(fd: Int, level: Int, name: Int, mut value: Int) -> Int:
    if not valid_descriptor(fd):
        return EBADF
    var native = c_int(0)
    var length = c_uint(4)
    var rc = external_call["getsockopt", c_int](
        c_int(fd),
        c_int(level),
        c_int(name),
        Int(Pointer(to=native)),
        Int(Pointer(to=length)),
    )
    var error = errno() if rc < 0 else 0
    if error == 0:
        if length != 4:
            error = EINVAL
        else:
            value = Int(native)
    _ = native
    _ = length
    return error


def configure_stream(fd: Int, tcp: Bool = True) -> Int:
    var error = set_cloexec(fd)
    if error == 0:
        error = set_nonblocking(fd)
    comptime if CompilationTarget.is_macos():
        if error == 0:
            error = set_option_int(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
    if error == 0 and tcp:
        error = set_option_int(fd, IPPROTO_TCP, TCP_NODELAY, 1)
    return error


def open_stream(family: Int = AF_INET) -> Int:
    var fd = Int(
        external_call["socket", c_int](
            c_int(family), c_int(SOCK_STREAM), c_int(0)
        )
    )
    if fd < 0:
        return -errno()
    var error = configure_stream(fd)
    if error != 0:
        _ = close(fd)
        return -error
    return fd


def bind_loopback(fd: Int, port: Int) -> Int:
    return bind_ipv4(fd, port, 0x7F000001)


def bind_ipv4(fd: Int, port: Int, address: UInt32) -> Int:
    if not valid_descriptor(fd):
        return EBADF
    if port < 0 or port > 65535:
        return EINVAL
    var endpoint = SockAddrIn.loopback(port)
    endpoint.address_be = byte_swap(address)
    var rc = external_call["bind", c_int](
        c_int(fd), Int(Pointer(to=endpoint)), c_uint(16)
    )
    var error = errno() if rc < 0 else 0
    _ = endpoint
    return error


def listen(fd: Int, backlog: Int = 128) -> Int:
    if not valid_descriptor(fd):
        return EBADF
    if backlog < 0 or backlog > 0x7FFFFFFF:
        return EINVAL
    var rc = external_call["listen", c_int](c_int(fd), c_int(backlog))
    return errno() if rc < 0 else 0


def accept(fd: Int) -> Int:
    if not valid_descriptor(fd):
        return -EBADF
    var accepted = Int(
        external_call["accept", c_int](c_int(fd), Int(0), Int(0))
    )
    if accepted < 0:
        return -errno()
    var error = configure_stream(accepted)
    if error != 0:
        _ = close(accepted)
        # XNU accepts a socket already reset in the backlog, then rejects
        # SO_NOSIGPIPE/TCP_NODELAY with EINVAL. Retire this connection rather
        # than propagating its failure into the worker's listener lifecycle.
        if error in (EINVAL, ECONNRESET, ENOTCONN, EPIPE):
            return -ECONNABORTED
        return -error
    return accepted


def connect_loopback(fd: Int, port: Int) -> Int:
    if not valid_descriptor(fd):
        return EBADF
    if port < 0 or port > 65535:
        return EINVAL
    var address = SockAddrIn.loopback(port)
    var rc = external_call["connect", c_int](
        c_int(fd), Int(Pointer(to=address)), c_uint(16)
    )
    var error = errno() if rc < 0 else 0
    _ = address
    return error


def _socket_port(fd: Int, peer: Bool) -> Int:
    if not valid_descriptor(fd):
        return -EBADF
    # Both sockaddr_in and sockaddr_in6 keep sin_port at byte offset two.
    var address = Array[UInt32, 7](fill=0)
    var length = c_uint(28)
    var rc = external_call["getpeername", c_int](
        c_int(fd), Int(address.unsafe_ptr()), Int(Pointer(to=length))
    ) if peer else external_call["getsockname", c_int](
        c_int(fd), Int(address.unsafe_ptr()), Int(Pointer(to=length))
    )
    var family = Int(
        address[0] & 0xFFFF
    ) if CompilationTarget.is_linux() else Int((address[0] >> 8) & 255)
    var family6 = 10 if CompilationTarget.is_linux() else 30
    var result = -errno() if rc < 0 else Int(
        byte_swap(UInt16(address[0] >> 16))
    )
    if rc == 0 and not (
        (length == 16 and family == AF_INET)
        or (length == 28 and family == family6)
    ):
        result = -EINVAL
    _ = address^
    _ = length
    return result


def local_port(fd: Int) -> Int:
    return _socket_port(fd, False)


def peer_port(fd: Int) -> Int:
    return _socket_port(fd, True)


def recv(fd: Int, address: Int, size: Int, flags: Int = 0) -> Int:
    if not valid_descriptor(fd):
        return -EBADF
    if size < 0:
        return -EINVAL
    var rc = external_call["recv", Int](
        c_int(fd), address, UInt(size), c_int(flags)
    )
    return -errno() if rc < 0 else rc


def peek(fd: Int) -> Int:
    """Check one byte without consuming it; zero is EOF, negatives are errno.

    The stack byte remains live through this synchronous syscall. No pointer
    escapes, and the socket must already be nonblocking.
    """
    var byte = UInt8(0)
    var result = recv(fd, Int(Pointer(to=byte)), 1, MSG_PEEK)
    _ = byte
    return result


def send(fd: Int, address: Int, size: Int) -> Int:
    if not valid_descriptor(fd):
        return -EBADF
    if size < 0:
        return -EINVAL
    var rc = external_call["send", Int](
        c_int(fd), address, UInt(size), c_int(SEND_FLAGS)
    )
    return -errno() if rc < 0 else rc


def shutdown(fd: Int, how: Int = SHUT_WR) -> Int:
    if not valid_descriptor(fd):
        return EBADF
    if how < SHUT_RD or how > SHUT_RDWR:
        return EINVAL
    var rc = external_call["shutdown", c_int](c_int(fd), c_int(how))
    return errno() if rc < 0 else 0


def socket_pair(mut first: Int, mut second: Int) -> Int:
    """Create two configured AF_UNIX stream fds, or leave both outputs at -1."""
    first = -1
    second = -1
    var descriptors = Array[c_int, 2](fill=-1)
    var rc = external_call["socketpair", c_int](
        c_int(AF_UNIX),
        c_int(SOCK_STREAM),
        c_int(0),
        Int(descriptors.unsafe_ptr()),
    )
    var error = errno() if rc < 0 else 0
    if error == 0:
        var a = Int(descriptors[0])
        var b = Int(descriptors[1])
        error = configure_stream(a, tcp=False)
        if error == 0:
            error = configure_stream(b, tcp=False)
        if error == 0:
            first = a
            second = b
        else:
            _ = close(a)
            _ = close(b)
    _ = descriptors^
    return error
