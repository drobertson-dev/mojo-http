"""Static files: an application wrapper that serves a directory.

    var app = Router()
    ...
    serve(Static(app^, "./public"), "0.0.0.0", 8080)             # files first, then routes
    serve(Static(app^, "./assets", prefix="/assets/"), ...)      # only under /assets/
    serve(Static(app^, "./dist", precompressed=True), ...)        # app.js.br, app.js.gz

A GET or HEAD whose path names a file under the root is served from it;
anything else (other methods, paths with no such file) goes to the wrapped
application. A directory is served by its `index.html`.

What it sends:
- `Content-Type` from the extension of the name requested
  (`application/octet-stream` if unknown; the name is read as bytes,
  since a file's need not be UTF-8), `Content-Length`,
  `Last-Modified`, a weak `ETag` (modification time and size: a same-size
  edit within the timestamp's resolution would keep both, so it can't be a
  strong validator), `Accept-Ranges: bytes`, `X-Content-Type-Options:
  nosniff`, and `Cache-Control` if one was given.
- 304 Not Modified for `If-None-Match` (weak comparison: any listed tag, or
  `*`) or, failing that, an exactly matching `If-Modified-Since`.
- 206 Partial Content for one byte range (`bytes=a-b`, `a-`, `-n`), 416 for
  a range that starts past the end. Several ranges get the whole file
  (200), as RFC 9110 allows. A request with `If-Range` gets the whole file:
  If-Range needs a strong validator (RFC 9110, 13.1.5), the ETags are weak,
  and a file's modification time can't show that it didn't change twice
  within that second, which an origin server's date would need (8.8.2.2).

What it refuses (the request goes to the wrapped application instead, as
for a missing file): paths with `..`, empty or `.`-prefixed segments
(dotfiles), NUL or malformed percent-escapes, and anything whose canonical
path (`realpath`, symlinks resolved) is outside the root. That check is of
a name, and a name can be made to lead elsewhere before it is opened (an
entry swapped for a symlink by someone who can write under the root). So
after each open, the first and a large file's again for each response, the
descriptor itself is shown to lead inside the root (`descriptor_under`:
on Linux, where /proc says it leads), and nothing is sent from one that
doesn't. An empty root serves nothing.

Pre-compressed files (`precompressed=True`): beside `app.js`, an
`app.js.br` or `app.js.gz` is sent instead to a client whose
`Accept-Encoding` takes that coding (the higher q wins; brotli on a tie),
with the original's `Content-Type`, `Content-Encoding: br` or `gzip`, and
that file's own `ETag`, `Last-Modified` and length. Every response under
this option says `Vary: Accept-Encoding`. A range request gets the
original. Keeping the twins in step with the originals is the deployer's
part, as with nginx's `gzip_static`: a twin is sent whatever its age.

The cache: each worker keeps the files it has served in memory, up to
`cache_bytes` in all (32 MiB) and `cache_file_max` each (1 MiB); larger
files, and any once the budget is spent, are read from the disk for each
response. It follows the disk: a file edited in place or replaced (a
rename, a retargeted symlink) is read again for the very next response.
To know, a request `stat`s the file as named (symlinks followed) and
compares its inode, size and modification time (to the nanosecond) with
the cached copy's, one more `stat` for a twin. On Linux, each worker also
watches (inotify) every directory a cached file's path goes through, up to
`/`, and each cached file itself, and skips those `stat`s while nothing
has happened to any of them: one read of the watch, which finds no event,
instead. That is exact, not a delay: a file replaced before a client sent
its request has its event queued before the request can be read. The
file's own watch is for what its directories' can't hear: a change made
through another hard link, wherever that link is and whenever it was made.
Not watched, so `stat`ed for every request: network and FUSE filesystems
(another machine can change them unseen), a file whose own watch is
refused (`max_user_watches`), or everything once a directory's is
(`max_user_instances`, `max_user_watches`, past 1024 directories). A file
changed through a
shared writable `mmap` makes no event (nor, until the kernel writes it
back, a new modification time). Against these, a miss pays the `realpath`
(a `stat` per path segment) and the open. `cache_bytes=0` keeps no file's
bytes, only what was found.

A file's times don't tell a copy from the file when the copy is as new as
they are. The kernel stamps a write with its clock as of the last tick (1
to 10 ms apart), cut to what the file system keeps, so a file written
twice in a tick, to the same length, has after the second write every
time it had after the first, and a copy read in between matches it by
`stat`. So a copy made while its file's modification or change time was
less than two such ticks old (20 ms; 2 s if either is a whole second,
which is all some file systems keep, or the file system is another
machine's, whose clock it is) is marked, as is one whose file's times are
ahead of the clock (the clock set back, a time set by hand): a check that
finds a marked copy's times unchanged reads the file again instead of
believing them, and the copy read then is marked or not by the clock at
that moment. That is what git does with an index entry as new as its
index ("racily clean": it compares the content). The clock is the one
files are stamped by (`CLOCK_REALTIME_COARSE`, read without a system
call), not a monotonic one. Nothing changes for a copy of an older file,
nor for any copy while nothing happens under the root: a marked copy
costs a read of its file only when it is checked (under the watch, when
something has happened; without one, for each request), and only until
it has been read with its times old. A file read from the disk for each
response has no copy to mark. What this leaves: a clock set back after a
copy was read with old times, to a write at the very nanosecond of the
copy's (as git leaves it), and a network file system whose server's
clock is more than two seconds from this machine's.

The body goes out through `Response.send_shared` from the cached copy, or
`Response.send_file` from the disk; either works the same over HTTP/1.1,
HTTP/2 and TLS. An HTTP/2 stream takes its DATA from the cached copy as it
goes (it holds a reference: a file replaced meanwhile doesn't disturb it),
HTTP/1.1 64 kB at a time. Over TLS the records are sealed straight from
the cached copy; in the clear HTTP/2 copies a frame's payload into its
output, HTTP/1.1 sends from the copy. A file from the disk is read (`pread`)
straight into the connection's (an HTTP/2 stream's) buffer, at most 64 kB
at a time and only once there's room, so a response holds at most one
buffer of its file. A read from a cold disk blocks the worker while it
lasts (no asynchronous file I/O yet); `sendfile` for plain HTTP/1.1 is a
later optimisation.
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy

from mojo_http.platform.fs import (
    FileInfo,
    S_IFDIR,
    S_IFREG,
    close_file,
    descriptor_under,
    file_info,
    open_read,
    path_info,
    pread,
    real_path,
    stamp_clock_ns,
    IN_Q_OVERFLOW,
    IN_SELF,
    WATCH_EVENT_HEADER,
    watch_dir,
    watch_file,
    watch_open,
    watch_read,
    watch_remove,
    watchable,
)

from .app import App, Endpoint, ResponseInfo
from .buffer import ByteBuf, bytes_equal, copy_bytes
from .compress import _qualities
from .parser import byte, sendable_value
from .response import append_http_date
from .server import Request, Response
from .shared import shared_bytes, shared_new, shared_release, shared_retain

comptime DEFAULT_CACHE_BYTES = 32 * 1024 * 1024
"""What a worker's cache may hold of files' bytes, in all."""
comptime DEFAULT_CACHE_FILE_MAX = 1024 * 1024
"""The largest file a worker's cache keeps."""


