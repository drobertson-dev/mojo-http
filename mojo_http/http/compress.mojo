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

Streamed responses (an async handler's `send`, a `Response.stream`
producer) are compressed by the same rules, less the two that need the
whole body (`min_size`, and getting smaller): the gzip header goes with the
head, each `send` is coded as it comes and flushed (so the client can read
everything sent so far, as for an event stream), and the last block and the
trailer go with the end. A piece is coded on its own, without matches into
earlier pieces, so a stream holds no compression state but a CRC and a
length. Not compressed: a streamed response with a declared length (it's
the handler's), and one whose first send is a file (`Static`'s, whose
pre-compressed twins serve that case instead)."""

from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.compress import Gzip

from .app import App, Endpoint, ResponseInfo
from .buffer import ByteBuf
from .parser import eq_ignore_case
from .response import ResponseFields, _until
from .server import Conn, ConnPtr, Request, Response, _ctx

comptime DEFAULT_LEVEL = 2
"""A quick lazy match, the measured trade on JSON: level 1 is about a quarter
larger (1,835 B a response against 1,448) for a third more speed, level 4 only
8% smaller (1,333 B) at much less. A bandwidth bill or a slow link may want more:
`Compress(app, level=...)`."""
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

    def head_hook(self) -> Bool:
        return self.app.head_hook()

    def on_head(mut self, req: Request, res: Response):
        self.app.on_head(req, res)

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


def _q_value(p: Int, start: Int, end: Int) -> Int:
    """The q in the parameters [start, end), in thousandths (1000 if none);
    0 for q=0 and anything malformed."""
    var i = start
    while i < end:
        while i < end and (_b(p + i) == 59 or _b(p + i) == 32 or _b(p + i) == 9):
            i += 1
        if i + 1 < end and (_b(p + i) | 32) == 113 and _b(p + i + 1) == 61:  # q=
            var k = i + 2
            if k >= end:
                return 0
            var whole = _b(p + k) - 48
            if whole < 0 or whole > 1:
                return 0
            var q = whole * 1000
            k += 1
            if k < end and _b(p + k) == 46:  # .
                k += 1
                var scale = 100
                while k < end and _b(p + k) >= 48 and _b(p + k) <= 57 and scale > 0:
                    q += (_b(p + k) - 48) * scale
                    scale //= 10
                    k += 1
            return min(q, 1000)
        while i < end and _b(p + i) != 59:
            i += 1
    return 1000


def coding_q(p: Int, n: Int, coding: StringSpan) -> Int:
    """A coding's quality, in thousandths."""
    return _qualities[False](p, n, coding, "")[0]


def _qualities[pair: Bool](p: Int, n: Int, coding: StringSpan, other: StringSpan) -> Tuple[Int, Int]:
    """How much an `Accept-Encoding` value wants `coding` (RFC 9110 12.5.3),
    in thousandths: its own q, else `*`'s, else 0."""
    var named = -1
    var second = -1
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
        var nl = name_end - start
        if nl == coding.byte_length() and eq_ignore_case(p + start, nl, coding):
            named = _q_value(p, name_end, end)
        elif pair and nl == other.byte_length() and eq_ignore_case(p + start, nl, other):
            second = _q_value(p, name_end, end)
        elif nl == 1 and _b(p + start) == 42:  # *
            star = _q_value(p, name_end, end)
    var fallback = max(star, 0)
    return (named if named >= 0 else fallback, second if second >= 0 else fallback)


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
    if n <= 0:
        return False
    var end = _until[59](Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p), 0, n)
    var start = 0
    _trim(p, start, end)
    var t = p + start
    var tn = end - start
    if _starts_with(t, tn, "text/"):
        return True
    if _ends_with(t, tn, "+json") or _ends_with(t, tn, "+xml"):
        return True
    # The suffixes above also cover image/svg+xml and
    # application/graphql-response+json. Keep the remaining names literal.
    return (
        eq_ignore_case(t, tn, "application/json")
        or eq_ignore_case(t, tn, "application/javascript")
        or eq_ignore_case(t, tn, "application/ecmascript")
        or eq_ignore_case(t, tn, "application/x-javascript")
        or eq_ignore_case(t, tn, "application/xml")
        or eq_ignore_case(t, tn, "application/wasm")
        or eq_ignore_case(t, tn, "application/x-ndjson")
        or eq_ignore_case(t, tn, "image/x-icon")
        or eq_ignore_case(t, tn, "font/ttf")
        or eq_ignore_case(t, tn, "font/otf")
    )


def contains_ignore_case(p: Int, n: Int, word: StringSpan) -> Bool:
    var k = word.byte_length()
    for i in range(n - k + 1):
        if eq_ignore_case(p + i, k, word):
            return True
    return False


# ------------------------------------------------- the server's side


struct _Compressor(Movable):
    """A worker's gzip coder, a buffer swapped with each body it codes (so
    no copy is made), one a file's piece is read into, and one for a
    WebSocket message's coded payload."""

    var gzip: Gzip
    var spare: ByteBuf
    var file_in: ByteBuf
    var ws_out: ByteBuf

    def __init__(out self):
        self.gzip = Gzip(DEFAULT_LEVEL)
        self.spare = ByteBuf(4096)
        self.file_in = ByteBuf(0)
        self.ws_out = ByteBuf(0)


