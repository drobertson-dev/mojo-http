"""Files for serving: open, stat, positional reads, canonical paths, and
directory listings.

`struct stat` differs between the platforms: its size, and where the mode,
size and modification time sit. Each layout was checked with a C program:
macOS arm64, Linux arm64 (glibc 2.39), and Linux x86-64, where `st_nlink`
comes before a 4-byte mode at 24 and the struct is 144 bytes. `struct
dirent` was checked the same way on macOS arm64 and Linux arm64 (glibc
2.39): `d_reclen` at 16 on both; macOS has `d_namlen` at 18 and the name at
21, glibc the name at 19 (glibc's x86-64 layout is the same, unchecked).
"""

from std.ffi import external_call, c_int, c_ssize_t
from std.memory import unsafe_memcpy
from std.sys.info import CompilationTarget, platform_map

comptime _O_RDONLY = c_int(0)
comptime _O_RDWR = c_int(2)
comptime _O_CREAT = c_int(platform_map["O_CREAT", linux=0o100, macos=0x200]())
comptime _O_EXCL = c_int(platform_map["O_EXCL", linux=0o200, macos=0x800]())
comptime _LOCK_EX = c_int(2)
comptime _LOCK_NB = c_int(4)
comptime _O_CLOEXEC = c_int(platform_map["O_CLOEXEC", linux=0x80000, macos=0x1000000]())
comptime _X86 = CompilationTarget.is_x86()
comptime _STAT_SIZE = 144 if _X86 else platform_map["STAT_SIZE", linux=128, macos=144]()
comptime _MODE_AT = 24 if _X86 else platform_map["MODE_AT", linux=16, macos=4]()
comptime _SIZE_AT = platform_map["SIZE_AT", linux=48, macos=96]()
comptime _MTIME_AT = platform_map["MTIME_AT", linux=88, macos=48]()
comptime _CTIME_AT = _MTIME_AT + 16
"""st_ctim follows st_mtim on all three."""
comptime _INO_AT = 8
"""st_ino: after a 64-bit st_dev on Linux, after st_dev, st_mode and
st_nlink (4 + 2 + 2) on macOS."""
comptime _PATH_MAX = platform_map["PATH_MAX", linux=4096, macos=1024]()
comptime _STAT_WORDS = (_STAT_SIZE + 16) // 8
"""A `struct stat` on the stack, as Ints for its alignment."""
comptime _DIRENT_RECLEN_AT = 16
comptime _DIRENT_NAME_AT = platform_map["DIRENT_NAME_AT", linux=19, macos=21]()
comptime _S_IFMT = 0o170000
comptime S_IFDIR = 0o040000
comptime S_IFREG = 0o100000
comptime S_IFSOCK = 0o140000


@fieldwise_init
struct FileInfo(ImplicitlyCopyable, TrivialRegisterPassable):
    var size: Int
    var mtime: Int
    """Seconds since the epoch."""
    var kind: Int
    """S_IFREG, S_IFDIR, or another file type (S_IFMT bits)."""
    var ino: Int
    var mtime_ns: Int
    """The modification time's nanoseconds."""
    var ctime: Int
    """The status change time, in nanoseconds since the epoch."""

    @staticmethod
    def empty() -> FileInfo:
        return FileInfo(0, 0, 0, 0, 0, 0)

    def same_file(self, other: Self) -> Bool:
        """The same file, unchanged: inode, size, and modification and
        status change times (to the nanosecond, as the file system keeps
        them). A file replaced by a rename has another inode; one written
        in place, another modification time; one put back with its old
        modification time (`cp -p`, `touch -r`), another change time."""
        return (
            self.ino == other.ino
            and self.size == other.size
            and self.mtime == other.mtime
            and self.mtime_ns == other.mtime_ns
            and self.ctime == other.ctime
            and self.kind == other.kind
        )


def _cstr(path: StringSpan) -> List[UInt8]:
    var z = List[UInt8](capacity=path.byte_length() + 1)
    for b in path.as_bytes():
        z.append(b)
    z.append(0)
    return z^


@always_inline
def _bytes_at(addr: Int) -> Pointer[UInt8, MutUntrackedOrigin]:
    """A byte pointer, the type the other calls of these functions pass (one
    symbol, one signature)."""
    return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)


