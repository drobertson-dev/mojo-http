"""Files for serving: open, stat, positional reads, canonical paths.

`struct stat` differs between the platforms: its size, and where the mode,
size and modification time sit. Each layout was checked with a C program:
macOS arm64, Linux arm64 (glibc 2.39), and Linux x86-64, where `st_nlink`
comes before a 4-byte mode at 24 and the struct is 144 bytes.
"""

from std.ffi import external_call, c_int, c_ssize_t
from std.sys.info import CompilationTarget, platform_map

comptime _O_RDONLY = c_int(0)
comptime _O_CLOEXEC = c_int(platform_map["O_CLOEXEC", linux=0x80000, macos=0x1000000]())
comptime _X86 = CompilationTarget.is_x86()
comptime _STAT_SIZE = 144 if _X86 else platform_map["STAT_SIZE", linux=128, macos=144]()
comptime _MODE_AT = 24 if _X86 else platform_map["MODE_AT", linux=16, macos=4]()
comptime _SIZE_AT = platform_map["SIZE_AT", linux=48, macos=96]()
comptime _MTIME_AT = platform_map["MTIME_AT", linux=88, macos=48]()
comptime _PATH_MAX = platform_map["PATH_MAX", linux=4096, macos=1024]()
comptime _S_IFMT = 0o170000
comptime S_IFDIR = 0o040000
comptime S_IFREG = 0o100000


@fieldwise_init
struct FileInfo(ImplicitlyCopyable, TrivialRegisterPassable):
    var size: Int
    var mtime: Int
    """Seconds since the epoch."""
    var kind: Int
    """S_IFREG, S_IFDIR, or another file type (S_IFMT bits)."""


def _cstr(path: StringSpan) -> List[UInt8]:
    var z = List[UInt8](capacity=path.byte_length() + 1)
    for b in path.as_bytes():
        z.append(b)
    z.append(0)
    return z^


def open_read(path: StringSpan) -> Int:
    """Open a file for reading: its fd, or -1."""
    var z = _cstr(path)
    var fd = external_call["open", c_int, num_fixed_args=2](z.unsafe_ptr(), _O_RDONLY | _O_CLOEXEC, c_int(0))
    _ = z^
    return Int(fd)


def file_info(fd: Int, mut info: FileInfo) -> Bool:
    """fstat(2) on an open file; False if it fails."""
    var buf = List[UInt8](length=_STAT_SIZE + 16, fill=0)
    var rc = external_call["fstat", c_int](c_int(fd), buf.unsafe_ptr())
    if rc != 0:
        return False
    var p = Int(buf.unsafe_ptr())
    var mode: Int
    comptime if _MODE_AT == 4:
        mode = Int(Pointer[UInt16, ImmUntrackedOrigin](unsafe_from_address=p + _MODE_AT)[])
    else:
        mode = Int(Pointer[UInt32, ImmUntrackedOrigin](unsafe_from_address=p + _MODE_AT)[])
    info = FileInfo(
        Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=p + _SIZE_AT)[],
        Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=p + _MTIME_AT)[],
        mode & _S_IFMT,
    )
    _ = buf^
    return True


def pread(fd: Int, buf: Int, n: Int, offset: Int) -> Int:
    """pread(2): bytes read (0 at the end), or -1."""
    var r = external_call["pread", c_ssize_t](
        c_int(fd), Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=buf), n.__mlir_index__(), offset
    )
    return Int(r)


def close_file(fd: Int):
    _ = external_call["close", c_int](c_int(fd))


def real_path(path: StringSpan) -> String:
    """realpath(3): the canonical absolute path (symlinks resolved), or
    empty if it doesn't exist."""
    var z = _cstr(path)
    var out = List[UInt8](length=_PATH_MAX + 1, fill=0)
    var r = external_call["realpath", Int](z.unsafe_ptr(), out.unsafe_ptr())
    _ = z^
    if r == 0:
        return String()
    var n = 0
    while n < _PATH_MAX and out[n] != 0:
        n += 1
    return String(unsafe_from_utf8=Span(out)[0:n])
