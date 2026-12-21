"""Nonblocking TCP on the runtime's I/O driver.

`TcpListener` and `TcpStream` are trivially copyable handles (so spawned tasks
can take them by value) to an `IoSource` owned by the executor. Ownership is
explicit: exactly one task should `close()` a stream. A handle carries the
source's generation, so using it after close is detected (ERR_CLOSED), never a
use-after-free.

Operations are awaitables returning plain result structs:

    var r = __await stream.read(buf, len)          # IoResult: n bytes, 0 = EOF
    var w = __await stream.write_all(buf, len)     # all bytes or an error
    var a = __await listener.accept()              # AcceptResult
    var c = __await connect("127.0.0.1", port)     # ConnectResult

Each is built from a `@no_inline` step function (see "Operation steps" in
runtime/io.mojo): the step tries the syscall and only registers a wait on
EAGAIN, so data that is already there never goes through the scheduler, and
the only value an awaitable keeps across its suspension is an Int status.
"""

from std.atomic import Atomic, Ordering
from std.ffi import _Global, c_int
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import abort, getenv
from std.sys.info import CompilationTarget

from mojo_http.platform.fs import FileInfo, S_IFSOCK, close_file, file_info, link_info, open_lock_file, try_lock
from mojo_http.platform.socket import (
    AF_INET,
    AF_INET6,
    AF_UNIX,
    EADDRINUSE,
    ECONNREFUSED,
    ECONNRESET,
    EAGAIN,
    EINPROGRESS,
    EINTR,
    IPPROTO_IPV6,
    IPV6_V6ONLY,
    Ipv6,
    SHUT_WR,
    SOL_SOCKET,
    SO_ERROR,
    SO_REUSEADDR,
    SO_REUSEPORT,
    SockAddrIn,
    SockAddrIn6,
    errno,
    parse_ipv4,
    parse_ipv6,
    prepare_stream_socket,
    set_nonblocking,
    sys_accept,
    sys_bind,
    sys_bind6,
    sys_bind_unix,
    sys_chmod,
    sys_close,
    sys_connect,
    sys_connect6,
    sys_connect_unix,
    sys_getpeername,
    sys_getsockname,
    sys_getsockopt_int,
    sys_listen,
    sys_recv,
    sys_send,
    sys_setsockopt_int,
    sys_shutdown,
    sys_socket,
    sys_unlink,
    unix_address,
)
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import ExecPtr, current_executor, exec_at
from mojo_http.runtime.io import (
    ERR_BAD_ADDRESS,
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    IO_PENDING,
    decode_error,
    errno_code,
    src_at,
)
from mojo_http.platform.clock import deadline_after, ms_to_ns
from mojo_http.runtime.io_wait import (
    io_begin_sleep,
    io_begin_wait,
    io_budget_yield,
    io_slot,
    io_wake_check,
)

comptime ECONNABORTED = 53 if CompilationTarget.is_macos() else 103


@fieldwise_init
struct IoResult(TrivialRegisterPassable, Writable):
    var n: Int
    """Bytes transferred (for writes: bytes written before any error)."""
    var err: Int
    """0 on success; a positive errno; or a negative ERR_* runtime code."""

    @always_inline
    def ok(self) -> Bool:
        return self.err == 0

    @always_inline
    def is_eof(self) -> Bool:
        """A successful read of zero bytes: the peer finished sending."""
        return self.err == 0 and self.n == 0

    def write_to(self, mut writer: Some[Writer]):
        if self.err == 0:
            writer.write("IoResult(n=", self.n, ")")
        else:
            writer.write("IoResult(n=", self.n, ", ", err_name(self.err), ")")


def err_name(err: Int) -> String:
    if err == ERR_CANCELLED:
        return "cancelled"
    if err == ERR_CLOSED:
        return "closed"
    if err == ERR_TIMED_OUT:
        return "timed out"
    if err == ERR_BAD_ADDRESS:
        return "bad address"
    return String("errno ", err)


@always_inline
def _valid(src: Int, gen: Int) -> Bool:
    if src == 0:
        return False
    var s = src_at(src)
    return s[].gen == gen and s[].open


# --------------------------------------------------------------------------
# Stream
# --------------------------------------------------------------------------