struct Static[A: App](App):
    var app: Self.A
    var root: String
    """As given; made canonical (realpath) on each worker at `start`."""
    var prefix: String
    var cache_control: String
    var precompressed: Bool
    var cache_bytes: Int
    var cache_file_max: Int
    var cache: Int
    """The worker's `_Cache`, from `start` to `stop` (0 outside them)."""

    def __init__(
        out self,
        var app: Self.A,
        root: StringSpan,
        prefix: StringSpan = "/",
        cache_control: StringSpan = "",
        precompressed: Bool = False,
        cache_bytes: Int = DEFAULT_CACHE_BYTES,
        cache_file_max: Int = DEFAULT_CACHE_FILE_MAX,
    ):
        self.app = app^
        self.root = String(root)
        self.prefix = String(prefix)
        if not self.prefix.endswith("/"):
            self.prefix += "/"
        self.cache_control = String(cache_control)
        self.precompressed = precompressed
        self.cache_bytes = max(cache_bytes, 0)
        self.cache_file_max = max(cache_file_max, 0)
        self.cache = 0

    def start(mut self, worker: Int):
        var canonical = real_path(self.root)
        if canonical.byte_length() > 0:
            self.root = canonical
        var mem = alloc(Layout[_Cache].single())
        mem.unsafe_ptr().unsafe_write(_Cache(self.cache_bytes, self.cache_file_max, self.precompressed))
        self.cache = Int(mem^.unsafe_leak())
        _cache(self.cache)[].owner = self.cache
        if watchable(self.root):
            _cache(self.cache)[].watch_start(self.root)
        self.app.start(worker)

    def stop(mut self):
        self.app.stop()
        if self.cache != 0:
            var p = _cache(self.cache)
            p[].clear()
            p[].watch_stop()
            p.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Cache].single()))
            self.cache = 0

    def on_response(mut self, req: Request, info: ResponseInfo):
        # The request's reference to the block it was served from (taken
        # by `endpoint`; a nested Static's block is that one's to drop).
        var block = _block_of(req)
        if block != 0 and _get(block, _M_OWNER) == self.cache:
            shared_release(block)
        self.app.on_response(req, info)

    def head_hook(self) -> Bool:
        return self.app.head_hook()

    def on_head(mut self, req: Request, res: Response):
        self.app.on_head(req, res)

    def endpoint(mut self, req: Request) -> Endpoint:
        var m = req.method()
        if (m == "GET" or m == "HEAD") and self.cache != 0:
            var block = _cache(self.cache)[].pick(self.root, self.prefix, req)
            if block != 0:
                # The handler is a plain function: it finds the block and
                # the Cache-Control from parameters (the request holds the
                # block until `on_response`; the string is this instance's).
                req.add_param(_BLOCK_PARAM, _block_view(block))
                req.add_param("*static-cache", self.cache_control)
                if (_get(block, _M_FLAGS) & _F_BYTES) != 0:
                    return Endpoint._shared_task[_serve_file](_serve_cached)
                return Endpoint.task[_serve_file]()
        return self.app.endpoint(req)


# --------------------------------------------------------------- the cache

# The block owns the file's fields and its contents together. First
# these words, then the field lines, then the file bytes (or its
# canonical path, when the file is opened for every request).
comptime _M_OWNER = 0
comptime _M_FLAGS = 8
comptime _M_VALIDATORS = 16
"""Length of the first two lines, ETag and Last-Modified."""
comptime _M_COMMON = 24
"""Length through the last field included on a 304."""
comptime _M_LINES = 32
"""Length of all the field lines, including type and any encoding."""
comptime _M_SIZE = 40
comptime _M_MTIME = 48
comptime _M_MTIME_NS = 56
comptime _M_INO = 64
comptime _M_DATA = 72
comptime _M_ETAG_LEN = 80
comptime _M_ROOT = 88
"""Length of the root prefix, checked again on an open from disk."""
comptime _FIELDS = 96
comptime _TAG_PREFIX = "ETag: "
comptime _DATE_PREFIX = "\r\nLast-Modified: "
comptime _F_BYTES = 1
"""The file's bytes follow (else its canonical path)."""


@always_inline
def _payload(block: Int) -> Int:
    return _FIELDS + _get(block, _M_LINES)


comptime _IDENTITY = 0
comptime _BR = 1
comptime _GZIP = 2

