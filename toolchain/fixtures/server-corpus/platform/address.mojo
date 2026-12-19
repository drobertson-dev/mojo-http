"""Owned IPv4/IPv6 socket addresses for macOS and Linux ARM64.

Only synchronous libc calls borrow these bytes. No resolver or socket retains
an address pointer. IPv6 scope IDs use numeric interface indices.
"""
from std.bit import byte_swap
from std.ffi import c_int, c_uint, external_call
from std.sys import CompilationTarget
from platform.socket import AF_INET, EBADF, EINVAL, errno, valid_descriptor

comptime AF_INET6 = 10 if CompilationTarget.is_linux() else 30


struct Address(ImplicitlyCopyable):
    var words: Array[UInt32, 7]
    var family: Int

    def __init__(out self):
        self.words = Array[UInt32, 7](fill=0)
        self.family = 0

    def __init__(out self, *, copy: Self):
        self.words = copy.words.copy()
        self.family = copy.family

    def __init__(out self, host: StringSpan, port: Int) raises:
        self = Self()
        if not self.parse(host, port):
            raise Error("invalid numeric IP address or port")

    def size(self) -> Int:
        return (
            16 if self.family
            == AF_INET else 28 if self.family
            == AF_INET6 else 0
        )

    def ptr(self) -> Int:
        return Int(self.words.unsafe_ptr())

    def port(self) -> Int:
        return Int(byte_swap(UInt16(self.words[0] >> 16)))

    def set_port(mut self, port: Int):
        self.words[0] = (self.words[0] & 0xFFFF) | (
            UInt32(byte_swap(UInt16(port))) << 16
        )

    def parse(mut self, host: StringSpan, port: Int) -> Bool:
        self = Self()
        if (
            port < 0
            or port > 65535
            or host.byte_length() == 0
            or host.byte_length() > 80
        ):
            return False
        for b in host.as_bytes():
            if b <= 32 or b >= 127:
                return False
        var text = String(host)
        var scope = UInt32(0)
        var percent = text.find("%").or_else(-1)
        if percent >= 0:
            if percent + 1 == text.byte_length():
                return False
            for i in range(percent + 1, text.byte_length()):
                var b = Int(text.as_bytes()[i])
                if (
                    b < 48
                    or b > 57
                    or scope > 429496729
                    or (scope == 429496729 and b > 53)
                ):
                    return False
                scope = scope * 10 + UInt32(b - 48)
            var bare = String(text[byte=0:percent])
            text = bare^
        var family = AF_INET6 if text.find(":").or_else(-1) >= 0 else AF_INET
        if family == AF_INET and percent >= 0:
            return False
        var offset = 8 if family == AF_INET6 else 4
        text += "\x00"
        var ok = external_call["inet_pton", c_int](
            c_int(family), text.unsafe_ptr(), self.ptr() + offset
        )
        _ = text^
        if ok != 1:
            return False
        self.family = family
        self.words[0] = UInt32(
            family if CompilationTarget.is_linux() else self.size()
            | (family << 8)
        )
        self.set_port(port)
        if family == AF_INET6:
            self.words[6] = scope
        return True

    def text(self) raises -> String:
        var output = Array[UInt8, 64](fill=0)
        if (
            not self.size()
            or external_call["inet_ntop", Int](
                c_int(self.family),
                self.ptr() + (8 if self.family == AF_INET6 else 4),
                Int(output.unsafe_ptr()),
                c_uint(64),
            )
            == 0
        ):
            raise Error("inet_ntop failed")
        var n = 0
        while n < 64 and output[n]:
            n += 1
        return String(
            unsafe_from_utf8=Span(unsafe_ptr=output.unsafe_ptr(), length=n)
        )


def connect_address(fd: Int, address: Address) -> Int:
    if not valid_descriptor(fd):
        return EBADF
    if address.size() == 0 or address.port() == 0:
        return EINVAL
    var result = external_call["connect", c_int](
        c_int(fd), address.ptr(), c_uint(address.size())
    )
    var error = errno() if result < 0 else 0
    _ = address
    return error


def local_address(fd: Int) raises -> Address:
    """Copy getsockname metadata; the caller retains the descriptor owner."""
    var result = Address()
    var size = c_uint(28)
    if (
        external_call["getsockname", c_int](
            c_int(fd), result.ptr(), Int(Pointer(to=size))
        )
        < 0
    ):
        raise Error("getsockname failed")
    result.family = Int(
        result.words[0] & 0xFFFF
    ) if CompilationTarget.is_linux() else Int((result.words[0] >> 8) & 0xFF)
    if not result.size() or Int(size) != result.size():
        raise Error("unsupported socket address")
    return result