@fieldwise_init
struct TcpStream(TrivialRegisterPassable):
    var src: Int
    var gen: Int

    @always_inline
    def is_valid(self) -> Bool:
        if self.src == 0:
            return False
        var s = src_at(self.src)
        return s[].gen == self.gen and s[].open

    def fd(self) -> Int:
        return src_at(self.src)[].fd if self.is_valid() else -1

    def read(self, buf: Int, len: Int) -> Read:
        """Awaitable: read up to `len` bytes into `buf` (an address)."""
        return Read(self.src, self.gen, buf, len, -1)

    def read_until(self, buf: Int, len: Int, deadline_ns: Int) -> Read:
        """Like `read`, failing with ERR_TIMED_OUT at `deadline_ns`."""
        return Read(self.src, self.gen, buf, len, deadline_ns)

    def write_all(self, buf: Int, len: Int) -> WriteAll:
        """Awaitable: write all `len` bytes, suspending while the socket's
        send buffer is full."""
        return WriteAll(self.src, self.gen, buf, len, -1)

    def write_all_until(self, buf: Int, len: Int, deadline_ns: Int) -> WriteAll:
        return WriteAll(self.src, self.gen, buf, len, deadline_ns)

    def shutdown_write(self):
        """Send FIN: the peer reads EOF; we can still read. (Through io_uring,
        after the sends still queued: runtime/io.mojo.)"""
        if self.is_valid():
            var s = src_at(self.src)
            if s[].uring:
                exec_at(s[].executor)[].io.uring_shutdown(self.src)
            else:
                _ = sys_shutdown(Int32(s[].fd), SHUT_WR)

    def close(self):
        """Close the socket. Tasks blocked on it wake with ERR_CLOSED."""
        if not self.is_valid():
            return
        var ex = exec_at(src_at(self.src)[].executor)
        var woken = ex[].io.close(self.src)
        for tok in woken:
            _ = ex[].wake(tok, 1)

    def peer_port(self) -> Int:
        if not self.is_valid():
            return -1
        return sys_getpeername(Int32(src_at(self.src)[].fd)).port()

    def local_port(self) -> Int:
        if not self.is_valid():
            return -1
        return sys_getsockname(Int32(src_at(self.src)[].fd)).port()


@no_inline
def _read_step(src: Int, gen: Int, buf: Int, len: Int, deadline: Int, resumed: Bool) -> Int:
    """One read attempt: bytes read (0 = EOF), IO_PENDING, or an error code."""
    if not _valid(src, gen):
        return ERR_CLOSED
    var s = src_at(src)
    if resumed:
        var w = io_wake_check(s[].executor)
        if w != 0:
            return w
    elif io_budget_yield(s[].executor):
        return IO_PENDING
    while True:
        if not s[].readable:
            return io_begin_wait[False](src, deadline)
        var n = sys_recv(Int32(s[].fd), buf, len)
        if n >= 0:
            # A short read drained the socket: with edge-triggered
            # notification any later data raises a new event, so skip the
            # next recv's EAGAIN round trip. Never once the peer has hung up:
            # its FIN may already have been delivered in an earlier event, and
            # no further edge would come to report the pending EOF.
            if n > 0 and n < len and not s[].hup and not s[].err:
                s[].readable = False
            return n
        var e = errno()
        if e == EAGAIN:
            s[].readable = False
        elif e != EINTR:
            return errno_code(e)


@no_inline
def _read_result(code: Int) -> IoResult:
    if code >= 0:
        return IoResult(code, 0)
    return IoResult(0, decode_error(code))


struct Read:
    var src: Int
    var gen: Int
    var buf: Int
    var len: Int
    var deadline: Int

    def __init__(out self, src: Int, gen: Int, buf: Int, len: Int, deadline: Int):
        self.src = src
        self.gen = gen
        self.buf = buf
        self.len = len
        self.deadline = deadline

    @always_inline
    def __await__(self) -> IoResult:
        var code = _read_step(self.src, self.gen, self.buf, self.len, self.deadline, False)
        while code == IO_PENDING:
            suspend_into(io_slot(src_at(self.src)[].executor))
            code = _read_step(self.src, self.gen, self.buf, self.len, self.deadline, True)
        return _read_result(code)


