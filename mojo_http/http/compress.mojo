"""Response compression: `Compress` wraps an application so that its
buffered responses go out gzip-coded to clients that accept it:

    serve(Compress(app^), "0.0.0.0", 8000)

The server decides per response, when it assembles one (HTTP/1.1 and
HTTP/2 alike), coding the body with `mojo_http.compress` (one compressor
per worker). A response is compressed when:
- the request's `Accept-Encoding` takes gzip (`gzip` or `*` with a q above
  zero, and gzip not refused with q=0);
- its status isn't 1xx, 204, 206 or 304;
- its body is `min_size` bytes or more (1 KiB by default);
- it doesn't set `Content-Encoding` itself, or `Cache-Control:
  no-transform`;
- its `Content-Type` is one that compresses: text, JSON, JavaScript, XML
  and the `+json` and `+xml` types, SVG, WebAssembly;
- and the coded body is smaller.

It then carries `Content-Encoding: gzip`, its length is the coded body's,
and a strong `ETag` becomes weak (the coded body is another
representation). Every response that passes the type, size and status
checks gets `Vary: Accept-Encoding`, whatever this client accepts. A HEAD
is coded as its GET would be, for the same fields.

Streamed responses (an async handler's `send`, `Static`'s files) aren't
compressed yet."""

from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.compress import Gzip

from .app import App, Endpoint, ResponseInfo
from .buffer import ByteBuf
from .parser import eq_ignore_case
from .server import ConnPtr, Request, _ctx

comptime DEFAULT_LEVEL = 1
"""The fastest, as nginx's default: about a fifth larger than level 4 on
JSON, at 1.6 times the speed."""
comptime DEFAULT_MIN_SIZE = 1024


struct Compress[A: App](App):
    var app: Self.A
    var level: Int
    var min_size: Int

    def __init__(out self, var app: Self.A, level: Int = DEFAULT_LEVEL, min_size: Int = DEFAULT_MIN_SIZE):
        """`level` 1 (fastest) to 9 (smallest), as zlib's."""
        self.app = app^
        self.level = max(1, min(level, 9))
        self.min_size = max(0, min_size)

    def start(mut self, worker: Int):
        self.app.start(worker)

    def stop(mut self):
        self.app.stop()

    def on_response(mut self, req: Request, info: ResponseInfo):
        self.app.on_response(req, info)

    def endpoint(mut self, req: Request) -> Endpoint:
        req.compress_response(self.level, self.min_size)
        return self.app.endpoint(req)


@always_inline
def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _trim(p: Int, mut start: Int, mut end: Int):
    while start < end and (_b(p + start) == 32 or _b(p + start) == 9):
        start += 1
    while end > start and (_b(p + end - 1) == 32 or _b(p + end - 1) == 9):
        end -= 1


def _q_zero(p: Int, start: Int, end: Int) -> Bool:
    """Whether the parameters in [start, end) (after the coding's name)
    include a q of zero: q=0, q=0., q=0.0 and so on."""
    var i = start
    while i < end:
        while i < end and (_b(p + i) == 59 or _b(p + i) == 32 or _b(p + i) == 9):
            i += 1
        if i + 1 < end and (_b(p + i) | 32) == 113 and _b(p + i + 1) == 61:  # q=
            var k = i + 2
            if k >= end or _b(p + k) != 48:
                return False
            k += 1
            if k < end and _b(p + k) == 46:  # .
                k += 1
                while k < end and _b(p + k) == 48:
                    k += 1
            return k >= end or _b(p + k) == 59 or _b(p + k) == 32 or _b(p + k) == 9
        while i < end and _b(p + i) != 59:
            i += 1
    return False


def accepts_gzip(p: Int, n: Int) -> Bool:
    """Whether an `Accept-Encoding` value takes gzip (RFC 9110 12.5.3)."""
    var gzip = -1  # -1 not named, 0 refused, 1 taken
    var star = -1
    var i = 0
    while i < n:
        var start = i
        while i < n and _b(p + i) != 44:  # ,
            i += 1
        var end = i
        i += 1
        _trim(p, start, end)
        var name_end = start
        while name_end < end and _b(p + name_end) != 59 and _b(p + name_end) != 32 and _b(p + name_end) != 9:
            name_end += 1
        var taken = 0 if _q_zero(p, name_end, end) else 1
        var nl = name_end - start
        if (nl == 4 and eq_ignore_case(p + start, 4, "gzip")) or (nl == 6 and eq_ignore_case(p + start, 6, "x-gzip")):
            gzip = taken
        elif nl == 1 and _b(p + start) == 42:  # *
            star = taken
    if gzip >= 0:
        return gzip == 1
    return star == 1


def _ends_with(p: Int, n: Int, suffix: StringSpan) -> Bool:
    var k = suffix.byte_length()
    return n >= k and eq_ignore_case(p + n - k, k, suffix)


def _starts_with(p: Int, n: Int, prefix: StringSpan) -> Bool:
    var k = prefix.byte_length()
    return n >= k and eq_ignore_case(p, k, prefix)