comptime _MAX_ENTRIES = 4096
"""Distinct request paths a worker remembers; past that it starts over (a
path can be spelled many ways: `%61` for `a`)."""
comptime _BLOCK_PARAM = "*static-file"
comptime _MAX_WATCHED = 1024
"""Directories a worker watches, at most; past that it checks with `stat`
again."""
comptime _TICKS_NS = 20_000_000
"""How much older than the moment it is read a file's times must be to be
believed afterwards (`stamps_racy`): two ticks of the slowest clock a kernel
stamps files by (10 ms at 100 Hz), which is also the coarsest step a file
system that keeps fractions of a second keeps them in."""
comptime _COARSE_NS = 2_000_000_000
"""The same for a file whose times are whole seconds (a file system that
keeps no more: FAT's are two apart) or are another machine's (a network
file system: its clock, not this one's)."""


@always_inline
def _word(addr: Int) -> Pointer[Int, MutUntrackedOrigin]:
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)


@always_inline
def _get(block: Int, at: Int) -> Int:
    return _word(shared_bytes(block) + at)[]


@always_inline
def _put(block: Int, at: Int, v: Int):
    _word(shared_bytes(block) + at)[] = v


def _bytes_view(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
            length=n,
        )
    )


def _block_view(block: Int) -> StringSpan[ImmUntrackedOrigin]:
    """A parameter carrying a block: a view whose address is the block's
    (never read as text)."""
    return _bytes_view(block, 1)


def _block_of(req: Request) -> Int:
    """The block the request is served from, or 0 (none, or the request is
    over)."""
    var v = req.param(_BLOCK_PARAM)
    return Int(v.unsafe_ptr()) if v.byte_length() == 1 else 0


def _meta_info(block: Int) -> FileInfo:
    return FileInfo(_get(block, _M_SIZE), _get(block, _M_MTIME), S_IFREG, _get(block, _M_INO), _get(block, _M_MTIME_NS), 0)


def stamps_racy(info: FileInfo, read_at: Int, near: Bool) -> Bool:
    """Whether a file with these times, read when the clock its times are
    taken from said `read_at` (`stamp_clock_ns`, looked at before the
    file was), could be written again and keep them: its modification or
    change time is not yet `_TICKS_NS` old (`_COARSE_NS` if either is a
    whole second, or the file system isn't this kernel's own: not `near`).
    A write stamps a file with the clock as of the last tick, cut to what
    the file system keeps, so two writes within those limits leave one
    time, and a copy read between them can't be told from the file by
    `stat` afterwards. One older than that can: a later write is stamped
    with a later time. A time ahead of the clock (the clock was set back,
    or the time was set by hand) is as new as can be, and stays so until
    the clock passes it."""
    var second = 1_000_000_000
    if info.mtime > read_at // second:
        return True
    var newest = info.ctime
    if info.mtime > 0:
        newest = max(newest, info.mtime * second + info.mtime_ns)
    var coarse = not near or info.mtime_ns == 0 or info.ctime % second == 0
    return newest + (_COARSE_NS if coarse else _TICKS_NS) >= read_at


def _hash(s: StringSpan) -> Int:
    """FNV-1a."""
    var h = UInt64(0xCBF29CE484222325)
    for b in s.as_bytes():
        h = (h ^ UInt64(b)) * UInt64(0x100000001B3)
    return Int(h)


struct _Rep(Copyable, Movable):
    """One representation of a path: the file itself, or a twin."""

    var path: String
    """The file as named under the root, which `stat` follows."""
    var info: FileInfo
    var block: Int
    """Its block, holding a reference; 0 if none."""
    var checked: Int
    """The cache's `gen` when this was last found to match the disk (its
    file, or that there's none: a twin); -1 if never."""
    var wd: Int
    """The watch on the file itself, which hears what its directories'
    can't: a change made through another hard link. -1 if there's none (no
    file, no watch, or this one refused); the file is then checked with
    `stat` for every request."""
    var racy: Bool
    """The block holds the file's bytes, read when its times were too new
    to know it by afterwards (`stamps_racy`): a check that finds those times
    unchanged doesn't show the file is, and it is read again."""

    def __init__(out self, var path: String):
        self.path = path^
        self.info = FileInfo.empty()
        self.block = 0
        self.checked = -1
        self.wd = -1
        self.racy = False