@no_inline
def _write_step(src: Int, gen: Int, buf: Int, len: Int, deadline: Int, resumed: Bool) -> Int:
    """Send until all `len` bytes are out: total bytes, IO_PENDING or an
    error code. Progress is kept in the source (`w_done`), so one `write_all`
    at a time per stream."""
    if not _valid(src, gen):
        return ERR_CLOSED
    var s = src_at(src)
    if resumed:
        var w = io_wake_check(s[].executor)
        if w != 0:
            return w
    else:
        s[].w_done = 0
        if io_budget_yield(s[].executor):
            return IO_PENDING
    while True:
        if s[].w_done >= len:
            return s[].w_done
        if not s[].writable:
            return io_begin_wait[True](src, deadline)
        var want = len - s[].w_done
        var n = sys_send(Int32(s[].fd), buf + s[].w_done, want)
        if n >= 0:
            # A partial send means the send buffer is full: wait for
            # writability instead of trying again into EAGAIN. (Not after a
            # hang-up or error: the next send must report it, and no further
            # writability edge may come.)
            if n < want and not s[].hup and not s[].err:
                s[].writable = False
            s[].w_done += n
        else:
            var e = errno()
            if e == EAGAIN:
                s[].writable = False
            elif e != EINTR:
                return errno_code(e)


@no_inline
def _write_result(src: Int, gen: Int, code: Int) -> IoResult:
    if code >= 0:
        return IoResult(code, 0)
    var done = src_at(src)[].w_done if _valid(src, gen) else 0
    return IoResult(done, decode_error(code))


struct WriteAll:
    var src: Int
    var gen: Int
    var buf: Int
    var len: Int
    var deadline: Int

    def __init__(out self, src: Int, gen: Int, buf: Int, len: Int, deadline: Int):
        self.src = src
        self.gen = gen
        self.buf = buf
        self.len = len
        self.deadline = deadline

    @always_inline
    def __await__(self) -> IoResult:
        var code = _write_step(self.src, self.gen, self.buf, self.len, self.deadline, False)
        while code == IO_PENDING:
            suspend_into(io_slot(src_at(self.src)[].executor))
            code = _write_step(self.src, self.gen, self.buf, self.len, self.deadline, True)
        return _write_result(self.src, self.gen, code)


# --------------------------------------------------------------------------
# Listener
# --------------------------------------------------------------------------


@fieldwise_init
struct AcceptResult(TrivialRegisterPassable):
    var stream: TcpStream
    var err: Int

    @always_inline
    def ok(self) -> Bool:
        return self.err == 0


def _adopt_socket(fd: c_int, executor: Int, uring: Bool = False) -> TcpStream:
    """Make an accepted/connected fd nonblocking and register it (its I/O
    through the worker's io_uring if `uring`: runtime/io.mojo)."""
    if not prepare_stream_socket(fd):
        _ = sys_close(fd)
        return TcpStream(0, 0)
    var src = exec_at(executor)[].io.open_uring(Int(fd), executor) if uring else exec_at(executor)[].io.open(Int(fd), executor)
    if src == 0:
        _ = sys_close(fd)
        return TcpStream(0, 0)
    return TcpStream(src, src_at(src)[].gen)


def adopt_connection(fd: Int, executor: Int) -> TcpStream:
    """A connected socket that another worker accepted and has let go of (`IoDriver.release`),
    registered with this one as a connection of its own is; not valid, and the socket
    closed, if it couldn't be."""
    return _adopt_socket(c_int(fd), executor, exec_at(executor)[].io.uring_wanted)


comptime _IPV6 = -2
"""`Connect.ip` for an IPv6 address (in `Connect.v6`)."""


def _unbracket(host: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
    """An IPv6 literal without the brackets a URL puts around it."""
    var n = host.byte_length()
    var view = StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(host.unsafe_ptr())), length=n
        )
    )
    if n >= 2 and host.as_bytes()[0] == 91 and host.as_bytes()[n - 1] == 93:
        return view[byte = 1 : n - 1]
    return view


comptime LISTEN_FD_ENV = "MOJO_HTTP_LISTEN_FD"
"""A listening Unix-domain socket a process inherits, for `unix:` hosts:
its supervisor bound the path (`bind_unix`), and every child shares it."""


def unix_path(host: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
    """The path of a `unix:/absolute/path` host, else empty."""
    var n = host.byte_length()
    var view = StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(host.unsafe_ptr())), length=n
        )
    )
    if n > 5 and view.startswith("unix:"):
        return view[byte=5:n]
    return view[byte=0:0]


# A Unix socket's path is held, for as long as a server has it, by an flock on
# a file beside it (`PATH.lock`, as PostgreSQL keeps one beside its socket).
# Without it, two servers starting at once on a path with a stale socket file
# could each find nobody listening, and each remove the file and bind: both
# then believed they had the path, and one listened where nobody could reach
# it (a server bound but not yet listening refuses a connection too, so it
# could lose its file the same way). The lock file is removed at the stop,
# while still held; one a crashed server left holds nothing and is reused.
comptime UNIX_LOCK_SUFFIX = ".lock"


