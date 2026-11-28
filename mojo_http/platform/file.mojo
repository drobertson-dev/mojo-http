"""Plain file descriptors: writing (logs); more file I/O comes with static
files."""

from std.ffi import external_call, c_int, c_ssize_t
from std.sys.info import platform_map


def sys_write(fd: Int, buf: Int, n: Int) -> Int:
    """write(2): bytes written, or -1 (errno has the reason). Declared with
    exactly the standard library's types (it calls `write` too)."""
    var written = external_call["write", c_ssize_t](
        c_int(fd), Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf), n.__mlir_index__()
    )
    return Int(written)


def write_all(fd: Int, buf: Int, n: Int) -> Bool:
    """Write all `n` bytes (blocking fds: logs, stdout)."""
    var done = 0
    while done < n:
        var w = sys_write(fd, buf + done, n - done)
        if w <= 0:
            return False
        done += w
    return True


comptime O_WRONLY = c_int(1)
comptime O_CREAT = c_int(platform_map["O_CREAT", linux=0o100, macos=0x200]())
comptime O_APPEND = c_int(platform_map["O_APPEND", linux=0o2000, macos=8]())


def open_append(path: StringSpan) -> Int:
    """Open (creating, mode 0644) a file for appending: its fd, or -1."""
    var z = List[UInt8](capacity=path.byte_length() + 1)
    for b in path.as_bytes():
        z.append(b)
    z.append(0)
    var fd = external_call["open", c_int, num_fixed_args=2](z.unsafe_ptr(), O_WRONLY | O_CREAT | O_APPEND, c_int(0o644))
    _ = z^
    return Int(fd)


def close_fd(fd: Int):
    _ = external_call["close", c_int](c_int(fd))