struct _Cache(Movable):
    """A worker's files: three representations per request path (the file,
    its .br, its .gz), found by an open-addressing table of the paths."""

    var keys: List[String]
    var reps: List[_Rep]
    var slots: List[Int]
    """An entry's index + 1, or 0."""
    var used: Int
    """Files' bytes held."""
    var budget: Int
    var file_max: Int
    var precompressed: Bool
    var owner: Int
    var watch: Int
    """The inotify instance watching every directory a cached file's path
    goes through (`dirs`) and each cached file itself (`_Rep.wd`); -1 if
    none (not Linux, a network filesystem, or a directory's watch refused):
    then every request checks with `stat`."""
    var dirs: List[String]
    var wds: List[Int]
    """Each directory's watch descriptor."""
    var only: List[String]
    """For a directory above the root, the one entry in it that matters
    (the next on the way to the root); empty for the root and below, where
    any entry may be a cached file."""
    var root: String
    var events: List[UInt8]
    var gen: Int
    """How many times something that matters has happened in `dirs`
    (`sync`)."""
    var synced_reap: Int
    """The `ring_reap` of the last read of the watch, or -1."""
    var near: Bool
    """The root is on a file system of this kernel's own (`watchable`), so
    its files' times are this machine's clock's."""

    def __init__(out self, budget: Int, file_max: Int, precompressed: Bool):
        self.keys = List[String]()
        self.reps = List[_Rep]()
        self.slots = List[Int](length=2 * _MAX_ENTRIES, fill=0)
        self.used = 0
        self.budget = budget
        self.file_max = file_max
        self.precompressed = precompressed
        self.owner = 0
        self.watch = -1
        self.dirs = List[String]()
        self.wds = List[Int]()
        self.only = List[String]()
        self.root = String()
        self.events = List[UInt8]()
        self.gen = 0
        self.synced_reap = -1
        self.near = False

    def watch_start(mut self, root: StringSpan):
        self.near = True
        self.watch = watch_open()
        self.root = String(root)
        self.events = List[UInt8](length=4096, fill=0)

    def watch_stop(mut self):
        if self.watch >= 0:
            close_file(self.watch)
        self.watch = -1
        self.dirs.clear()
        self.wds.clear()
        self.only.clear()

    def _dir(self, wd: Int) -> Int:
        """Which of `dirs` is watched as `wd`; -1 if none is."""
        for k in range(len(self.wds)):
            if self.wds[k] == wd:
                return k
        return -1

    def _matters(self, k: Int, name: Int, name_len: Int) -> Bool:
        """An event on entry `name` of directory `k` could change what a
        cached path names."""
        var want = self.only[k].byte_length()
        if want == 0:
            return True
        # The name is NUL-padded to name_len.
        var n = 0
        var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=name)
        while n < name_len and p[unsafe_offset=n] != 0:
            n += 1
        return n == want and bytes_equal(name, Int(self.only[k].unsafe_ptr()), n)

    def sync(mut self, reap: Int) -> Int:
        """The generation a check made now belongs to, or -1 (no watch:
        check with `stat`). `reap` is the request's `ring_reap`: having read
        since that many reaps, another read can't find anything sent before the
        request, so a turn's many requests make one system call, not one each.
        Anything that matters since the last call (a
        change in a directory at or under the root, to the entry on the
        way to it in one above, or to a cached file itself by whatever
        name) starts a new one; if a watched directory
        itself went (moved, deleted), every directory is watched again
        first, by path: a new one there is then watched itself. Exact, not
        a debounce: a file replaced before a client sent its request has
        its event queued by the time the request is read, so this sees it."""
        if self.watch < 0:
            return -1
        if reap >= 0 and reap == self.synced_reap:
            return self.gen
        self.synced_reap = reap
        var changed = False
        var rewatch = False
        var buf = Int(self.events.unsafe_ptr())
        while True:
            var n = watch_read(self.watch, buf, len(self.events))
            if n <= 0:
                break
            var at = 0
            while at + WATCH_EVENT_HEADER <= n:
                var e = Pointer[UInt32, ImmUntrackedOrigin](unsafe_from_address=buf + at)
                var wd = Int(Int32(e[unsafe_offset=0]))
                var mask = Int(e[unsafe_offset=1])
                var name_len = Int(e[unsafe_offset=3])
                if (mask & IN_Q_OVERFLOW) != 0:
                    changed = True
                    rewatch = True
                else:
                    var k = self._dir(wd)
                    if k < 0:
                        # A cached file's own watch (or one let go since):
                        # it was written, truncated or touched, or a link
                        # to it made or removed.
                        changed = True
                    elif (mask & IN_SELF) != 0:
                        changed = True
                        rewatch = True
                    elif self._matters(k, buf + at + WATCH_EVENT_HEADER, name_len):
                        changed = True
                at += WATCH_EVENT_HEADER + name_len
        if changed:
            self.gen += 1
        if rewatch:
            var k = 0
            while k < len(self.dirs):
                var wd = watch_dir(self.watch, self.dirs[k])
                if wd >= 0:
                    self.wds[k] = wd
                    k += 1
                else:  # gone; a file found there again is watched anew
                    var last = len(self.dirs) - 1
                    self.dirs[k] = self.dirs[last]
                    self.wds[k] = self.wds[last]
                    self.only[k] = self.only[last]
                    _ = self.dirs.pop()
                    _ = self.wds.pop()
                    _ = self.only.pop()
        return self.gen

    def watch_path(mut self, path: StringSpan):
        """Watch every directory `path` (a file's) goes through, up to `/`:
        a change anywhere along it (a parent renamed, a symlink retargeted)
        is heard. Above the root only the entry on the way down counts, so
        a busy `/tmp` above it doesn't make every request `stat` again. If
        one can't be watched, the watch stops: `stat` from then on. The path
        is the disk's, whose names are bytes and need not be UTF-8: it is
        taken apart as bytes."""
        if self.watch < 0:
            return
        var b = path.as_bytes()
        var end = len(b)
        var p = path.unsafe_ptr()
        var rl = self.root.byte_length()
        while end > 0:
            var child_end = end
            end -= 1
            while end > 0 and p[unsafe_offset=end] != UInt8(47):  # back to the previous "/"
                end -= 1
            var dir = StringSpan(unsafe_from_utf8=b[0 : max(end, 1)])
            var known = False
            for k in range(len(self.dirs)):
                if self.dirs[k] == dir:
                    known = True
                    break
            if known:
                continue
            if len(self.dirs) >= _MAX_WATCHED:
                self.watch_stop()
                return
            var wd = watch_dir(self.watch, dir)
            if wd < 0:
                self.watch_stop()
                return
            self.dirs.append(String(dir))
            self.wds.append(wd)
            # Above the root (a proper prefix of it): the next entry only.
            var above = end < rl and len(b) > rl and bytes_equal(Int(p), Int(self.root.unsafe_ptr()), rl)
            if above:
                var from_ = end + 1 if end > 0 or p[unsafe_offset=0] == UInt8(47) else end
                self.only.append(String(unsafe_from_utf8=b[from_:child_end]))
            else:
                self.only.append(String())

    def find(self, key: StringSpan) -> Int:
        var mask = len(self.slots) - 1
        var i = _hash(key) & mask
        while True:
            var e = self.slots[i]
            if e == 0:
                return -1
            if self.keys[e - 1] == key:
                return e - 1
            i = (i + 1) & mask

    def add(mut self, key: StringSpan) -> Int:
        var mask = len(self.slots) - 1
        var i = _hash(key) & mask
        while self.slots[i] != 0:
            i = (i + 1) & mask
        self.keys.append(String(key))
        self.slots[i] = len(self.keys)
        self.reps.append(_Rep(String()))
        self.reps.append(_Rep(String()))
        self.reps.append(_Rep(String()))
        return len(self.keys) - 1

    def unwatch(mut self, r: Int):
        """Let go of the watch on representation `r`'s file, unless another
        representation is of the same file (two names for it under the
        root: the kernel keeps one watch a file, which serves both)."""
        var wd = self.reps[r].wd
        if wd < 0:
            return
        self.reps[r].wd = -1
        if self.watch < 0:
            return
        for k in range(len(self.reps)):
            if self.reps[k].wd == wd:
                return
        watch_remove(self.watch, wd)

    def drop(mut self, r: Int):
        """Let go of a representation's block (requests and streams sending
        from it keep their own references) and of its file's watch."""
        self.unwatch(r)
        var b = self.reps[r].block
        if b == 0:
            return
        if (_get(b, _M_FLAGS) & _F_BYTES) != 0:
            self.used -= _get(b, _M_SIZE)
        shared_release(b)
        self.reps[r].block = 0

    def clear(mut self):
        for r in range(len(self.reps)):
            # Every watch goes, so none is looked for among the others: one
            # that two share is let go by the first.
            if self.reps[r].wd >= 0 and self.watch >= 0:
                watch_remove(self.watch, self.reps[r].wd)
            self.reps[r].wd = -1
            self.drop(r)
        self.keys.clear()
        self.reps.clear()
        for i in range(len(self.slots)):
            self.slots[i] = 0

    def load(mut self, r: Int, root: StringSpan, canonical: StringSpan, type: StaticString, coding: Int) -> Bool:
        """Open the file and make representation `r`'s block: its bytes if
        they fit, else its canonical path. Its directories are watched
        first, then the file itself, before it's looked at: a change while
        it's read is heard, by whatever name it's made. (Should the path
        name another file by the time it's watched, that replacement is
        an event already waiting in its directory's watch.)

        `canonical` was resolved and found inside `root` a moment ago, and
        a name can be made to lead elsewhere in a moment: an entry along it
        swapped for a symlink. So what is read is a descriptor that is
        itself shown to lead inside the root (`descriptor_under`), whatever
        its name leads to by then."""
        var named = self.reps[r].path.copy()
        self.watch_path(named)
        if canonical != named:
            self.watch_path(canonical)
        var fd = open_read(canonical)
        if fd < 0:
            return False
        if not descriptor_under(fd, root):
            close_file(fd)
            return False
        self.unwatch(r)
        if self.watch >= 0:
            self.reps[r].wd = watch_file(self.watch, canonical)
        # The clock before the file: whatever is written after this look
        # is stamped no earlier.
        var read_at = stamp_clock_ns()
        var info = FileInfo.empty()
        if not file_info(fd, info) or info.kind != S_IFREG:
            close_file(fd)
            self.unwatch(r)
            return False
        # All field names and fixed values are literals. Check the
        # variable bytes once, before this block can be selected.
        var tag = _etag(info)
        var date = ByteBuf(32)
        append_http_date(date, info.mtime)
        if (
            not sendable_value(Int(tag.unsafe_ptr()), tag.byte_length())
            or not sendable_value(date.read_ptr(), date.readable())
            or not sendable_value(Int(type.unsafe_ptr()), type.byte_length())
        ):
            close_file(fd)
            self.unwatch(r)
            return False
        var fields = ByteBuf(256)
        fields.append_str(_TAG_PREFIX)
        fields.append_str(tag)
        fields.append_str(_DATE_PREFIX)
        fields.append(date.read_ptr(), date.readable())
        _ = date^
        fields.append_str("\r\n")
        var validators = fields.readable()
        fields.append_str("Accept-Ranges: bytes\r\nX-Content-Type-Options: nosniff\r\n")
        if self.precompressed:
            fields.append_str("Vary: Accept-Encoding\r\n")
        var common = fields.readable()
        fields.append_str("Content-Type: ")
        fields.append(Int(type.unsafe_ptr()), type.byte_length())
        fields.append_str("\r\n")
        if coding == _BR:
            fields.append_str("Content-Encoding: br\r\n")
        elif coding == _GZIP:
            fields.append_str("Content-Encoding: gzip\r\n")
        var payload = _FIELDS + fields.readable()
        var keep = info.size <= self.file_max and self.used + info.size <= self.budget
        var b = 0
        if keep:
            b = shared_new(payload + info.size)
            var got = 0
            while got < info.size:
                var n = pread(fd, shared_bytes(b) + payload + got, info.size - got, got)
                if n <= 0:
                    break
                got += n
            if got < info.size:  # it shrank under us: from the disk, then
                shared_release(b)
                keep = False
        close_file(fd)
        if not keep:
            b = shared_new(payload + canonical.byte_length())
            unsafe_memcpy(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=shared_bytes(b) + payload),
                src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(canonical.unsafe_ptr())),
                count=canonical.byte_length(),
            )
        _put(b, _M_OWNER, self.owner)
        _put(b, _M_FLAGS, _F_BYTES if keep else 0)
        _put(b, _M_VALIDATORS, validators)
        _put(b, _M_COMMON, common)
        _put(b, _M_LINES, fields.readable())
        copy_bytes(shared_bytes(b) + _FIELDS, fields.read_ptr(), fields.readable())
        _ = fields^
        _put(b, _M_SIZE, info.size)
        _put(b, _M_MTIME, info.mtime)
        _put(b, _M_MTIME_NS, info.mtime_ns)
        _put(b, _M_INO, info.ino)
        _put(b, _M_DATA, info.size if keep else canonical.byte_length())
        _put(b, _M_ROOT, root.byte_length())
        _put(b, _M_ETAG_LEN, tag.byte_length())
        if keep:
            self.used += info.size
        self.reps[r].info = info
        self.reps[r].block = b
        # A copy made within a tick or two of the file's times: a write
        # since may have left the same ones. (A file read from the disk
        # for each response has no copy to go stale.)
        self.reps[r].racy = keep and stamps_racy(info, read_at, self.near)
        return True

    def twin(mut self, i: Int, root: StringSpan, coding: Int, gen: Int) -> Bool:
        """Whether entry `i`'s .br (.gz) twin is there, its block current
        (known without a `stat` if checked in generation `gen`)."""
        var r = 3 * i + coding
        if gen >= 0 and self.reps[r].checked == gen and (self.reps[r].block == 0 or self.reps[r].wd >= 0):
            return self.reps[r].block != 0
        self.reps[r].checked = gen
        var info = FileInfo.empty()
        if not path_info(self.reps[r].path, info) or info.kind != S_IFREG:
            self.drop(r)
            return False
        if self.reps[r].block != 0 and info.same_file(self.reps[r].info) and not self.reps[r].racy:
            return True
        self.drop(r)
        var canonical = real_path(self.reps[r].path)
        if not _inside(canonical, root):
            return False
        return self.load(r, root, canonical, content_type(self.reps[3 * i].path), coding)

    def pick(mut self, root: StringSpan, prefix: StringSpan, req: Request) -> Int:
        """The block to answer `req` from, with a reference taken for it;
        0 if the path names no file under the root."""
        # Most requests aren't for files: an origin-form target (the path,
        # then any query) that doesn't start with the prefix (less its
        # slash) is passed over before the path is worked out.
        var t = req.target()
        var pl = prefix.byte_length() - 1
        var tp = t.unsafe_ptr()
        if t.byte_length() > 0 and tp[unsafe_offset=0] == UInt8(47):  # "/"
            if t.byte_length() < pl:
                return 0
            var pp = prefix.unsafe_ptr()
            for k in range(pl):
                if tp[unsafe_offset=k] != pp[unsafe_offset=k]:
                    return 0
        var path = req.path()
        if not _under(path, prefix):
            return 0
        var i = self.find(path)
        var gen = self.sync(req.ring_reap())
        if i >= 0:
            var r = 3 * i
            # Checked in this generation: nothing has happened along its
            # path or to the file itself since, so it still matches the disk.
            if not (gen >= 0 and self.reps[r].checked == gen and self.reps[r].block != 0 and self.reps[r].wd >= 0):
                var info = FileInfo.empty()
                # The same times don't show the same bytes for a copy made
                # when they were new (`stamps_racy`): that one is read again, and
                # is believed once it has been read with them old.
                if not (
                    self.reps[r].block != 0
                    and path_info(self.reps[r].path, info)
                    and info.same_file(self.reps[r].info)
                    and not self.reps[r].racy
                ):
                    self.drop(r)
                    self.drop(r + 1)
                    self.drop(r + 2)
                    self.reps[r + 1].checked = -1
                    self.reps[r + 2].checked = -1
                    if not self.locate(i, root, prefix, path):
                        return 0
                self.reps[r].checked = gen
        else:
            if len(self.keys) >= _MAX_ENTRIES:
                self.clear()
            var named = String()
            var canonical = String()
            if not _locate(root, prefix, path, named, canonical):
                return 0
            i = self.add(path)
            self.name(i, named)
            if not self.load(3 * i, root, canonical, content_type(named), _IDENTITY):
                return 0
            self.reps[3 * i].checked = gen
        var block = self.reps[3 * i].block
        if self.precompressed and not req.has_header("range"):
            var ae = req.header("accept-encoding")
            if ae.byte_length() > 0:
                var p = Int(ae.unsafe_ptr())
                var qb, qg = _qualities[True](p, ae.byte_length(), "br", "gzip")
                if qb > 0 and qb >= qg and self.twin(i, root, _BR, gen):
                    block = self.reps[3 * i + _BR].block
                elif qg > 0 and self.twin(i, root, _GZIP, gen):
                    block = self.reps[3 * i + _GZIP].block
                elif qb > 0 and qb < qg and self.twin(i, root, _BR, gen):
                    block = self.reps[3 * i + _BR].block
        shared_retain(block)
        return block

    def name(mut self, i: Int, named: String):
        self.reps[3 * i].path = String(named)
        self.reps[3 * i + _BR].path = named + ".br"
        self.reps[3 * i + _GZIP].path = named + ".gz"

    def locate(mut self, i: Int, root: StringSpan, prefix: StringSpan, path: StringSpan) -> Bool:
        """Find entry `i`'s file again (it changed, or went)."""
        var named = String()
        var canonical = String()
        if not _locate(root, prefix, path, named, canonical):
            return False
        self.name(i, named)
        return self.load(3 * i, root, canonical, content_type(named), _IDENTITY)