struct _UnixHeld(Movable):
    """The Unix socket paths this process holds: each one's lock file's
    descriptor, and the socket file's inode as bound (for `unbind_unix`)."""

    var busy: Atomic[Int]
    var paths: List[String]
    var locks: List[Int]
    var inos: List[Int]

    def __init__(out self):
        self.busy = Atomic[Int](0)
        self.paths = List[String]()
        self.locks = List[Int]()
        self.inos = List[Int]()


def _no_unix_held() -> _UnixHeld:
    return _UnixHeld()


@no_inline
def _unix_held() -> Pointer[_UnixHeld, MutUntrackedOrigin]:
    try:
        return _Global["mojo_http.unix_held", _no_unix_held].get_or_create_ptr()
    except:
        abort("mojo_http: no room for the Unix socket table")


def _held_enter(h: Pointer[_UnixHeld, MutUntrackedOrigin]):
    while True:
        var expected = 0
        if h[].busy.compare_exchange[success_ordering=Ordering.acquire, failure_ordering=Ordering.relaxed](expected, 1):
            return


def _held_leave(h: Pointer[_UnixHeld, MutUntrackedOrigin]):
    h[].busy.store[ordering=Ordering.release](0)


def _take_unix_lock(path: StringSpan, lock_path: StringSpan) raises -> Int:
    """The lock on `path` (its lock file's descriptor), or an error if a
    server holds it. A holder that stops removes the file it locked: one
    opened just before that is locked in vain, so the file locked must
    still be the one at `lock_path`."""
    for _ in range(100):
        var fd = open_lock_file(lock_path)
        if fd < 0:
            raise Error("couldn't open ", lock_path, " (errno ", errno(), ")")
        if not try_lock(fd):
            var e = errno()
            close_file(fd)
            if e == EAGAIN:
                raise Error("a server is already listening on ", path, " (", lock_path, " is held)")
            raise Error("couldn't lock ", lock_path, " (errno ", e, ")")
        var mine = FileInfo(0, 0, 0, 0, 0, 0)
        var there = FileInfo(0, 0, 0, 0, 0, 0)
        if file_info(fd, mine) and link_info(lock_path, there) and mine.ino == there.ino:
            return fd
        close_file(fd)
    raise Error("couldn't lock ", lock_path, ": it kept being replaced")


def _release_unix_lock(lock_path: StringSpan, fd: Int):
    _ = sys_unlink(lock_path)  # (held still: nobody locks it in between)
    close_file(fd)


@no_inline
def bind_unix(path: StringSpan, backlog: Int) raises -> c_int:
    """A listening Unix-domain socket on `path`, an absolute path, mode 0666
    (as uvicorn's). A socket file nothing listens on any more is replaced;
    one in use is an error, and so is anything at `path` that isn't a
    socket (a file, a directory, a link): it is left as it was. The path is
    held (`PATH.lock`, above) until `unbind_unix`, which the caller calls
    when done: a second server is refused even before the first listens.
    Blocking: `_listen_socket` makes it nonblocking where it's used."""
    if not path.startswith("/"):
        raise Error("a Unix socket's path must be absolute: ", path)
    var addr = List[UInt8]()
    var n = unix_address(path, addr)
    if n < 0:
        raise Error("a Unix socket's path is too long: ", path)
    var lock_path = String(path, UNIX_LOCK_SUFFIX)
    var lock = _take_unix_lock(path, lock_path)
    var fd: c_int
    try:
        fd = _bind_unix_held(path, addr, n, backlog)
    except e:
        _release_unix_lock(lock_path, lock)
        raise e^
    var made = FileInfo(0, 0, 0, 0, 0, 0)
    var ino = made.ino if link_info(path, made) else -1
    var h = _unix_held()
    _held_enter(h)
    h[].paths.append(String(path))
    h[].locks.append(lock)
    h[].inos.append(ino)
    _held_leave(h)
    return fd