comptime _CompressorPtr = Pointer[_Compressor, MutUntrackedOrigin]


def compressor_free(addr: Int):
    if addr == 0:
        return
    var p = _CompressorPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Compressor].single()))


def _field(p: Int, n: Int, name: StringSpan, mut value: Int, mut value_len: Int) -> Bool:
    """The first `Name: value` line in [p, p + n) with this name."""
    var lines = ResponseFields(p, n)
    while lines.next[False]():
        if eq_ignore_case(lines.name, lines.name_len, name):
            value = lines.value
            value_len = lines.value_len
            return True
    return False


def _compressor(c: ConnPtr) -> _CompressorPtr:
    var ctx = _ctx(c[].ctx)
    if ctx[].gzip == 0:
        var mem = alloc(Layout[_Compressor].single())
        mem.unsafe_ptr().unsafe_write(_Compressor())
        ctx[].gzip = Int(mem^.unsafe_leak())
    return _CompressorPtr(unsafe_from_address=ctx[].gzip)


def code_message(req: Request, zlib: Bool, src: Int, n: Int, mut out: ByteBuf) -> Bool:
    """Append the `n` bytes at `src`, coded by the worker's coder (made
    the first time, as `Compress` makes it), to `out`: a gzip member, or
    with `zlib` a zlib stream (RFC 1950: what gRPC's and HTTP's "deflate"
    name). False if the request is over."""
    var a = req._c()
    if a == 0:
        return False
    var z = _compressor(ConnPtr(unsafe_from_address=a))
    z[].gzip.deflater.set_level(DEFAULT_LEVEL)
    if not zlib:
        z[].gzip.compress(src, n, out)
        return True
    out.append_byte(0x78)  # deflate, a 32 KiB window
    out.append_byte(0x01)  # the fastest level; check bits (0x7801 % 31 == 0)
    z[].gzip.deflater.compress(src, n, out)
    var adler = _adler32(src, n)
    out.append_byte(UInt8((adler >> 24) & 0xFF))
    out.append_byte(UInt8((adler >> 16) & 0xFF))
    out.append_byte(UInt8((adler >> 8) & 0xFF))
    out.append_byte(UInt8(adler & 0xFF))
    return True


def _adler32(p: Int, n: Int) -> UInt32:
    var a: UInt32 = 1
    var b: UInt32 = 0
    var i = 0
    while i < n:
        var stop = min(n, i + 5552)  # no overflow before the modulo (zlib's NMAX)
        while i < stop:
            a += UInt32(_b(p + i))
            b += a
            i += 1
        a %= 65521
        b %= 65521
    return (b << 16) | a


def _accepted(c: ConnPtr) -> Bool:
    """The request's Accept-Encoding takes gzip (HTTP/2 lays its fields out
    as HTTP/1.1's)."""
    var base = c[].inbuf.ptr()
    for i in range(c[].head.header_count()):
        if eq_ignore_case(base + c[].head.headers[4 * i], c[].head.headers[4 * i + 1], "accept-encoding"):
            return accepts_gzip(base + c[].head.headers[4 * i + 2], c[].head.headers[4 * i + 3])
    return False


def _weaken_etag(c: ConnPtr):
    """A strong ETag names the uncoded body; the coded one gets it weak."""
    var hp = c[].resp_headers.read_ptr()
    var hn = c[].resp_headers.readable()
    var v = 0
    var vn = 0
    if _field(hp, hn, "etag", v, vn) and not (vn >= 2 and _b(v) == 87 and _b(v + 1) == 47):  # W/
        var at = v - hp
        var fields = ByteBuf(hn + 2)
        fields.append(hp, at)
        fields.append_str("W/")
        fields.append(v, hn - at)
        swap(c[].resp_headers, fields)


def _eligible(ref c: Conn) -> Bool:
    """The rules a response's own status and fields decide (the module
    docs): no coding of its own, no no-transform, a type that compresses."""
    var code = c.status
    if code < 200 or code == 204 or code == 206 or code == 304:
        return False
    if c.declared_len >= 0:
        return False  # a length of its own is the handler's to keep
    # Look for all three in one pass. As in a field lookup, the first
    # occurrence of a name supplies its value. Content-Encoding anywhere
    # rules out applying a second coding.
    var lines = ResponseFields(c.resp_headers.read_ptr(), c.resp_headers.readable())
    var have_cache_control = False
    var media = 0
    var media_len = 0
    while lines.next[False]():
        if eq_ignore_case(lines.name, lines.name_len, "content-encoding"):
            return False
        if not have_cache_control and eq_ignore_case(lines.name, lines.name_len, "cache-control"):
            have_cache_control = True
            if contains_ignore_case(lines.value, lines.value_len, "no-transform"):
                return False
        if media == 0 and eq_ignore_case(lines.name, lines.name_len, "content-type"):
            media = lines.value
            media_len = lines.value_len
    return media != 0 and compressible_type(media, media_len)


