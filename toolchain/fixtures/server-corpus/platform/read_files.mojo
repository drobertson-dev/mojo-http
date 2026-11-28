"""Root-confined regular-file opens for helper threads on supported hosts.

Open every component relative to an owned directory descriptor with O_NOFOLLOW.
The final descriptor is the same object fstat and pread use; pathname replacement
cannot swap it after validation. No directory, FIFO, device or symlink is served.
"""
from std.ffi import c_int, external_call
from std.sys import CompilationTarget
from .files import c_path
from .socket import errno, EINTR, close, set_cloexec

comptime _LINUX_X86 = CompilationTarget.is_linux() and CompilationTarget.is_x86()
comptime O_DIRECTORY = 0x10000 if _LINUX_X86 else (
    0x4000 if CompilationTarget.is_linux() else 0x100000
)
comptime O_NOFOLLOW = 0x20000 if _LINUX_X86 else (
    0x8000 if CompilationTarget.is_linux() else 0x100
)
comptime O_CLOEXEC = 0x80000 if CompilationTarget.is_linux() else 0x1000000
comptime O_NONBLOCK = 0x800 if CompilationTarget.is_linux() else 0x4
comptime STAT_SIZE = 128 if CompilationTarget.is_linux() and not _LINUX_X86 else 144
comptime MODE_AT = 24 if _LINUX_X86 else (
    16 if CompilationTarget.is_linux() else 4
)
comptime SIZE_AT = 48 if CompilationTarget.is_linux() else 96
comptime MTIME_AT = 88 if CompilationTarget.is_linux() else 48
comptime S_IFREG = 0o100000
comptime S_IFDIR = 0o40000


@fieldwise_init
struct FileInfo(ImplicitlyCopyable, TrivialRegisterPassable):
    var size: Int
    var mtime: Int
    var mtime_ns: Int
    var inode: Int
    var kind: Int
    var index: Bool

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, False)


def file_info(fd: Int, mut info: FileInfo) -> Int:
    # Int storage guarantees 8-byte alignment; the C ABI probe checks offsets.
    var data = Array[Int, STAT_SIZE // 8](fill=0)
    if external_call["fstat", c_int](c_int(fd), data.unsafe_ptr()) < 0:
        return errno()
    var p = Int(data.unsafe_ptr())
    var mode: Int
    comptime if CompilationTarget.is_linux():
        mode = Int(
            Pointer[UInt32, ImmUntrackedOrigin](
                unsafe_from_address=p + MODE_AT
            )[]
        )
    else:
        mode = Int(
            Pointer[UInt16, ImmUntrackedOrigin](
                unsafe_from_address=p + MODE_AT
            )[]
        )
    info = FileInfo(
        data[SIZE_AT // 8],
        data[MTIME_AT // 8],
        data[MTIME_AT // 8 + 1],
        data[1],
        mode & 0o170000,
        False,
    )
    _ = data^
    return 0


def open_root(path: StringSpan) -> Int:
    if not path.byte_length() or "\x00" in path:
        return -22
    var z = c_path(path)
    var fd = external_call["open", c_int, num_fixed_args=2](
        z.unsafe_ptr(), c_int(O_DIRECTORY | O_CLOEXEC), c_int(0)
    )
    var result = -errno() if fd < 0 else Int(fd)
    _ = z^
    return result


def duplicate(fd: Int) -> Int:
    var copy = Int(external_call["dup", c_int](c_int(fd)))
    if copy < 0:
        return -errno()
    var error = set_cloexec(copy)
    if error:
        _ = close(copy)
        return -error
    return copy


def _open_at(parent: Int, name: StringSpan, directory: Bool) -> Int:
    var z = c_path(name)
    var flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    if directory:
        flags |= O_DIRECTORY
    var fd = external_call["openat", c_int, num_fixed_args=3](
        c_int(parent), z.unsafe_ptr(), c_int(flags), c_int(0)
    )
    var result = -errno() if fd < 0 else Int(fd)
    _ = z^
    return result


def open_under(root: Int, path: StringSpan, mut info: FileInfo) -> Int:
    if (
        root < 0
        or not path.byte_length()
        or "\x00" in path
        or path.byte_length() > 4096
        or path.startswith("/")
    ):
        return -22
    var parts = String(path).split("/")
    for part in parts:
        if not part.byte_length() or part.startswith(".") or "\\" in part:
            return -22
    # The caller retains the root through this synchronous walk. Only child
    # descriptors belong to the walk; open each before closing its parent.
    var current = root
    for i in range(len(parts)):
        var child = _open_at(current, parts[i], i + 1 < len(parts))
        if i:
            _ = close(current)
        if child < 0:
            return child
        current = child
    var error = file_info(current, info)
    if not error and info.kind == S_IFDIR:
        var index = _open_at(current, "index.html", False)
        _ = close(current)
        if index < 0:
            return index
        current = index
        error = file_info(current, info)
        info.index = True
    if error or info.kind != S_IFREG or info.size < 0:
        _ = close(current)
        return -error if error else -22
    return current