def _bind_unix_held(path: StringSpan, addr: List[UInt8], n: Int, backlog: Int) raises -> c_int:
    """`bind_unix`'s work, with the path's lock held: no other server
    taking it in the same way can be part way through starting."""
    var fd = sys_socket(AF_UNIX)
    if fd < 0:
        raise Error("socket() failed: errno ", errno())
    var rc = sys_bind_unix(fd, addr, n)
    if rc != 0 and errno() == EADDRINUSE:
        # Something is there. Only a socket that refuses a connection (a
        # server that stopped without removing it) is this call's to remove.
        var what = FileInfo(0, 0, 0, 0, 0, 0)
        if not link_info(path, what) or what.kind != S_IFSOCK:
            _ = sys_close(fd)
            raise Error(path, " exists and isn't a socket: not replaced")
        var probe = sys_socket(AF_UNIX)
        if probe < 0:
            _ = sys_close(fd)
            raise Error("bind(", path, ") failed: the address is in use, and it couldn't be asked whether a server is there")
        var answer = sys_connect_unix(probe, addr, n)
        var why = errno()
        _ = sys_close(probe)
        if answer == 0:
            _ = sys_close(fd)
            raise Error("a server is already listening on ", path)
        if why != ECONNREFUSED:
            _ = sys_close(fd)
            raise Error("bind(", path, ") failed: the address is in use (asking it gave errno ", why, ")")
        _ = sys_unlink(path)
        rc = sys_bind_unix(fd, addr, n)
    if rc != 0:
        var e = errno()
        _ = sys_close(fd)
        raise Error("bind(", path, ") failed: errno ", e)
    _ = sys_chmod(path, 0o666)
    if sys_listen(fd, backlog) != 0:
        var e = errno()
        _ = sys_close(fd)
        _ = sys_unlink(path)
        raise Error("listen() failed: errno ", e)
    return fd


def unbind_unix(path: StringSpan):
    """Remove the socket file `bind_unix` made, and let go of the path. A
    file there now that isn't the one it made (removed, and another bound
    in its place by something that doesn't take the lock) is left alone.
    Nothing, for a path this process doesn't hold."""
    var h = _unix_held()
    var lock = -1
    var ino = -1
    _held_enter(h)
    for i in range(len(h[].paths)):
        if h[].paths[i] == path:
            lock = h[].locks[i]
            ino = h[].inos[i]
            _ = h[].paths.pop(i)
            _ = h[].locks.pop(i)
            _ = h[].inos.pop(i)
            break
    _held_leave(h)
    if lock < 0:
        return
    var there = FileInfo(0, 0, 0, 0, 0, 0)
    if link_info(path, there) and there.kind == S_IFSOCK and there.ino == ino:
        _ = sys_unlink(path)
    _release_unix_lock(String(path, UNIX_LOCK_SUFFIX), lock)


@no_inline
def _listen_socket(
    host: StringSpan, port: Int, backlog: Int, reuse_port: Bool
) raises -> c_int:
    """A bound, listening, nonblocking socket (not registered): IPv4 for a
    dotted quad or `localhost`, IPv6 for an IPv6 literal (brackets
    optional), Unix-domain for `unix:/absolute/path` (`port` ignored; the
    one in `LISTEN_FD_ENV` if the process inherited it). On `::` IPv4
    clients connect too, as IPv4-mapped peers."""
    var path = unix_path(host)
    if path.byte_length() > 0:
        var inherited = getenv(LISTEN_FD_ENV)
        var ufd = c_int(Int(inherited)) if inherited.byte_length() > 0 else bind_unix(path, backlog)
        if not set_nonblocking(ufd):
            _ = sys_close(ufd)
            raise Error("fcntl(O_NONBLOCK) failed")
        return ufd
    var v6 = Ipv6(0, 0)
    var six = parse_ipv6(_unbracket(host), v6)
    var ip = -1 if six else parse_ipv4(host)
    if not six and ip < 0:
        raise Error("invalid IP address: ", host)
    var fd = sys_socket(AF_INET6 if six else AF_INET)
    if fd < 0:
        raise Error("socket() failed: errno ", errno())
    _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_REUSEADDR, 1)
    if reuse_port:
        _ = sys_setsockopt_int(fd, SOL_SOCKET, SO_REUSEPORT, 1)
    if six:
        _ = sys_setsockopt_int(fd, IPPROTO_IPV6, IPV6_V6ONLY, 0)
    var bound = sys_bind6(fd, SockAddrIn6.ipv6(v6, port)) if six else sys_bind(fd, SockAddrIn.ipv4(UInt32(ip), port))
    if bound != 0:
        var e = errno()
        _ = sys_close(fd)
        raise Error("bind(", host, ":", port, ") failed: errno ", e)
    if sys_listen(fd, backlog) != 0:
        var e = errno()
        _ = sys_close(fd)
        raise Error("listen() failed: errno ", e)
    if not set_nonblocking(fd):
        _ = sys_close(fd)
        raise Error("fcntl(O_NONBLOCK) failed")
    return fd