@always_inline
def _cache(addr: Int) -> Pointer[_Cache, MutUntrackedOrigin]:
    return Pointer[_Cache, MutUntrackedOrigin](unsafe_from_address=addr)


def _under(path: StringSpan, prefix: StringSpan) -> Bool:
    return path.startswith(prefix) or path == prefix[byte = 0 : prefix.byte_length() - 1]


def _locate(root: StringSpan, prefix: StringSpan, path: StringSpan, mut named: String, mut canonical: String) -> Bool:
    """Find the regular file `path` names under `root` (a directory's
    index.html): `named`, as named there (what `stat` follows, symlinks and
    all), and `canonical`, its realpath, which must be inside the root."""
    if not _under(path, prefix):
        return False
    var rest = String(path[byte = prefix.byte_length() :]) if path.byte_length() >= prefix.byte_length() else String()
    var rel = _decode_path(rest)
    if rel.byte_length() == 0 and rest.byte_length() > 0:
        return False  # malformed or forbidden
    named = String(root) + "/" + rel if rel.byte_length() > 0 else String(root)
    canonical = real_path(named)
    if not _inside(canonical, root):
        return False
    var info = FileInfo.empty()
    if not path_info(canonical, info):
        return False
    if info.kind == S_IFREG:
        return True
    if info.kind != S_IFDIR:
        return False
    named += "/index.html"
    canonical = real_path(named)
    return _inside(canonical, root) and path_info(canonical, info) and info.kind == S_IFREG