@always_inline
def _put_cstr(path: StringSpan, dst: Int) -> Bool:
    """`path` and a NUL at `dst` (a _PATH_MAX buffer); False if it's too
    long to be a path at all."""
    var n = path.byte_length()
    if n >= _PATH_MAX:
        return False
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(path.unsafe_ptr())),
        count=n,
    )
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst + n)[] = 0
    return True


def open_read(path: StringSpan) -> Int:
    """Open a file for reading: its fd, or -1. The NUL-terminated path is
    on the stack, as in `path_info`."""
    var z = Array[UInt8, _PATH_MAX](uninitialized=True)
    if not _put_cstr(path, Int(z.unsafe_ptr())):
        return -1
    var fd = external_call["open", c_int, num_fixed_args=2](_bytes_at(Int(z.unsafe_ptr())), _O_RDONLY | _O_CLOEXEC, c_int(0))
    _ = z^
    return Int(fd)


comptime _F_GETPATH = c_int(50)
"""macOS: fcntl's command for an open file's path."""


def descriptor_under(fd: Int, root: StringSpan) -> Bool:
    """Whether the file the open descriptor `fd` refers to is `root` or
    somewhere beneath it, by the path the kernel has for the descriptor now
    (Linux: where /proc/self/fd/N leads; macOS: F_GETPATH). `root` is a
    canonical path (`real_path`). False too if that path can't be had (no
    /proc), and for an empty root.

    A name checked and then opened may be another file by the time it is
    opened: an entry swapped for a symlink in between. What a descriptor
    refers to can't be swapped, so this is asked of the descriptor, after
    the open and before anything is read from it. Nothing on the heap."""
    var rl = root.byte_length()
    if rl == 0 or fd < 0:
        return False
    var buf = Array[UInt8, _PATH_MAX](uninitialized=True)
    var at = Int(buf.unsafe_ptr())
    var n = -1
    comptime if CompilationTarget.is_linux():
        # "/proc/self/fd/" and the number, written without a String.
        var link = Array[UInt8, 40](uninitialized=True)
        var lp = Int(link.unsafe_ptr())
        var k = 0
        for b in "/proc/self/fd/".as_bytes():
            _bytes_at(lp)[unsafe_offset=k] = b
            k += 1
        var digits = 1
        var v = fd
        while v >= 10:
            v //= 10
            digits += 1
        v = fd
        for d in range(digits):
            _bytes_at(lp)[unsafe_offset=k + digits - 1 - d] = UInt8(48 + v % 10)
            v //= 10
        _bytes_at(lp)[unsafe_offset=k + digits] = 0
        n = external_call["readlink", Int](lp, _bytes_at(at), _PATH_MAX)
        _ = link^
    else:
        _bytes_at(at)[] = 0
        if Int(external_call["fcntl", c_int, num_fixed_args=2](c_int(fd), _F_GETPATH, _bytes_at(at))) == 0:
            n = 0
            while n < _PATH_MAX and _bytes_at(at)[unsafe_offset=n] != 0:
                n += 1
    # A path that filled the buffer may have been cut short: not taken.
    var under = n >= rl and n < _PATH_MAX
    if under:
        var r = root.unsafe_ptr()
        for i in range(rl):
            if _bytes_at(at)[unsafe_offset=i] != r[unsafe_offset=i]:
                under = False
                break
        # The root itself, or an entry beneath it ("/srv/www-old" is not
        # beneath "/srv/www"). A root of "/" holds everything.
        if under and n > rl and rl > 1 and _bytes_at(at)[unsafe_offset=rl] != UInt8(47):
            under = False
    _ = buf^
    return under


@always_inline
def _info_at(p: Int) -> FileInfo:
    """The fields of the `struct stat` at `p`."""
    var mode: Int
    comptime if _MODE_AT == 4:
        mode = Int(Pointer[UInt16, ImmUntrackedOrigin](unsafe_from_address=p + _MODE_AT)[])
    else:
        mode = Int(Pointer[UInt32, ImmUntrackedOrigin](unsafe_from_address=p + _MODE_AT)[])
    return FileInfo(
        Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=p + _SIZE_AT)[],
        Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=p + _MTIME_AT)[],
        mode & _S_IFMT,
        Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=p + _INO_AT)[],
        Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=p + _MTIME_AT + 8)[],
        Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=p + _CTIME_AT)[] * 1_000_000_000
        + Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=p + _CTIME_AT + 8)[],
    )