@fieldwise_init
struct SharedListener(TrivialRegisterPassable):
    """A listening socket shared by several workers.

    Create it once, then have each worker `attach()` it to its own executor:
    every worker's poller watches the same fd and whichever worker's accept
    wins gets the connection (the others see EAGAIN and wait again). A worker
    closing its attached `TcpListener` only detaches it; `close()` the shared
    listener after all workers are done.
    """

    var fd: Int

    @staticmethod
    @no_inline
    def bind(host: StringSpan, port: Int, backlog: Int = 1024, reuse_port: Bool = False) raises -> SharedListener:
        return SharedListener(Int(_listen_socket(host, port, backlog, reuse_port)))

    def local_port(self) -> Int:
        """The port; 0 for a Unix-domain socket."""
        var a = sys_getsockname(Int32(self.fd))
        return 0 if a.family() == Int(AF_UNIX) else a.port()

    @no_inline
    def attach(self) -> TcpListener:
        """Register on the running executor. TcpListener(0, 0) on failure."""
        var ex = current_executor()
        var src = ex[].io.open(self.fd, Int(ex), want_write=False, borrowed=True)
        if src == 0:
            return TcpListener(0, 0)
        return TcpListener(src, src_at(src)[].gen)

    def close(self):
        _ = sys_close(Int32(self.fd))


@fieldwise_init
struct TcpListener(TrivialRegisterPassable):
    var src: Int
    var gen: Int

    @staticmethod
    @no_inline
    def bind(
        host: StringSpan, port: Int, backlog: Int = 1024, reuse_port: Bool = False
    ) raises -> TcpListener:
        """Listen on `host:port` (IPv4; port 0 = any) on the running executor.
        """
        return TcpListener.bind_on(current_executor(), host, port, backlog, reuse_port)

    @staticmethod
    @no_inline
    def bind_on(
        ex: ExecPtr,
        host: StringSpan,
        port: Int,
        backlog: Int = 1024,
        reuse_port: Bool = False,
    ) raises -> TcpListener:
        var fd = _listen_socket(host, port, backlog, reuse_port)
        var src = ex[].io.open(Int(fd), Int(ex), want_write=False)
        if src == 0:
            _ = sys_close(fd)
            raise Error("poller registration failed")
        return TcpListener(src, src_at(src)[].gen)

    def local_port(self) -> Int:
        """The port; 0 for a Unix-domain socket."""
        var a = sys_getsockname(Int32(src_at(self.src)[].fd))
        return 0 if a.family() == Int(AF_UNIX) else a.port()

    def accept(self) -> Accept:
        """Awaitable: the next connection (registered on this executor)."""
        return Accept(self.src, self.gen)

    def close(self):
        var s = src_at(self.src)
        if s[].gen != self.gen or not s[].open:
            return
        var ex = exec_at(s[].executor)
        var woken = ex[].io.close(self.src)
        for tok in woken:
            _ = ex[].wake(tok, 1)


@no_inline
def _accept_step(src: Int, gen: Int, resumed: Bool) -> Int:
    """One accept attempt: the new connection's source address (> 0),
    IO_PENDING, or an error code."""
    if not _valid(src, gen):
        return ERR_CLOSED
    var s = src_at(src)
    if resumed:
        var w = io_wake_check(s[].executor)
        if w != 0:
            return w
    elif io_budget_yield(s[].executor):
        return IO_PENDING
    while True:
        if not s[].readable:
            return io_begin_wait[False](src, -1)
        var peer = SockAddrIn6(0, 0, 0, 0, 0, 0)
        var fd = sys_accept(Int32(s[].fd), peer)
        if fd >= 0:
            var st = _adopt_socket(fd, s[].executor, exec_at(s[].executor)[].io.uring_wanted)
            if st.src == 0:
                return ERR_CLOSED
            var a = src_at(st.src)
            if peer.family() == Int(AF_UNIX):
                pass  # no address: peer stays 0 (unknown)
            elif peer.family() == Int(AF_INET6):
                var addr = peer.address()
                var v4 = addr.mapped_ipv4()
                if v4 >= 0:
                    a[].peer = (v4 << 16) | peer.port()
                else:
                    a[].peer = peer.port()
                    a[].peer6 = addr
            else:
                a[].peer = (Int(peer.ipv4_host_order()) << 16) | peer.port()
            return st.src
        var e = errno()
        if e == EAGAIN:
            s[].readable = False
        elif e != EINTR and e != ECONNABORTED:
            # EMFILE/ENFILE/ENOBUFS...: report; callers should back off.
            return errno_code(e)