def _inside(canonical: String, root: StringSpan) -> Bool:
    """Whether `canonical` is the root or beneath it. Nothing is inside an
    empty root: a root that was never set (an unset variable) serves no
    file, where "" before every "/" would have matched them all."""
    if canonical.byte_length() == 0 or root.byte_length() == 0:
        return False
    if canonical == root:
        return True
    return canonical.startswith(String(root) + "/")


def _hex(c: UInt8) -> Int:
    if c >= UInt8(48) and c <= UInt8(57):
        return Int(c) - 48
    var l = Int(c) | 32
    if l >= 97 and l <= 102:
        return l - 87
    return -1


def _decode_path(s: String) -> String:
    """Percent-decode a path below the prefix; empty if malformed or if a
    segment is empty, `.`-prefixed (`..`, dotfiles) or holds NUL or `/`
    after decoding."""
    var b = s.as_bytes()
    var out = List[UInt8]()
    var seg_start = 0
    var i = 0
    var n = len(b)
    while i <= n:
        if i == n or b[i] == byte["/"]():
            var seg_len = len(out) - seg_start
            if i < n or seg_len > 0:
                if seg_len == 0:
                    if i == n:
                        break  # a trailing slash: the directory itself
                    return String()
                if out[seg_start] == byte["."]():
                    return String()
            if i == n:
                break
            out.append(byte["/"]())
            seg_start = len(out)
            i += 1
            continue
        var c = b[i]
        if c == byte["%"]():
            if i + 2 >= n:
                return String()
            var hi = _hex(b[i + 1])
            var lo = _hex(b[i + 2])
            if hi < 0 or lo < 0:
                return String()
            var v = hi * 16 + lo
            if v == 0 or v == ord("/"):
                return String()
            out.append(UInt8(v))
            i += 3
            continue
        out.append(c)
        i += 1
    if len(out) > 0 and out[len(out) - 1] == byte["/"]():
        _ = out.pop()
    return String(unsafe_from_utf8=Span(out))