def compressible_type(p: Int, n: Int) -> Bool:
    """Whether a `Content-Type` value names a media type that compresses."""
    var end = 0
    while end < n and _b(p + end) != 59:
        end += 1
    var start = 0
    _trim(p, start, end)
    var t = p + start
    var tn = end - start
    if _starts_with(t, tn, "text/"):
        return True
    if _ends_with(t, tn, "+json") or _ends_with(t, tn, "+xml"):
        return True
    var known = [
        "application/json", "application/javascript", "application/ecmascript", "application/x-javascript",
        "application/xml", "application/wasm", "application/x-ndjson", "application/graphql-response+json",
        "image/svg+xml", "image/x-icon", "font/ttf", "font/otf",
    ]
    for k in known:
        if tn == k.byte_length() and eq_ignore_case(t, tn, k):
            return True
    return False


def contains_ignore_case(p: Int, n: Int, word: StringSpan) -> Bool:
    var k = word.byte_length()
    for i in range(n - k + 1):
        if eq_ignore_case(p + i, k, word):
            return True
    return False


# ------------------------------------------------- the server's side


struct _Compressor(Movable):
    """A worker's gzip coder, and a buffer swapped with each body it codes
    (so no copy is made)."""

    var gzip: Gzip
    var spare: ByteBuf

    def __init__(out self):
        self.gzip = Gzip(DEFAULT_LEVEL)
        self.spare = ByteBuf(4096)


comptime _CompressorPtr = Pointer[_Compressor, MutUntrackedOrigin]


def compressor_free(addr: Int):
    if addr == 0:
        return
    var p = _CompressorPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Compressor].single()))


def _field(p: Int, n: Int, name: StringSpan, mut value: Int, mut value_len: Int) -> Bool:
    """The first `Name: value` line in [p, p + n) with this name."""
    var i = 0
    while i < n:
        var colon = i
        while colon < n and _b(p + colon) != 58:
            colon += 1
        var eol = colon
        while eol < n and _b(p + eol) != 13:
            eol += 1
        if colon < n and eq_ignore_case(p + i, colon - i, name):
            var v = colon + 1
            while v < eol and _b(p + v) == 32:
                v += 1
            value = p + v
            value_len = eol - v
            return True
        i = eol + 2
    return False


@no_inline
def compress_buffered(c: ConnPtr):
    """Code a buffered response's body with gzip, when `Compress` asked for
    it and the response and request allow it (see the module docs). Called
    once, as HTTP/1.1 or HTTP/2 assembles the response."""
    var level = c[].compress_level
    if level == 0:
        return
    c[].compress_level = 0
    var code = c[].status
    if code < 200 or code == 204 or code == 206 or code == 304:
        return
    if c[].streaming or c[].declared_len >= 0:
        return  # a length of its own is the handler's to keep
    var n = c[].resp_body.readable()
    if n < c[].compress_min:
        return
    var hp = c[].resp_headers.read_ptr()
    var hn = c[].resp_headers.readable()
    var v = 0
    var vn = 0
    if _field(hp, hn, "content-encoding", v, vn):
        return
    if _field(hp, hn, "cache-control", v, vn) and contains_ignore_case(v, vn, "no-transform"):
        return
    if not _field(hp, hn, "content-type", v, vn) or not compressible_type(v, vn):
        return
    c[].resp_headers.append_str("Vary: Accept-Encoding\r\n")
    # The request's Accept-Encoding (HTTP/2 lays its fields out the same way).
    var base = c[].inbuf.ptr()
    var accepted = False
    for i in range(c[].head.header_count()):
        if eq_ignore_case(base + c[].head.headers[4 * i], c[].head.headers[4 * i + 1], "accept-encoding"):
            accepted = accepts_gzip(base + c[].head.headers[4 * i + 2], c[].head.headers[4 * i + 3])
            break
    if not accepted:
        return
    var ctx = _ctx(c[].ctx)
    if ctx[].gzip == 0:
        var mem = alloc(Layout[_Compressor].single())
        mem.unsafe_ptr().unsafe_write(_Compressor())
        ctx[].gzip = Int(mem^.unsafe_leak())
    var z = _CompressorPtr(unsafe_from_address=ctx[].gzip)
    z[].gzip.deflater.set_level(level)
    z[].spare.clear()
    z[].gzip.compress(c[].resp_body.read_ptr(), n, z[].spare)
    if z[].spare.readable() >= n:
        return  # no smaller: sent as it is
    swap(c[].resp_body, z[].spare)
    c[].resp_headers.append_str("Content-Encoding: gzip\r\n")
    # A strong ETag names the uncoded body; the coded one gets it weakened.
    hp = c[].resp_headers.read_ptr()
    hn = c[].resp_headers.readable()
    if _field(hp, hn, "etag", v, vn) and not (vn >= 2 and _b(v) == 87 and _b(v + 1) == 47):  # W/
        var at = v - hp
        var fields = ByteBuf(hn + 2)
        fields.append(hp, at)
        fields.append_str("W/")
        fields.append(v, hn - at)
        swap(c[].resp_headers, fields)