@no_inline
def _accept_result(code: Int) -> AcceptResult:
    if code > 0:
        return AcceptResult(TcpStream(code, src_at(code)[].gen), 0)
    return AcceptResult(TcpStream(0, 0), decode_error(code))


struct Accept:
    var src: Int
    var gen: Int

    def __init__(out self, src: Int, gen: Int):
        self.src = src
        self.gen = gen

    @always_inline
    def __await__(self) -> AcceptResult:
        var code = _accept_step(self.src, self.gen, False)
        while code == IO_PENDING:
            suspend_into(io_slot(src_at(self.src)[].executor))
            code = _accept_step(self.src, self.gen, True)
        return _accept_result(code)


# --------------------------------------------------------------------------
# Connect
# --------------------------------------------------------------------------


@fieldwise_init
struct ConnectResult(TrivialRegisterPassable):
    var stream: TcpStream
    var err: Int

    @always_inline
    def ok(self) -> Bool:
        return self.err == 0


@no_inline
def _start_connect(ip: Int, v6: Ipv6, port: Int, executor: Int) -> Int:
    """Create a socket, start connecting and register it. Returns the source
    address (> 0; `connecting` set if still in progress) or an error code.
    `ip` is IPv4, or `_IPV6` for `v6`."""
    if ip < 0 and ip != _IPV6:
        return ERR_BAD_ADDRESS
    var fd = sys_socket(AF_INET6 if ip == _IPV6 else AF_INET)
    if fd < 0:
        return errno_code(errno())
    if not prepare_stream_socket(fd):
        var e = errno()
        _ = sys_close(fd)
        return errno_code(e)
    # Start connecting before registering: kqueue rejects write interest on a
    # socket that is neither connected nor connecting.
    var rc = sys_connect6(fd, SockAddrIn6.ipv6(v6, port)) if ip == _IPV6 else sys_connect(fd, SockAddrIn.ipv4(UInt32(ip), port))
    var e = 0 if rc == 0 else errno()
    if rc != 0 and e != EINPROGRESS and e != EINTR:
        _ = sys_close(fd)
        return errno_code(e)
    var src = exec_at(executor)[].io.open(Int(fd), executor)
    if src == 0:
        _ = sys_close(fd)
        return ERR_CLOSED
    if rc != 0:
        src_at(src)[].connecting = True
        src_at(src)[].writable = False
    return src


@always_inline
def _retryable_connect_error(code: Int) -> Bool:
    # A full listen backlog shows up as a reset (macOS) or a refusal.
    var e = decode_error(code)
    return e == ECONNREFUSED or e == ECONNRESET


struct _ConnectOp(Movable):
    """Connect state, heap-allocated per connect so the awaitable itself only
    holds this address and a status code across suspensions."""

    var ip: Int
    var v6: Ipv6
    var port: Int
    var executor: Int
    var deadline: Int
    var attempts_left: Int
    var retry_delay_ns: Int
    var src: Int
    var phase: Int  # 0 = start an attempt, 1 = connecting, 2 = retry back-off

    def __init__(
        out self,
        ip: Int,
        v6: Ipv6,
        port: Int,
        executor: Int,
        deadline: Int,
        attempts: Int,
        retry_delay_ns: Int,
    ):
        self.ip = ip
        self.v6 = v6
        self.port = port
        self.executor = executor
        self.deadline = deadline
        self.attempts_left = attempts if attempts > 0 else 1
        self.retry_delay_ns = retry_delay_ns
        self.src = 0
        self.phase = 0


comptime _OpPtr = Pointer[_ConnectOp, MutUntrackedOrigin]


@no_inline
def _connect_op_new(
    ip: Int, v6: Ipv6, port: Int, executor: Int, deadline: Int, attempts: Int, delay_ns: Int
) -> Int:
    var a = alloc(Layout[_ConnectOp].single())
    a.unsafe_ptr().unsafe_write(
        _ConnectOp(ip, v6, port, executor, deadline, attempts, delay_ns)
    )
    return Int(a^.unsafe_leak())


@no_inline
def _connect_retry_or_fail(op: _OpPtr, code: Int) -> Int:
    """A connect attempt failed with `code`: back off and retry if allowed."""
    if _retryable_connect_error(code) and op[].attempts_left > 1:
        op[].attempts_left -= 1
        op[].phase = 2
        var ex = exec_at(op[].executor)
        return io_begin_sleep(op[].executor, deadline_after(ex[].now(), op[].retry_delay_ns))
    return code