def file_info(fd: Int, mut info: FileInfo) -> Bool:
    """fstat(2) on an open file; False if it fails."""
    var buf = Array[Int, _STAT_WORDS](fill=0)
    var rc = external_call["fstat", c_int](c_int(fd), _bytes_at(Int(buf.unsafe_ptr())))
    if rc != 0:
        return False
    info = _info_at(Int(buf.unsafe_ptr()))
    _ = buf^  # alive while read (runtime finding R3)
    return True


def path_info(path: StringSpan, mut info: FileInfo) -> Bool:
    """stat(2) by path (symlinks followed); False if it fails. Nothing on
    the heap: the NUL-terminated path and the struct are on the stack
    (`Static` stats every file it serves, and its twins, per request)."""
    var z = Array[UInt8, _PATH_MAX](uninitialized=True)
    if not _put_cstr(path, Int(z.unsafe_ptr())):
        return False
    var buf = Array[Int, _STAT_WORDS](fill=0)
    var rc = external_call["stat", c_int](_bytes_at(Int(z.unsafe_ptr())), _bytes_at(Int(buf.unsafe_ptr())))
    _ = z^
    if rc != 0:
        return False
    info = _info_at(Int(buf.unsafe_ptr()))
    _ = buf^  # alive while read (runtime finding R3)
    return True


comptime _STAMP_CLOCK = c_int(platform_map["STAMP_CLOCK", linux=5, macos=0]())
"""The clock a file's times are taken from: CLOCK_REALTIME_COARSE on Linux
(the kernel stamps a file with the time of its last tick, not of the
write), CLOCK_REALTIME on macOS."""


def stamp_clock_ns() -> Int:
    """What a file written now would be stamped with at the earliest, in
    nanoseconds since the epoch: the wall clock as the kernel reads it for
    a file's times, which on Linux is as of its last tick (1 to 10 ms
    apart) and is read without a system call. Not a monotonic clock: a
    file's times aren't either, and are compared with this one. It goes
    back when the wall clock is set back. 0 if it can't be read."""
    var ts = Array[Int, 2](fill=0)
    if external_call["clock_gettime", c_int](_STAMP_CLOCK, ts.unsafe_ptr()) != 0:
        return 0
    return ts[0] * 1_000_000_000 + ts[1]


def open_lock_file(path: StringSpan) -> Int:
    """Open `path` for a lock (`try_lock`), made if it isn't there (mode
    0600, closed on exec): its fd, or -1."""
    var z = Array[UInt8, _PATH_MAX](uninitialized=True)
    if not _put_cstr(path, Int(z.unsafe_ptr())):
        return -1
    var fd = external_call["open", c_int, num_fixed_args=2](
        _bytes_at(Int(z.unsafe_ptr())), _O_RDWR | _O_CREAT | _O_CLOEXEC, c_int(0o600)
    )
    _ = z^
    return Int(fd)


def create_new_file(path: StringSpan) -> Int:
    """Make `path` and open it for reading and writing (mode 0600, closed on
    exec): its fd, or -1. The file is this call's or there is none: with
    anything at the name already, a symbolic link included, wherever it
    leads, the call fails and nothing is made (O_EXCL)."""
    var z = Array[UInt8, _PATH_MAX](uninitialized=True)
    if not _put_cstr(path, Int(z.unsafe_ptr())):
        return -1
    var fd = external_call["open", c_int, num_fixed_args=2](
        _bytes_at(Int(z.unsafe_ptr())), _O_RDWR | _O_CREAT | _O_EXCL | _O_CLOEXEC, c_int(0o600)
    )
    _ = z^
    return Int(fd)


def try_lock(fd: Int) -> Bool:
    """flock(2), exclusive, without waiting: False if another open file
    holds it (errno EWOULDBLOCK) or the call fails. The lock goes with the
    last descriptor of that open file, or the process."""
    return external_call["flock", c_int](c_int(fd), _LOCK_EX | _LOCK_NB) == 0


def link_info(path: StringSpan, mut info: FileInfo) -> Bool:
    """lstat(2): as `path_info`, of the name itself (a symbolic link isn't
    followed); False if it fails."""
    var z = Array[UInt8, _PATH_MAX](uninitialized=True)
    if not _put_cstr(path, Int(z.unsafe_ptr())):
        return False
    var buf = Array[Int, _STAT_WORDS](fill=0)
    var rc = external_call["lstat", c_int](_bytes_at(Int(z.unsafe_ptr())), _bytes_at(Int(buf.unsafe_ptr())))
    _ = z^
    if rc != 0:
        return False
    info = _info_at(Int(buf.unsafe_ptr()))
    _ = buf^  # alive while read (runtime finding R3)
    return True