def _start_stream(c: ConnPtr, level: Int):
    """A streamed response's head is about to go: code it if allowed, the
    body set before its first send (if any) becoming the first piece."""
    if not _eligible(c[]):
        return
    c[].resp_headers.append_str("Vary: Accept-Encoding\r\n")
    if not _accepted(c):
        return
    c[].resp_headers.append_str("Content-Encoding: gzip\r\n")
    _weaken_etag(c)
    if c[].is_head:
        return  # a GET's fields, and no body to code
    c[].zstream = True
    c[].zlevel = level
    c[].zcrc = 0
    c[].zsize = 0
    var z = _compressor(c)
    z[].spare.clear()
    Gzip.start_stream(z[].spare)
    var n = c[].resp_body.readable()
    if n > 0:
        z[].gzip.deflater.set_level(level)
        c[].zcrc = z[].gzip.piece(c[].resp_body.read_ptr(), n, c[].zcrc, z[].spare)
        c[].zsize = n
    swap(c[].resp_body, z[].spare)


def compress_piece(c: ConnPtr, src: Int, n: Int, mut size: Int) -> Int:
    """Code the next `n` bytes of a compressed stream: their address in the
    worker's spare buffer, valid until the next coding; `size` gets their
    length."""
    var z = _compressor(c)
    z[].spare.clear()
    z[].gzip.deflater.set_level(c[].zlevel)
    c[].zcrc = z[].gzip.piece(src, n, c[].zcrc, z[].spare)
    c[].zsize += n
    size = z[].spare.readable()
    return z[].spare.read_ptr()


def compress_file_piece(c: ConnPtr, fd: Int, offset: Int, n: Int, mut got: Int, mut size: Int) -> Int:
    """`Response.send_file` within a compressed stream: up to 64 KiB of the
    file read and coded as a piece (`compress_piece`); `got` gets the bytes
    read (0 or less: the read failed)."""
    from mojo_http.platform.fs import pread

    var z = _compressor(c)
    var m = min(n, 65536)
    z[].file_in.clear()
    z[].file_in.reserve(m)
    got = pread(fd, z[].file_in.write_ptr(), m, offset)
    if got <= 0:
        size = 0
        return 0
    z[].file_in.commit(got)
    return compress_piece(c, z[].file_in.read_ptr(), got, size)


def stream_end(c: ConnPtr, mut size: Int) -> Int:
    """A compressed stream's last block and trailer, as `compress_piece`
    returns a piece."""
    var z = _compressor(c)
    z[].spare.clear()
    Gzip.end_stream(c[].zcrc, c[].zsize, z[].spare)
    size = z[].spare.readable()
    return z[].spare.read_ptr()


@no_inline
def compress_buffered(c: ConnPtr):
    """Code a buffered response's body with gzip, when `Compress` asked for
    it and the response and request allow it (see the module docs). Called
    once, as HTTP/1.1 or HTTP/2 assembles the response."""
    var level = c[].compress_level
    if level == 0:
        return
    c[].compress_level = 0
    if c[].streaming:
        _start_stream(c, level)
        return
    var n = c[].resp_body.readable()
    if n < c[].compress_min:
        return  # first: the cheapest test, and most small answers end here
    if not _eligible(c[]):
        return
    c[].resp_headers.append_str("Vary: Accept-Encoding\r\n")
    if not _accepted(c):
        return
    var z = _compressor(c)
    z[].gzip.deflater.set_level(level)
    z[].spare.clear()
    z[].gzip.compress(c[].resp_body.read_ptr(), n, z[].spare)
    if z[].spare.readable() >= n:
        return  # no smaller: sent as it is
    swap(c[].resp_body, z[].spare)
    c[].resp_headers.append_str("Content-Encoding: gzip\r\n")
    _weaken_etag(c)


# ------------------------------------- WebSockets' permessage-deflate


comptime WS_LEVEL = 1
"""The level WebSocket messages are coded at: a message is small and answers
are expected at once, so the fastest."""


def ws_deflate(c: ConnPtr, src: Int, n: Int, window_bits: Int, mut size: Int) -> Int:
    """The `n` bytes at `src` coded as a permessage-deflate payload (RFC
    7692, 7.2.1): deflate blocks and a sync flush, its 00 00 FF FF
    dropped, every match closer than 2^window_bits. Each message is coded
    on its own, by the worker's coder (the server answers
    server_no_context_takeover). The payload's address, in a buffer of the
    worker's that the next coding reuses; `size` gets its length."""
    var z = _compressor(c)
    z[].ws_out.clear()
    z[].gzip.deflater.set_level(WS_LEVEL)
    z[].gzip.deflater.compress(src, n, z[].ws_out, final=False, window_bits=window_bits)
    size = z[].ws_out.readable() - 4
    return z[].ws_out.read_ptr()


def ws_inflate(c: ConnPtr, src: Int, n: Int, mut out: ByteBuf, limit: Int, dict: Int, dict_len: Int) -> Int:
    """`Inflater.inflate_message` by the worker's decoder."""
    return _compressor(c)[].gzip.inflater.inflate_message(src, n, out, limit, dict, dict_len)
