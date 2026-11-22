"""POSIX regular-file primitives. These calls can block; use a helper thread.

Pointers borrow owned byte lists for each syscall only. No callback keeps them.
Temporary files use mkstemp (0600, exclusive creation) and CLOEXEC. Filenames
never contain user-supplied upload names. Supported ABI: macOS/Linux ARM64.
"""
from std.ffi import c_int, external_call
from platform.socket import errno, EINTR, close, set_cloexec


def c_path(path: StringSpan) -> List[UInt8]:
    var bytes = List[UInt8](path.as_bytes())
    bytes.append(0)
    return bytes^


def unlink(path: StringSpan) -> Int:
    var bytes = c_path(path)
    var rc = external_call["unlink", c_int](bytes.unsafe_ptr())
    var error = errno() if rc < 0 else 0
    while error == EINTR:
        rc = external_call["unlink", c_int](bytes.unsafe_ptr())
        error = errno() if rc < 0 else 0
    _ = bytes^
    return error


def temporary(directory: StringSpan, mut path: String) -> Int:
    var bytes = c_path(String(directory, "/mojo-native-upload-XXXXXX"))
    var fd = Int(external_call["mkstemp", c_int](bytes.unsafe_ptr()))
    if fd < 0:
        return -errno()
    path = String(StringSlice(unsafe_from_utf8=Span(bytes)[: len(bytes) - 1]))
    _ = bytes^
    var error = set_cloexec(fd)
    if error:
        _ = unlink(path)
        _ = close(fd)
        return -error
    return fd


comptime WriteCall = def(Int, Int, Int) thin -> Int


def _write_once(fd: Int, address: Int, count: Int) -> Int:
    var pointer = Pointer[UInt8, ImmUntrackedOrigin](
        unsafe_from_address=address
    )
    var n = external_call["write", Int](c_int(fd), pointer, count)
    return -errno() if n < 0 else n


def write_all[
    call: WriteCall = _write_once
](fd: Int, bytes: List[UInt8]) -> Int:
    var offset = 0
    while offset < len(bytes):
        var n = call(fd, Int(bytes.unsafe_ptr()) + offset, len(bytes) - offset)
        if n < 0:
            if n == -EINTR:
                continue
            return -n
        if n == 0 or n > len(bytes) - offset:
            return 5  # EIO: no forward progress / impossible result
        offset += n
    return 0


def read_at(fd: Int, offset: Int, count: Int, mut bytes: List[UInt8]) -> Int:
    bytes = List[UInt8](length=count, fill=0)
    var total = 0
    while total < count:
        var n = external_call["pread", Int](
            c_int(fd),
            bytes.unsafe_ptr().unsafe_offset(total),
            count - total,
            Int64(offset + total),
        )
        if n < 0:
            var error = errno()
            if error == EINTR:
                continue
            bytes.clear()
            return error
        if n == 0:
            bytes.resize(total, fill=0)
            break
        total += n
    return 0


def read_path(path: StringSpan) raises -> List[UInt8]:
    """Explicitly blocking compatibility read; never used by the spool sink."""
    if "\x00" in path:
        raise Error("invalid upload path")
    with open(String(path), "r") as file:
        return file.read_bytes()
