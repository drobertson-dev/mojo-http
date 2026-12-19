"""How much memory the process's container holds, as the kernel counts it: what the
server's memory budget (`ServerConfig.memory_budget`) is compared with.

A server can add up its own buffers, and still be killed for memory it never saw: the
kernel's socket buffers for its connections are charged to it, other processes share its
container, and a handler's own allocations are nobody's buffer. So the figure used is the
kernel's.

On Linux with cgroup v2, the cgroup the process is in or one above it: the one with the
smallest limit (`memory.max`), if that is less than the machine has. `used()` is that
cgroup's `memory.current`: one read of a dozen bytes, cheap enough to repeat many times a
second. It counts the page cache, which the kernel gives up when asked, so a caller that
finds it past a mark asks `held()`: what `memory.stat` says cannot be given up (`anon`,
`kernel`, `sock`, `shmem`). The limit is read once, when the gauge is made.

With no limit anywhere above the process, the machine is the limit: `limit` is its
physical memory, and `used()` and `held()` are the process's own resident set less the
pages it shares, since the rest of the machine is not its to answer for.

Where neither can be read (macOS; a Linux without cgroup v2 mounted and without `/proc`),
`limit` is 0 and there is nothing to compare.
"""

from std.ffi import c_int, external_call

from .fs import close_file, open_read, pread

comptime _ROOT = "/sys/fs/cgroup"
comptime _BUF = 2048
"""More than `memory.stat`'s lines down to `sock`, and than any one-line file read here."""
comptime _SC_PAGESIZE = 30


def _digits(p: Int, n: Int, at: Int) -> Int:
    """The decimal number that starts at byte `at`, or -1 if none does."""
    var i = at
    var v = 0
    while i < n:
        var c = Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + i)[])
        if c < 48 or c > 57:
            break
        v = v * 10 + (c - 48)
        i += 1
    return v if i > at else -1


def _starts(p: Int, n: Int, at: Int, word: StringSpan) -> Bool:
    var m = word.byte_length()
    if at + m > n:
        return False
    var w = Int(word.unsafe_ptr())
    for k in range(m):
        if (
            Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + at + k)[]
            != Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=w + k)[]
        ):
            return False
    return True


def stat_line(p: Int, n: Int, word: StringSpan) -> Int:
    """The number on the line of a cgroup's `memory.stat` (the `n` bytes at `p`) that
    begins with `word` (the name and its space), or 0."""
    var at = 0
    while at < n:
        if _starts(p, n, at, word):
            return max(_digits(p, n, at + word.byte_length()), 0)
        while at < n and Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + at)[] != UInt8(10):
            at += 1
        at += 1
    return 0


def stat_sum(p: Int, n: Int) -> Int:
    """`anon` + `kernel` + `sock` + `shmem` of a cgroup's `memory.stat`, the `n` bytes at
    `p`: what the cgroup holds that the kernel cannot reclaim. (`kernel` does not include
    `sock`; `shmem` is tmpfs, a container's /tmp and /dev/shm often, which is counted
    under `file` and without swap is as fixed as `anon`.)"""
    return stat_line(p, n, "anon ") + stat_line(p, n, "kernel ") + stat_line(p, n, "sock ") + stat_line(p, n, "shmem ")


def _read(path: StringSpan, mut buf: List[UInt8]) -> Int:
    """The first bytes of a small file into `buf`: how many, or -1."""
    var fd = open_read(path)
    if fd < 0:
        return -1
    var n = pread(fd, Int(buf.unsafe_ptr()), _BUF, 0)
    close_file(fd)
    return n


def _cgroup_dir(mut buf: List[UInt8]) -> String:
    """The process's cgroup v2 directory, from the `0::` line of /proc/self/cgroup (inside
    a container with its own cgroup namespace that line is `0::/`, the mount's root)."""
    var n = _read("/proc/self/cgroup", buf)
    var p = Int(buf.unsafe_ptr())
    var at = 0
    while n > 0 and at < n:
        var end = at
        while end < n and buf[end] != UInt8(10):
            end += 1
        if _starts(p, n, at, "0::/"):
            var path = String(unsafe_from_utf8=Span(unsafe_ptr=buf.unsafe_ptr().unsafe_offset(at + 3), length=end - at - 3))
            if path == "/":
                return String(_ROOT)
            return String(_ROOT, path)
        at = end + 1
    return String(_ROOT)