@no_inline
def _connect_step(op_addr: Int, resumed: Bool) -> Int:
    """Advance the connect: the connected source (> 0), IO_PENDING, or an
    error code. Failed sockets are closed here."""
    var op = _OpPtr(unsafe_from_address=op_addr)
    if resumed:
        var w = io_wake_check(op[].executor)
        if w == ERR_TIMED_OUT and op[].phase == 2:
            op[].phase = 0  # back-off elapsed
        elif w != 0:
            if op[].src != 0:
                TcpStream(op[].src, src_at(op[].src)[].gen).close()
                op[].src = 0
            return w
    while True:
        if op[].phase == 0:
            if op[].deadline >= 0 and op[].deadline <= exec_at(op[].executor)[].now():
                return ERR_TIMED_OUT
            var r = _start_connect(op[].ip, op[].v6, op[].port, op[].executor)
            if r < 0:
                return _connect_retry_or_fail(op, r)
            op[].src = r
            if not src_at(r)[].connecting:
                return r
            op[].phase = 1
        elif op[].phase == 1:
            var s = src_at(op[].src)
            if not s[].writable:
                var w = io_begin_wait[True](op[].src, op[].deadline)
                if w != IO_PENDING:
                    TcpStream(op[].src, s[].gen).close()
                    op[].src = 0
                return w
            var so_err = sys_getsockopt_int(Int32(s[].fd), SOL_SOCKET, SO_ERROR)
            if so_err == 0:
                s[].connecting = False
                return op[].src
            TcpStream(op[].src, s[].gen).close()
            op[].src = 0
            if so_err < 0:
                return errno_code(-so_err)
            return _connect_retry_or_fail(op, errno_code(so_err))
        else:
            return IO_PENDING  # still backing off (spurious resume)


@no_inline
def _connect_finish(op_addr: Int, code: Int) -> ConnectResult:
    var p = _OpPtr(unsafe_from_address=op_addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_ConnectOp].single()))
    if code > 0:
        return ConnectResult(TcpStream(code, src_at(code)[].gen), 0)
    return ConnectResult(TcpStream(0, 0), decode_error(code))


struct Connect:
    var ip: Int
    """IPv4, `_IPV6` for `v6`, or -1 for an address that didn't parse."""
    var v6: Ipv6
    var port: Int
    var executor: Int
    var deadline: Int
    var attempts: Int
    var retry_delay_ns: Int

    def __init__(
        out self,
        ip: Int,
        v6: Ipv6,
        port: Int,
        executor: Int,
        deadline: Int,
        attempts: Int,
        retry_delay_ns: Int,
    ):
        self.ip = ip
        self.v6 = v6
        self.port = port
        self.executor = executor
        self.deadline = deadline
        self.attempts = attempts
        self.retry_delay_ns = retry_delay_ns

    @always_inline
    def __await__(self) -> ConnectResult:
        var op = _connect_op_new(
            self.ip, self.v6, self.port, self.executor, self.deadline, self.attempts, self.retry_delay_ns
        )
        var code = _connect_step(op, False)
        while code == IO_PENDING:
            suspend_into(io_slot(self.executor))
            code = _connect_step(op, True)
        return _connect_finish(op, code)


def connect_address(ip: Int, v6: Ipv6, port: Int, deadline_ns: Int = -1) -> Connect:
    """Awaitable: `connect` to an address already parsed or resolved: an
    IPv4 address (host order), or `IPV6` with `v6`."""
    return Connect(ip, v6, port, Int(current_executor()), deadline_ns, 1, 0)


comptime IPV6 = _IPV6
"""`connect_address`'s `ip` for an IPv6 address."""


def connect(
    host: StringSpan,
    port: Int,
    deadline_ns: Int = -1,
    attempts: Int = 1,
    retry_delay_ms: Int = 2,
) -> Connect:
    """Awaitable: open a TCP connection on the running executor.

    With `attempts > 1`, refused/reset attempts (e.g. a full listen backlog)
    are retried after `retry_delay_ms`. Prefer this over a retry loop in the
    caller: on Mojo 1.1.0 and 1.2.0 a struct result reassigned inside a suspending loop
    can come back corrupted (probes/repros/r01). `host` is IPv4 (or
    `localhost`) or IPv6 (brackets optional)."""
    var v6 = Ipv6(0, 0)
    var ip = _IPV6 if parse_ipv6(_unbracket(host), v6) else parse_ipv4(host)
    return Connect(
        ip,
        v6,
        port,
        Int(current_executor()),
        deadline_ns,
        attempts,
        ms_to_ns(retry_delay_ms),
    )
