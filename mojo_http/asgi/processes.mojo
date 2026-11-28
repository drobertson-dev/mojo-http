"""One process per core for the ASGI bridge, as `uvicorn --workers N` does.

`supervise(n)` runs the current program again `n` times, with
`MOJO_HTTP_ASGI_CHILD=1` in the environment, and waits for SIGTERM or
SIGINT. It passes that on to every child as one SIGTERM, so each drains as
usual, and returns once they have all exited. The children have their own
process group, so a terminal's Ctrl-C reaches only the supervisor, and a
child doesn't take it and the SIGTERM as two signals (which stops at once).

A child says it is serving, once its application has started, with a byte
on a pipe of its own (`child_ready`; the fd is in `MOJO_HTTP_ASGI_READY`).
One that exits after that (a crash, say) is replaced at once, as uvicorn
replaces a worker that dies; one that exits before it couldn't start (its
application doesn't import, its startup failed, the port is taken), and
would fail the same way again, so the supervisor stops the others and
raises, within 100 ms.

Each child is a complete server with its own CPython. They share the port
through SO_REUSEPORT (`ServerConfig.reuse_port`), and on Linux the kernel
spreads connections between them. The supervisor never loads Python.

A child is started with fork and then exec at once, which is safe in a
process that already has threads: between the two, the child only resets
its signal mask.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import alloc, Layout
from std.os import getenv, setenv
from std.sys import CompilationTarget, argv, stderr

from mojo_http.platform.signal import SIGINT, SIGTERM
from mojo_http.platform.socket import set_nonblocking
from mojo_http.platform.thread import spawn_thread

comptime CHILD_ENV = "MOJO_HTTP_ASGI_CHILD"
comptime READY_ENV = "MOJO_HTTP_ASGI_READY"
comptime _F_SETFD = c_int(2)
comptime _FD_CLOEXEC = c_int(1)
comptime _SIG_BLOCK = c_int(0 if CompilationTarget.is_linux() else 1)
comptime _SIG_SETMASK = c_int(2 if CompilationTarget.is_linux() else 3)
comptime _SIGUSR2 = c_int(12 if CompilationTarget.is_linux() else 31)
comptime _WNOHANG = 1


def is_child() -> Bool:
    return getenv(CHILD_ENV) == "1"


def child_ready() raises:
    """A child tells its supervisor it is serving (once; nothing outside a
    supervised child)."""
    var fd = getenv(READY_ENV)
    if fd.byte_length() == 0:
        return
    var one = UInt8(1)
    _ = external_call["write", Int](c_int(Int(fd)), Pointer(to=one), 1)
    _ = external_call["close", c_int](c_int(Int(fd)))
    _ = setenv(READY_ENV, "")


def _cstr(s: StringSpan) -> Int:
    var m = alloc(Layout[UInt8](count=s.byte_length() + 1))
    var p = m.unsafe_ptr()
    for i in range(s.byte_length()):
        p[unsafe_offset=i] = s.as_bytes()[i]
    p[unsafe_offset=s.byte_length()] = 0
    return Int(m^.unsafe_leak())


def _self_exe() raises -> String:
    """The running program's path."""
    var buf = List[UInt8](length=4096, fill=0)
    var n: Int
    comptime if CompilationTarget.is_linux():
        n = external_call["readlink", Int](_cstr("/proc/self/exe"), buf.unsafe_ptr(), 4095)
    else:
        var size = UInt32(4096)
        if external_call["_NSGetExecutablePath", c_int](buf.unsafe_ptr(), Pointer(to=size)) != 0:
            raise Error("mojo_http.asgi: _NSGetExecutablePath failed")
        n = 0
        while n < 4096 and buf[n] != 0:
            n += 1
    if n <= 0:
        raise Error("mojo_http.asgi: can't find the program's path")
    var out = String()
    for i in range(n):
        out += chr(Int(buf[i]))
    return out^


def _sigset(signals: List[Int]) -> List[UInt8]:
    var set = List[UInt8](length=128, fill=0)
    _ = external_call["sigemptyset", c_int](set.unsafe_ptr())
    for s in signals:
        _ = external_call["sigaddset", c_int](set.unsafe_ptr(), c_int(s))
    return set^