def automatic_budget(limit: Int, machine: Bool, base: Int = 0) -> Int:
    """The budget of a server that was given none, under a limit of `limit` bytes of which
    `base` were held before it had a connection: the limit less a reserve, taken from the
    rest. A cgroup's reserve is a quarter of that rest (the comparison is with everything
    in the cgroup, the kernel's share included); the machine's is half of it (the
    comparison is with this process alone, and the machine has other uses).

    The quarter is room for what arrives between one look and the next and for what a
    shed takes to give back: a flood fills a gigabyte a second through each worker. Where
    the rest is small a quarter of it is too little room for that, so the room is 256 MiB
    there, and never more than half of the rest.

    `base` is what no connection holds, and closing none gives back: the application's
    code and data as it began to serve, a model it loaded, other processes in the
    container. The rest is what the server's connections can come to hold, and the
    reserve is kept out of that. Worked out from the limit alone, the budget of an
    application that fills three quarters of its container would be passed before its
    first request, and every large request after it closed for memory it does not hold."""
    var rest = max(limit - max(base, 0), 0)
    if machine:
        return limit - rest + rest // 2
    return limit - max(rest // 4, min(256 * 1024 * 1024, rest // 2))


struct MemoryGauge(Movable):
    var limit: Int
    """The cgroup's limit, or the machine's physical memory, in bytes; 0 if unknown."""
    var machine: Bool
    """No cgroup above the process has a limit: the process's own resident set is what
    is measured, against the machine's memory."""
    var sockets: Int
    """Of the last `held()`, the kernel's socket buffers (a cgroup's `sock`), in bytes."""
    var _current: Int
    var _stat: Int
    var _statm: Int
    var _page: Int
    var _buf: List[UInt8]

    def __init__(out self):
        self.limit = 0
        self.machine = False
        self.sockets = 0
        self._current = -1
        self._stat = -1
        self._statm = -1
        self._page = max(external_call["sysconf", Int](c_int(_SC_PAGESIZE)), 4096)
        self._buf = List[UInt8](length=_BUF, fill=0)
        var p = Int(self._buf.unsafe_ptr())
        # The machine's memory: MemTotal, in kB.
        var total = 0
        var n = _read("/proc/meminfo", self._buf)
        var at = 0
        while n > 0 and at < n:
            if _starts(p, n, at, "MemTotal:"):
                at += 9
                while at < n and self._buf[at] == UInt8(32):
                    at += 1
                total = max(_digits(p, n, at), 0) * 1024
                break
            while at < n and self._buf[at] != UInt8(10):
                at += 1
            at += 1
        # The cgroup above the process with the smallest limit, if one has a limit
        # that is less than the machine (a limit above it limits nothing).
        var dir = _cgroup_dir(self._buf)
        var best = String("")
        var least = 0
        while True:
            n = _read(String(dir, "/memory.max"), self._buf)
            var limit = _digits(p, n, 0) if n > 0 else -1  # "max" is no number
            if limit > 0 and (total == 0 or limit < total) and (least == 0 or limit < least):
                least = limit
                best = dir.copy()
            var up = dir.rfind("/").or_else(-1)
            if dir.byte_length() <= _ROOT.byte_length() or up < _ROOT.byte_length():
                break
            var above = String(dir[byte=0:up])
            dir = above^
        if least > 0:
            self._current = open_read(String(best, "/memory.current"))
            self._stat = open_read(String(best, "/memory.stat"))
            if self._current >= 0 and self._stat >= 0:
                self.limit = least
                return
            self._close()
        # No limit: the machine is it, and the process's own pages are what is measured.
        self._statm = open_read("/proc/self/statm")
        if total > 0 and self._statm >= 0:
            self.limit = total
            self.machine = True

    def _close(mut self):
        for fd in [self._current, self._stat, self._statm]:
            if fd >= 0:
                close_file(fd)
        self._current = -1
        self._stat = -1
        self._statm = -1

    def __deinit__(deinit self):
        for fd in [self._current, self._stat, self._statm]:
            if fd >= 0:
                close_file(fd)

    def budget(self, configured: Int, base: Int = 0) -> Int:
        """The bytes a server may let `held()` reach: `configured` if it is one, else what
        `automatic_budget` makes of the limit and of `base`, what was held before the
        server had a connection. 0: no budget."""
        if configured > 0:
            return configured
        if configured < 0 or self.limit <= 0:
            return 0
        return automatic_budget(self.limit, self.machine, base)

    def _own(mut self) -> Int:
        """Resident less shared pages of this process (/proc/self/statm: size, resident,
        shared, ...), in bytes."""
        var p = Int(self._buf.unsafe_ptr())
        var n = pread(self._statm, p, _BUF, 0)
        var at = 0
        var fields = [0, 0, 0]
        for k in range(3):
            fields[k] = max(_digits(p, n, at), 0)
            while at < n and self._buf[at] != UInt8(32):
                at += 1
            at += 1
        return max(fields[1] - fields[2], 0) * self._page

    def used(mut self) -> Int:
        """What is in use now, cheaply, page cache included: at or above `held()`."""
        if self.limit <= 0:
            return 0
        if self.machine:
            return self._own()
        var p = Int(self._buf.unsafe_ptr())
        var n = pread(self._current, p, 32, 0)
        return max(_digits(p, n, 0), 0)

    def held(mut self) -> Int:
        """What is in use and cannot be reclaimed: the figure a budget is for."""
        if self.limit <= 0:
            return 0
        if self.machine:
            return self._own()
        var p = Int(self._buf.unsafe_ptr())
        var n = pread(self._stat, p, _BUF, 0)
        if n <= 0:
            return 0
        self.sockets = stat_line(p, n, "sock ")
        return stat_sum(p, n)