def pread(fd: Int, buf: Int, n: Int, offset: Int) -> Int:
    """pread(2): bytes read (0 at the end), or -1."""
    var r = external_call["pread", c_ssize_t](
        c_int(fd), Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=buf), n.__mlir_index__(), offset
    )
    return Int(r)


def close_file(fd: Int):
    _ = external_call["close", c_int](c_int(fd))


def dup_fd(fd: Int) -> Int:
    """dup(2): another descriptor for the same open file (offsets don't
    matter to `pread`), or -1."""
    return Int(external_call["dup", c_int](c_int(fd)))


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



# --------------------------------------------------------------------------
# Watching directories (inotify; Linux)
# --------------------------------------------------------------------------

comptime _IN_NONBLOCK = 0x800
comptime _IN_CLOEXEC = 0x80000
comptime _WATCH_MASK = UInt32(
    0x2  # IN_MODIFY
    | 0x4  # IN_ATTRIB
    | 0x8  # IN_CLOSE_WRITE
    | 0x40  # IN_MOVED_FROM
    | 0x80  # IN_MOVED_TO
    | 0x100  # IN_CREATE
    | 0x200  # IN_DELETE
    | 0x400  # IN_DELETE_SELF
    | 0x800  # IN_MOVE_SELF
    | 0x01000000  # IN_ONLYDIR
)
"""Every change to a directory's entries, to the files in it (writes,
attributes) and to the directory itself."""
def _remote_fs(kind: Int) -> Bool:
    """A filesystem where a change can come from elsewhere than this
    kernel, which then never hears of it (no inotify event)."""
    return (
        kind == 0x6969  # NFS
        or kind == 0x517B  # SMB
        or kind == 0xFF534D42  # CIFS
        or kind == 0xFE534D42  # SMB2
        or kind == 0x65735546  # FUSE (virtiofs, sshfs, Docker Desktop's file sharing)
        or kind == 0x01021997  # 9P
        or kind == 0x00C36400  # Ceph
        or kind == 0x5346414F  # AFS
        or kind == 0x73757245  # Coda
        or kind == 0x0BD00BD0  # Lustre
        or kind == 0x01161970  # GFS2
        or kind == 0x7461636F  # OCFS2
        or kind == 0x47504653  # GPFS
    )


def watch_open() -> Int:
    """A nonblocking inotify instance for `watch_dir` and `watch_changed`:
    its fd, or -1 (not Linux, or refused: `max_user_instances`)."""
    comptime if CompilationTarget.is_linux():
        return Int(external_call["inotify_init1", c_int](c_int(_IN_NONBLOCK | _IN_CLOEXEC)))
    else:
        return -1


def watch_dir(fd: Int, path: StringSpan) -> Int:
    """Watch the directory at `path` (again: inotify keeps one watch per
    directory, and a new directory at the same path gets its own): the
    watch descriptor events name, or -1 if it can't be (not a directory,
    gone, or `max_user_watches` reached)."""
    comptime if CompilationTarget.is_linux():
        var z = Array[UInt8, _PATH_MAX](uninitialized=True)
        if not _put_cstr(path, Int(z.unsafe_ptr())):
            return -1
        var rc = external_call["inotify_add_watch", c_int](c_int(fd), _bytes_at(Int(z.unsafe_ptr())), _WATCH_MASK)
        _ = z^
        return Int(rc)
    else:
        return -1


comptime _FILE_WATCH_MASK = UInt32(
    0x2  # IN_MODIFY
    | 0x4  # IN_ATTRIB
    | 0x400  # IN_DELETE_SELF
    | 0x800  # IN_MOVE_SELF
)
"""Every change to a file itself, by whatever name: its bytes (written,
truncated), its attributes, and its links (one made, one removed)."""