def content_type(path: StringSpan) -> StaticString:
    """The media type a file's name says, by what follows its last dot
    (in either case); `application/octet-stream` for none, or one this
    doesn't know. The name is the file's on disk, which is bytes and need
    not be UTF-8: it is read as bytes."""
    var dot = -1
    var b = path.as_bytes()
    for i in range(len(b)):
        if b[i] == byte["."]():
            dot = i
        elif b[i] == byte["/"]():
            dot = -1
    if dot < 0:
        return "application/octet-stream"
    var ext = String(capacity_bytes=len(b) - dot - 1)
    for i in range(dot + 1, len(b)):
        if b[i] >= 0x80:
            return "application/octet-stream"  # no type's name has one
        ext += chr(Int(b[i]) + 32) if b[i] >= 0x41 and b[i] <= 0x5A else chr(Int(b[i]))
    if ext == "html" or ext == "htm":
        return "text/html; charset=utf-8"
    if ext == "css":
        return "text/css; charset=utf-8"
    if ext == "js" or ext == "mjs":
        return "text/javascript; charset=utf-8"
    if ext == "json" or ext == "map":
        return "application/json"
    if ext == "txt":
        return "text/plain; charset=utf-8"
    if ext == "md":
        return "text/markdown; charset=utf-8"
    if ext == "csv":
        return "text/csv; charset=utf-8"
    if ext == "xml":
        return "application/xml"
    if ext == "svg":
        return "image/svg+xml"
    if ext == "png":
        return "image/png"
    if ext == "jpg" or ext == "jpeg":
        return "image/jpeg"
    if ext == "gif":
        return "image/gif"
    if ext == "webp":
        return "image/webp"
    if ext == "avif":
        return "image/avif"
    if ext == "ico":
        return "image/x-icon"
    if ext == "wasm":
        return "application/wasm"
    if ext == "woff2":
        return "font/woff2"
    if ext == "woff":
        return "font/woff"
    if ext == "ttf":
        return "font/ttf"
    if ext == "otf":
        return "font/otf"
    if ext == "pdf":
        return "application/pdf"
    if ext == "mp4":
        return "video/mp4"
    if ext == "webm":
        return "video/webm"
    if ext == "mp3":
        return "audio/mpeg"
    if ext == "wav":
        return "audio/wav"
    if ext == "zip":
        return "application/zip"
    if ext == "gz":
        return "application/gzip"
    return "application/octet-stream"


@fieldwise_init
struct _Plan(ImplicitlyCopyable, TrivialRegisterPassable):
    var source: Int
    """The open file to send from, _FROM_BLOCK, or -1: the response is
    complete."""
    var offset: Int
    var length: Int


comptime _FROM_BLOCK = -2


def _etag(info: FileInfo) -> String:
    """A weak validator: modification time and size."""
    return String('W/"', hex(info.mtime)[byte=2:], "-", hex(info.size)[byte=2:], '"')


def _opaque(tag: String) -> String:
    return String(tag[byte=2:]) if tag.startswith("W/") else tag


def _etag_matches(header: StringSpan, etag: String) -> Bool:
    """If-None-Match: `*` or any listed tag, compared weakly (by the opaque
    part, `W/` or not)."""
    var mine = _opaque(etag)
    for part in String(header).split(","):
        var t = String(part.strip())
        if t == "*" or _opaque(t) == mine:
            return True
    return False


