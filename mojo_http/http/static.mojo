"""Static files: an application wrapper that serves a directory.

    var app = Router()
    ...
    serve(Static(app^, "./public"), "0.0.0.0", 8080)             # files first, then routes
    serve(Static(app^, "./assets", prefix="/assets/"), ...)      # only under /assets/

A GET or HEAD whose path names a file under the root is served from it;
anything else (other methods, paths with no such file) goes to the wrapped
application. A directory is served by its `index.html`.

What it sends:
- `Content-Type` from the extension (`application/octet-stream` if
  unknown), `Content-Length`, `Last-Modified`, a weak `ETag` (modification
  time and size: a same-size edit within the timestamp's resolution would
  keep both, so it can't be a strong validator), `Accept-Ranges: bytes`,
  `X-Content-Type-Options: nosniff`, and `Cache-Control` if one was given.
- 304 Not Modified for `If-None-Match` (weak comparison: any listed tag, or
  `*`) or, failing that, an exactly matching `If-Modified-Since`.
- 206 Partial Content for one byte range (`bytes=a-b`, `a-`, `-n`), 416 for
  a range that starts past the end. Several ranges get the whole file
  (200), as RFC 9110 allows. With `If-Range` the range is honoured only on
  a strong match: never an ETag (they are weak), and a date only if it is
  the file's `Last-Modified` and that is at least a second old (RFC 9110
  8.8.2.2).

What it refuses (the request goes to the wrapped application instead, as
for a missing file): paths with `..`, empty or `.`-prefixed segments
(dotfiles), NUL or malformed percent-escapes, and anything whose canonical
path (`realpath`, symlinks resolved) is outside the root.

The body is read with `pread` 64 kB at a time and sent with
`Response.send`, which works the same over HTTP/1.1, HTTP/2 and TLS. A read
from a cold disk blocks the worker while it lasts (no asynchronous file
I/O yet); `sendfile` for plain HTTP/1.1 is a later optimisation.
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.platform.fs import FileInfo, S_IFDIR, S_IFREG, close_file, file_info, open_read, pread, real_path

from .app import App, Endpoint, ResponseInfo
from .buffer import ByteBuf
from .response import append_http_date, unix_time_seconds
from .server import Request, Response

comptime _CHUNK = 64 * 1024


struct Static[A: App](App):
    var app: Self.A
    var root: String
    """As given; made canonical (realpath) on each worker at `start`."""
    var prefix: String
    var cache_control: String

    def __init__(out self, var app: Self.A, root: StringSpan, prefix: StringSpan = "/", cache_control: StringSpan = ""):
        self.app = app^
        self.root = String(root)
        self.prefix = String(prefix)
        if not self.prefix.endswith("/"):
            self.prefix += "/"
        self.cache_control = String(cache_control)

    def start(mut self, worker: Int):
        var canonical = real_path(self.root)
        if canonical.byte_length() > 0:
            self.root = canonical
        self.app.start(worker)

    def stop(mut self):
        self.app.stop()

    def on_response(mut self, req: Request, info: ResponseInfo):
        self.app.on_response(req, info)

    def endpoint(mut self, req: Request) -> Endpoint:
        var m = req.method()
        if (m == "GET" or m == "HEAD") and resolve_file(self.root, self.prefix, req.path()).byte_length() > 0:
            # The handler is a plain function: it learns the root and
            # prefix from parameters naming this instance's own strings.
            req.add_param("*static-root", self.root)
            req.add_param("*static-prefix", self.prefix)
            req.add_param("*static-cache", self.cache_control)
            return Endpoint.task[_serve_file]()
        return self.app.endpoint(req)


def resolve_file(root: StringSpan, prefix: StringSpan, path: StringSpan) -> String:
    """The canonical path of the regular file `path` names under `root`
    (a directory's index.html), or empty."""
    if not path.startswith(prefix) and not (path == prefix[byte = 0 : prefix.byte_length() - 1]):
        return String()
    var rest = String(path[byte = prefix.byte_length() :]) if path.byte_length() >= prefix.byte_length() else String()
    var rel = _decode_path(rest)
    if rel.byte_length() == 0 and rest.byte_length() > 0:
        return String()  # malformed or forbidden
    var candidate = String(root) + "/" + rel
    var canonical = real_path(candidate)
    if not _inside(canonical, root):
        return String()
    var fd = open_read(canonical)
    if fd < 0:
        return String()
    var info = FileInfo(0, 0, 0)
    var ok = file_info(fd, info)
    close_file(fd)
    if not ok:
        return String()
    if info.kind == S_IFREG:
        return canonical
    if info.kind != S_IFDIR:
        return String()
    var index = real_path(canonical + "/index.html")
    if not _inside(index, root):
        return String()
    var ifd = open_read(index)
    if ifd < 0:
        return String()
    ok = file_info(ifd, info)
    close_file(ifd)
    return index if ok and info.kind == S_IFREG else String()


def _inside(canonical: String, root: StringSpan) -> Bool:
    if canonical.byte_length() == 0:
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
        if i == n or b[i] == UInt8(ord("/")):
            var seg_len = len(out) - seg_start
            if i < n or seg_len > 0:
                if seg_len == 0:
                    if i == n:
                        break  # a trailing slash: the directory itself
                    return String()
                if out[seg_start] == UInt8(ord(".")):
                    return String()
            if i == n:
                break
            out.append(UInt8(ord("/")))
            seg_start = len(out)
            i += 1
            continue
        var c = b[i]
        if c == UInt8(ord("%")):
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
    if len(out) > 0 and out[len(out) - 1] == UInt8(ord("/")):
        _ = out.pop()
    return String(unsafe_from_utf8=Span(out))


def content_type(path: StringSpan) -> StaticString:
    var dot = -1
    var b = path.as_bytes()
    for i in range(len(b)):
        if b[i] == UInt8(ord(".")):
            dot = i
        elif b[i] == UInt8(ord("/")):
            dot = -1
    if dot < 0:
        return "application/octet-stream"
    var ext = String(path[byte = dot + 1 :]).lower()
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
    var fd: Int
    """The open file to send from, or -1: the response is complete."""
    var offset: Int
    var length: Int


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
    if r.find(",") >= 0:
        return 0
    var dash = r.find("-")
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
def _prepare(req: Request, res: Response) -> _Plan:
    """Everything before the body: open the file, answer conditional and
    range requests, set the fields. The body (if any) is the plan's."""
    var path = resolve_file(req.param("*static-root"), req.param("*static-prefix"), req.path())
    var fd = open_read(path) if path.byte_length() > 0 else -1
    var info = FileInfo(0, 0, 0)
    if fd < 0 or not file_info(fd, info):
        if fd >= 0:
            close_file(fd)
        res.status(404)
        res.text("404 Not Found\n")
        return _Plan(-1, 0, 0)
    var etag = _etag(info)
    var modified = ByteBuf(32)
    append_http_date(modified, info.mtime)
    var last_modified = modified.to_string()
    res.header("ETag", etag)
    res.header("Last-Modified", last_modified)
    res.header("Accept-Ranges", "bytes")
    res.header("X-Content-Type-Options", "nosniff")
    var cache = req.param("*static-cache")
    if cache.byte_length() > 0:
        res.header("Cache-Control", cache)
    var inm = req.header("if-none-match")
    var not_modified = _etag_matches(inm, etag) if inm.byte_length() > 0 else req.header("if-modified-since") == last_modified
    if not_modified:
        close_file(fd)
        res.status(304)
        return _Plan(-1, 0, 0)
    res.header("Content-Type", content_type(path))
    var start = 0
    var end = info.size - 1
    var ranged = 0
    var range = req.header("range")
    if range.byte_length() > 0:
        # If-Range needs a strong match: our ETags are weak, so only a date
        # equal to Last-Modified that is at least a second old counts.
        var if_range = req.header("if-range")
        var strong_date = if_range == last_modified and info.mtime < unix_time_seconds() - 1
        if if_range.byte_length() == 0 or strong_date:
            ranged = _parse_range(range, info.size, start, end)
    if ranged < 0:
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
        close_file(fd)
        return _Plan(-1, 0, 0)
    return _Plan(fd, start, length)


@no_inline
def _new_chunk() -> Int:
    return Int(alloc(Layout[UInt8](count=_CHUNK)).unsafe_leak())


@no_inline
def _free_chunk(addr: Int):
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[UInt8](count=_CHUNK)))


@no_inline
def _finish(fd: Int, chunk: Int):
    close_file(fd)
    _free_chunk(chunk)


__async def _serve_file(req: Request, res: Response) -> Int:
    var plan = _prepare(req, res)
    var fd = plan.fd
    var offset = plan.offset
    var left = plan.length
    if fd < 0:
        return 0
    var chunk = _new_chunk()
    while True:
        var n = pread(fd, chunk, min(left, _CHUNK), offset)
        if n <= 0:
            _finish(fd, chunk)
            return 1  # the file shrank under us
        if __await res.send_bytes(chunk, n) != 0:
            _finish(fd, chunk)
            return 1
        offset += n
        left -= n
        if left == 0:
            _finish(fd, chunk)
            return 0