def watch_file(fd: Int, path: StringSpan) -> Int:
    """Watch the file at `path` itself (symlinks followed): its inode,
    under every name it has or is given. A directory's watch hears a file
    changed by its name there; a write through another hard link, or such a
    link being made, is heard only here. The watch descriptor events name
    (the same one for the same file, however often asked), or -1 (not
    Linux, gone, or `max_user_watches` reached)."""
    comptime if CompilationTarget.is_linux():
        var z = Array[UInt8, _PATH_MAX](uninitialized=True)
        if not _put_cstr(path, Int(z.unsafe_ptr())):
            return -1
        var rc = external_call["inotify_add_watch", c_int](c_int(fd), _bytes_at(Int(z.unsafe_ptr())), _FILE_WATCH_MASK)
        _ = z^
        return Int(rc)
    else:
        return -1


def watch_remove(fd: Int, wd: Int):
    """Let go of the watch `wd` (nothing if the kernel already has: its
    file was deleted)."""
    comptime if CompilationTarget.is_linux():
        _ = external_call["inotify_rm_watch", c_int](c_int(fd), c_int(wd))


comptime IN_ISDIR = 0x40000000
comptime IN_IGNORED = 0x8000
"""The watch is gone (its directory deleted, or unmounted)."""
comptime IN_Q_OVERFLOW = 0x4000
"""Events were lost (wd -1)."""
comptime IN_SELF = 0x400 | 0x800 | IN_IGNORED
"""The watched directory itself was deleted or moved."""
comptime WATCH_EVENT_HEADER = 16
"""`struct inotify_event`: wd, mask, cookie and the name's length (4 bytes
each), then the name, NUL-padded to that length."""


def watch_read(fd: Int, dst: Int, room: Int) -> Int:
    """Read the watch's pending events (whole ones) into `dst`: how many
    bytes, 0 or less if there are none (EAGAIN). `room` of 4096 always fits
    one, name and all."""
    return Int(external_call["read", c_ssize_t](c_int(fd), _bytes_at(dst), room))


def watchable(path: StringSpan) -> Bool:
    """Whether every change to the files under `path` reaches this kernel's
    inotify: on Linux, and not on a network or FUSE filesystem (where
    another machine, or the FUSE daemon's host, can change them unseen)."""
    comptime if CompilationTarget.is_linux():
        var z = Array[UInt8, _PATH_MAX](uninitialized=True)
        if not _put_cstr(path, Int(z.unsafe_ptr())):
            return False
        var buf = Array[Int, 32](fill=0)  # struct statfs: 120 bytes; f_type first
        var rc = external_call["statfs", c_int](_bytes_at(Int(z.unsafe_ptr())), _bytes_at(Int(buf.unsafe_ptr())))
        _ = z^
        if rc != 0:
            return False
        var kind = buf[0] & 0xFFFFFFFF
        _ = buf^
        return not _remote_fs(kind)
    else:
        return False


def list_dir(path: StringSpan) raises -> List[String]:
    """The names in a directory, "." and ".." left out, in readdir(3)'s
    order; invalid UTF-8 becomes U+FFFD. For `std.os.listdir`, which copies
    a whole `struct dirent` (its name array at full size) out of each
    record, reading past the end of readdir's buffer when a short record
    ends it (AddressSanitizer reports it; finding R15). Here a name is read
    within its own record."""
    # Declared as the stdlib declares them, pointers in and out: a program
    # that also uses `std.os` would otherwise fail to link.
    var z = _cstr(path)
    var handle = external_call["opendir", OptionalPointer[NoneType, MutUntrackedOrigin]](z.unsafe_ptr())
    _ = z^
    if not handle:
        raise Error(String("can't list ", path))
    var dir = handle.value()
    var out = List[String]()
    while True:
        var record = external_call["readdir", OptionalPointer[NoneType, MutUntrackedOrigin]](dir)
        if not record:
            break
        var ent = Int(record.value())
        var name = ent + _DIRENT_NAME_AT
        var n: Int
        comptime if CompilationTarget.is_macos():
            n = Int(Pointer[UInt16, ImmUntrackedOrigin](unsafe_from_address=ent + 18)[])
        else:
            var room = Int(Pointer[UInt16, ImmUntrackedOrigin](unsafe_from_address=ent + _DIRENT_RECLEN_AT)[])
            room -= _DIRENT_NAME_AT
            n = 0
            while n < room and Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=name + n)[] != 0:
                n += 1
        var text = String(
            from_utf8_lossy=Span[UInt8, ImmUntrackedOrigin](
                unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=name), length=n
            )
        )
        if text != "." and text != "..":
            out.append(text^)
    _ = external_call["closedir", Int32](dir)
    return out^