def _parse_range(spec: StringSpan, size: Int, mut start: Int, mut end: Int) -> Int:
    """`bytes=...` with one range: 1 (start, end inclusive set), 0 to ignore
    (several ranges, not bytes, malformed), -1 unsatisfiable."""
    var s = String(String(spec).strip())
    if not s.startswith("bytes="):
        return 0
    var r = String(s[byte=6:])
    if "," in r:
        return 0
    var dash = r.find("-").or_else(-1)
    if dash < 0:
        return 0
    var a = String(String(r[byte=:dash]).strip())
    var z = String(String(r[byte = dash + 1 :]).strip())
    try:
        if a.byte_length() == 0:
            var n = Int(z)
            if n <= 0:
                return -1
            start = max(0, size - n)
            end = size - 1
        else:
            start = Int(a)
            end = Int(z) if z.byte_length() > 0 else size - 1
            if start >= size:
                return -1
            if end < start:
                return 0
            end = min(end, size - 1)
    except:
        return 0
    return 1 if size > 0 else -1


@no_inline
def _validators(
    req: Request, res: Response, block: Int, etag: StringSpan, last_modified: StringSpan, changed: Bool = False,
) -> Bool:
    """Emit the fields shared with a 304. For a file that changed
    between lookup and open, replace the two validators."""
    var skip = 0
    if changed:
        res.header("ETag", etag)
        res.header("Last-Modified", last_modified)
        skip = _get(block, _M_VALIDATORS)
    res._file_fields(shared_bytes(block) + _FIELDS + skip, _get(block, _M_COMMON) - skip)
    var cache = req.param("*static-cache")
    if cache.byte_length() > 0:
        res.header("Cache-Control", cache)
    var inm = req.header("if-none-match")
    if inm.byte_length() > 0:
        return _etag_matches(inm, String(etag))
    return req.header("if-modified-since") == last_modified


def _prepare(req: Request, res: Response, block: Int) -> _Plan:
    """Everything before the body: answer conditional and range requests,
    set the fields. The body (if any) is the plan's: the block's bytes, or
    the file opened again."""
    var info = _meta_info(block)
    var fd = -1
    var same = True  # the block's validators describe the file being sent
    if (_get(block, _M_FLAGS) & _F_BYTES) == 0:
        # Opened again by its path, and held to the root again: the path was
        # inside it when the block was made, and this descriptor must be.
        var path = _bytes_view(shared_bytes(block) + _payload(block), _get(block, _M_DATA))
        fd = open_read(path)
        if fd >= 0 and not descriptor_under(fd, path[byte = 0 : _get(block, _M_ROOT)]):
            close_file(fd)
            fd = -1
        if fd < 0 or not file_info(fd, info):
            if fd >= 0:
                close_file(fd)
            res.status(404)
            res.text("404 Not Found\n")
            return _Plan(-1, 0, 0)
        same = info.mtime == _get(block, _M_MTIME) and info.size == _get(block, _M_SIZE)
    var not_modified: Bool
    if same:
        # Made with the block: nothing to format, nothing allocated.
        var lines = shared_bytes(block) + _FIELDS
        var tag_len = _get(block, _M_ETAG_LEN)
        var date_at = _TAG_PREFIX.byte_length() + tag_len + _DATE_PREFIX.byte_length()
        not_modified = _validators(
            req,
            res,
            block,
            _bytes_view(lines + _TAG_PREFIX.byte_length(), tag_len),
            _bytes_view(lines + date_at, _get(block, _M_VALIDATORS) - date_at - 2),
        )
    else:
        # Changed since it was found (a file served from the disk).
        var modified = ByteBuf(32)
        append_http_date(modified, info.mtime)
        not_modified = _validators(req, res, block, _etag(info), modified.to_string(), changed=True)
    if not_modified:
        if fd >= 0:
            close_file(fd)
        res.status(304)
        return _Plan(-1, 0, 0)
    var common = _get(block, _M_COMMON)
    res._file_fields(shared_bytes(block) + _FIELDS + common, _get(block, _M_LINES) - common)
    var start = 0
    var end = info.size - 1
    var ranged = 0
    var range = req.header("range")
    if range.byte_length() > 0:
        # If-Range needs a strong validator, and neither form is one here
        # (see the module docs): with it, the whole file goes out.
        if not req.has_header("if-range"):
            ranged = _parse_range(range, info.size, start, end)
    if ranged < 0:
        if fd >= 0:
            close_file(fd)
        res.status(416)
        res.header("Content-Range", String("bytes */", info.size))
        return _Plan(-1, 0, 0)
    if ranged > 0:
        res.status(206)
        res.header("Content-Range", String("bytes ", start, "-", end, "/", info.size))
    else:
        start = 0
        end = info.size - 1
    var length = end - start + 1 if info.size > 0 else 0
    res.content_length(length)
    if req.method() == "HEAD" or length == 0:
        if fd >= 0:
            close_file(fd)
        return _Plan(-1, 0, 0)
    return _Plan(fd if fd >= 0 else _FROM_BLOCK, start, length)


def _serve_cached(req: Request, res: Response):
    """For a block containing the bytes, when the transport can take all
    of them at once. The plan is the same as for a streaming send."""
    var block = _block_of(req)
    if block == 0:
        res.status(500)
        return
    var plan = _prepare(req, res, block)
    if plan.source == _FROM_BLOCK:
        res._shared_body(block, _payload(block) + plan.offset, plan.length)


__async def _serve_file(req: Request, res: Response) -> Int:
    var block = _block_of(req)
    if block == 0:
        return 1  # the request is already over
    var plan = _prepare(req, res, block)
    var source = plan.source
    var offset = plan.offset
    var left = plan.length
    if source == -1:
        return 0
    if source == _FROM_BLOCK:
        # The request holds the block until it's over (`on_response`).
        while left > 0:
            var n = __await res.send_shared(block, _payload(block) + offset, left)
            if n <= 0:
                return 1  # the client went away
            offset += n
            left -= n
        return 0
    while left > 0:
        var n = __await res.send_file(source, offset, left)
        if n <= 0:
            close_file(source)
            return 1  # the client went away, or the file shrank under us
        offset += n
        left -= n
    close_file(source)
    return 0