def supervise(n: Int) raises:
    """Run this program `n` more times as children and supervise them (see
    the module docs)."""
    var exe = _self_exe()
    var path = _cstr(exe)
    var args = argv()
    var vec = alloc(Layout[Int](count=len(args) + 1))
    for i in range(len(args)):
        vec.unsafe_ptr()[unsafe_offset=i] = _cstr(args[i])
    vec.unsafe_ptr()[unsafe_offset=len(args)] = 0
    var argv_addr = Int(vec^.unsafe_leak())
    _ = setenv(CHILD_ENV, "1")

    var waits = List[Int]()
    waits.append(SIGTERM)
    waits.append(SIGINT)
    waits.append(Int(_SIGUSR2))
    var set = _sigset(waits)
    var old = List[UInt8](length=128, fill=0)
    # (The same argument types as platform/signal.mojo's declaration.)
    _ = external_call["pthread_sigmask", c_int](_SIG_BLOCK, set.unsafe_ptr(), Int(old.unsafe_ptr()))

    var pids = List[Int]()
    var ready_fds = List[Int]()
    """The read end of each child's pipe; -1 once it has said it's serving."""
    for _ in range(n):
        var child = _spawn(path, argv_addr, old)
        pids.append(child[0])
        ready_fds.append(child[1])
    print("mojo_http: supervising", n, "server processes", flush=True)

    # This thread waits in sigwait throughout, so a stop signal reaches it
    # (both kernels try the main thread first; platform/signal.mojo). A
    # ticker wakes it with SIGUSR2, sent to this thread alone, to see which
    # servers are serving and which have exited (the module docs say what
    # follows). SIGCHLD can't do it: it may go to any thread, and is lost
    # there.
    var tick = alloc(Layout[_Ticker].single())
    tick.unsafe_ptr().unsafe_write(_Ticker(external_call["pthread_self", UInt64]()))
    var tick_addr = Int(tick^.unsafe_leak())
    var ticker = spawn_thread(_tick, tick_addr)
    var sig = c_int(0)
    var stopping = False
    var exited = -1
    while len(pids) > 0:
        _ = external_call["sigwait", c_int](set.unsafe_ptr(), Pointer(to=sig))
        for i in range(len(ready_fds)):
            ready_fds[i] = _read_ready(ready_fds[i])
        while True:
            var status = c_int(0)
            var pid = Int(external_call["waitpid", c_int](c_int(-1), Pointer(to=status), c_int(_WNOHANG)))
            if pid <= 0:
                break
            var served = False
            for i in range(len(pids)):
                if pids[i] == pid:
                    var left = _read_ready(ready_fds[i])  # it may have said so and then exited
                    served = left < 0
                    if left >= 0:
                        _ = external_call["close", c_int](c_int(left))
                    _ = pids.pop(i)
                    _ = ready_fds.pop(i)
                    break
            if stopping:
                continue
            if served:
                var child = _spawn(path, argv_addr, old)
                print(
                    "mojo_http: server process", pid, "exited", _how(Int(status)) + "; started another,", child[0],
                    file=stderr, flush=True,
                )
                pids.append(child[0])
                ready_fds.append(child[1])
            elif exited < 0:
                exited = Int(status)
        # A stop signal drains the servers left; a second one stops them at once.
        if sig != _SIGUSR2 or (exited >= 0 and not stopping):
            for pid in pids:
                _ = external_call["kill", c_int](c_int(pid), c_int(SIGTERM))
            stopping = True
    var t = Pointer[_Ticker, MutUntrackedOrigin](unsafe_from_address=tick_addr)
    t[].stop.store[ordering=Ordering.RELEASE](1)
    ticker.join()
    _ = old^
    if exited >= 0:
        raise Error("a server process exited " + _how(exited) + ", so the others were stopped")
    print("mojo_http: all server processes stopped", flush=True)


def _spawn(path: Int, argv_addr: Int, old: List[UInt8]) raises -> Tuple[Int, Int]:
    """Start a child: its pid, and the read end of the pipe it says it is
    serving on (nonblocking, and closed in later children)."""
    var fds = List[c_int](length=2, fill=c_int(-1))
    if external_call["pipe", c_int](fds.unsafe_ptr()) != 0:
        raise Error("mojo_http.asgi: pipe failed")
    _ = external_call["fcntl", c_int, num_fixed_args=2](fds[0], _F_SETFD, _FD_CLOEXEC)
    _ = set_nonblocking(fds[0])
    _ = setenv(READY_ENV, String(Int(fds[1])))
    var pid = Int(external_call["fork", c_int]())
    if pid == 0:
        # The child: a process group of its own, its parent's mask back,
        # then the program again.
        _ = external_call["setpgid", c_int](c_int(0), c_int(0))
        _ = external_call["pthread_sigmask", c_int](_SIG_SETMASK, old.unsafe_ptr(), Int(0))
        _ = external_call["execv", c_int](path, argv_addr)
        external_call["_exit", NoneType](c_int(127))
    _ = external_call["close", c_int](fds[1])
    if pid < 0:
        raise Error("mojo_http.asgi: fork failed")
    return (pid, Int(fds[0]))


def _read_ready(fd: Int) -> Int:
    """A child's pipe, read: -1 once it has said it is serving (the pipe
    closed), else `fd`."""
    if fd < 0:
        return fd
    var b = UInt8(0)
    if external_call["read", Int](c_int(fd), Pointer(to=b), 1) == 1:
        _ = external_call["close", c_int](c_int(fd))
        return -1
    return fd


struct _Ticker(Movable):
    """What the supervisor shares with its ticker thread."""

    var main: UInt64
    var stop: Atomic[Int]

    def __init__(out self, main: UInt64):
        self.main = main
        self.stop = Atomic[Int](0)


def _tick(arg: Int):
    """The ticker thread: wake the supervisor's thread every 100 ms."""
    var t = Pointer[_Ticker, MutUntrackedOrigin](unsafe_from_address=arg)
    while t[].stop.load[ordering=Ordering.ACQUIRE]() == 0:
        _ = external_call["usleep", c_int](UInt32(100_000))
        _ = external_call["pthread_kill", c_int](t[].main, _SIGUSR2)


def _how(status: Int) -> String:
    """A `waitpid` status, in words."""
    if status & 0x7F == 0:
        return "with status " + String((status >> 8) & 0xFF)
    return "on signal " + String(status & 0x7F)
