"""Multipart form bodies, for routes with Form or File inputs.

A route with Form or File inputs reads a multipart body as it arrives
(`read`), into a `_Spool`, by the grammar of python-multipart (Starlette's
parser), so that a body FastAPI refuses (400, "Invalid multipart data.")
is refused here too:
- the body starts with the delimiter (after a CR or LF, the parser skips
  to the first `-`), and the delimiter line ends with CRLF; `--` instead
  ends the form, and what follows is ignored;
- a part's headers are a token, a colon, spaces, a value and CRLF each, at
  most 8 of at most 4224 bytes; a blank line ends them;
- a part's data runs to CRLF and the delimiter, then CRLF (the next part)
  or `--` (the end); anything else after the delimiter is data;
- a body that ends early drops its unfinished part.
Starlette's rules on top: each part has a Content-Disposition `name` (400
if not), and one with a `filename` is a file. Text parts are kept in
memory, up to 1 MiB; file parts too, up to _SPOOL_SIZE, then on disk, as
Starlette's SpooledTemporaryFile. Starlette makes a file for each such
part; here a body has one temporary file (`_spool_file`: a random name,
created exclusively, mode 0600), made when its first part goes to disk,
and each part on disk is a range of it, so a body holds one descriptor
however many of its parts are on disk. At most 1000 files and 1000
fields.

Two limits of the server's own, both settings (`ServerConfig`): the body
is at most `max_upload` bytes (256 MiB; an `Api`'s own `max_upload`
instead, if set), and at most `max_upload_memory` of it is in memory
(8 MiB of its files, and as much again of its other fields, as Go's
`ParseMultipartForm` counts them). A file part that would take the files
past that goes to the temporary file at once, however small; fields past
it are refused (413). So what one request can make the server hold before
any dependency has seen it is that, and the rest is on disk."""

from std.collections import Set
from std.collections.string.string_span import get_static_string
from std.ffi import _Global
from std.memory import ArcPointer, dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.ffi import c_int, external_call
from std.tempfile import gettempdir
from std.sys import stderr
from mojo_http.platform.file import sys_write
from mojo_http.platform.fs import create_new_file
from mojo_http.platform.socket import EINTR, errno
from mojo_http.http import App, Context, Endpoint, ERR_TOO_LARGE, Handler, Request, Response, ResponseInfo, Router
from mojo_http.http.server import (
    app_work_begin,
    app_work_end,
    app_work_track,
    app_work_untrack,
    cleanup_context,
    close_cleanup_context,
    request_ends_after_write,
    worker_drain_deadline,
)
from mojo_http.runtime.ops import cancel_requested
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT
from .json import (
    K_LIST,
    K_MODEL,
    K_NONE,
    K_OPTIONAL,
    K_BOOL,
    K_FLOAT,
    K_INT,
    K_STRING,
    K_CHOICE,
    K_DATE,
    K_DATETIME,
    K_INT_CHOICE,
    K_UUID,
    JsonReader,
    bound_error,
    chars,
    choice_error,
    int_choice_error,
    invalid_error,
    INT_OK,
    INT_SIZE,
    float_text,
    int_text,
    is_integer_text,
    decode,
    detail_json,
    drop,
    encode,
    send_json,
    error_json,
    kind,
    length_error,
    pattern_error,
    parse_bool,
    parse_float,
    parse_int,
    put,
    quote,
    span,
    zero,
)
from .rules import (
    HIGH,
    LOW,
    NO_DEFAULT,
    Checked,
    Choice,
    Enum,
    Field,
    IntChoice,
    IntEnum,
    IntOneOf,
    Map,
    OneOf,
    is_choice,
    is_int_choice,
    matches,
    pattern_refusal,
    NO_PATTERN,
)
from .types import (
    Date,
    DateTime,
    Invalid,
    UUID,
    date_from_text,
    datetime_from_text,
    uuid_from_text,
)
from .schema import (
    HTTP_VALIDATION_ERROR,
    constraint_keys,
    default_json,
    inject,
    with_default,
    VALIDATION_ERROR,
    Schemas,
    schema,
    snake,
    oauth2_redirect_page,
    swagger_page,
    title,
    with_title,
    words,
)

from .api import (
    HTTPException,
    UploadFile,
    _Query,
    _SpoolFile,
    _ApiRoutePtr,
    _FormData,
    _Part,
    _eff_has_form_tree,
    _has_form,
    _index,
    _loc,
    _option,
    _overrides_of,
    _route_rec,
    _text,
    _media_type,
    _urlencoded_problem,
)


comptime _SPOOL_SIZE = 1024 * 1024

comptime _MAX_PART = 1024 * 1024

comptime _MAX_FILES = 1000

comptime _MAX_FIELDS = 1000

comptime _MAX_HEADERS = 8

comptime _MAX_HEADER_SIZE = 4096 + 128

comptime ERR_FORM = -4000
"""`_Spool`: a form FastAPI refuses (answered 400, in Starlette's words)."""

comptime _INVALID = "Invalid multipart data."

comptime _S_START = 0  # nothing yet

comptime _S_SKIP = 1  # after a leading CR or LF: to the first "-"

comptime _S_FIRST = 2  # the first delimiter

comptime _S_HEAD = 3

comptime _S_BODY = 4

comptime _S_DONE = 5

struct _Stored(Movable):
    """A file part's content: `data` in memory, or `size` bytes at `offset`
    of the spool's temporary file (`on_disk`)."""

    var size: Int
    var data: List[UInt8]
    var on_disk: Bool
    var offset: Int

    def __init__(out self):
        self.size = 0
        self.data = List[UInt8]()
        self.on_disk = False
        self.offset = 0

struct _Spool(Movable):
    """A multipart body, parsed as it arrives."""

    var delim: List[UInt8]
    """`--` and the boundary."""
    var state: Int
    var buf: List[UInt8]
    """Bytes kept for the next chunk: a line or a delimiter not yet whole."""
    var parts: List[_Part]
    var files: List[_Stored]
    var head_names: List[String]
    """The current part's headers, lowercase, and their values."""
    var head_values: List[List[UInt8]]
    var name: String
    var file: Bool
    var filename: String
    var content_type: Optional[String]
    var text: List[UInt8]
    var current: _Stored
    var disk: Optional[ArcPointer[_SpoolFile]]
    """The body's temporary file as this spool made it, once a part has
    gone to disk, or None: it is written and read through this, never
    opened again by its name. The parts' `UploadFile`s share it, and it is
    this spool that closes it."""
    var path: String
    """Its name, or empty."""
    var written: Int
    """Bytes written to it: where the next part on disk starts."""
    var total: Int
    var limit: Int
    var memory: Int
    """The most bytes of the body's files kept in memory, and of its other
    fields (`ServerConfig.max_upload_memory`)."""
    var file_memory: Int
    """Bytes of file parts in memory now (a part gone to its file has none)."""
    var text_memory: Int
    """Bytes of the other fields, all of which are in memory."""
    var file_count: Int
    var fields: Int
    var error: Int
    var problem: String
    """Starlette's words for why the form is refused (FastAPI's 400)."""

    def __init__(out self, boundary: Span[UInt8, _], limit: Int, memory: Int = 8 * 1024 * 1024):
        self.delim = List[UInt8]("--".as_bytes())
        for b in boundary:
            self.delim.append(b)
        self.state = _S_START
        self.buf = List[UInt8]()
        self.parts = List[_Part]()
        self.files = List[_Stored]()
        self.head_names = List[String]()
        self.head_values = List[List[UInt8]]()
        self.name = String()
        self.file = False
        self.filename = String()
        self.content_type = None
        self.text = List[UInt8]()
        self.current = _Stored()
        self.disk = None
        self.path = String()
        self.written = 0
        self.total = 0
        self.limit = limit
        self.memory = memory
        self.file_memory = 0
        self.text_memory = 0
        self.file_count = 0
        self.fields = 0
        self.error = 0
        self.problem = String()

    def fail(mut self, problem: StringSpan):
        if self.error == 0:
            self.error = ERR_FORM
            self.problem = String(problem)

    def too_large(mut self):
        """More than the server takes (413), where `fail` is a form FastAPI
        refuses (400)."""
        if self.error == 0:
            self.error = ERR_TOO_LARGE

def _spool_at(addr: Int) -> Pointer[_Spool, MutUntrackedOrigin]:
    return Pointer[_Spool, MutUntrackedOrigin](unsafe_from_address=addr)

def _find_in(b: List[UInt8], at: Int, needle: Span[UInt8, _], crlf: Bool) -> Int:
    """Where `needle` (after a CRLF, if `crlf`) starts in `b`, from `at`;
    -1 if not."""
    var m = len(needle) + (2 if crlf else 0)
    var n = len(b)
    var i = at
    while i + m <= n:
        var k = 0
        if crlf:
            if b[i] != 0x0D or b[i + 1] != 0x0A:
                i += 1
                continue
            k = 2
        var same = True
        for j in range(len(needle)):
            if b[i + k + j] != needle[j]:
                same = False
                break
        if same:
            return i
        i += 1
    return -1


# ------------------------------------------- header parameters (Starlette's)

@no_inline
def _route_forms[R: AnyType](req: Request) -> Bool:
    """Whether R has Form or File inputs (with overrides, in the effective
    graph)."""
    var forms = _has_form[R]()
    var rec = _route_rec(req)
    if rec != 0:
        forms = _ApiRoutePtr(unsafe_from_address=rec)[].forms
    elif not forms:
        var reg = _overrides_of(req)
        forms = reg != 0 and _eff_has_form_tree[R](reg)
    return forms


@no_inline
def _form_code[R: AnyType](req: Request, code: Int, spool: Int) -> Int:
    """The body's outcome `code`, or ERR_FORM for an urlencoded body of a
    route with Form or File inputs that Starlette's form parser refuses
    (`_urlencoded_problem`): FastAPI's 400, before any dependency. (A
    multipart one is checked as it arrives, by its `_Spool`.)"""
    if code != 0 or spool != 0 or not _route_forms[R](req):
        return code
    if _media_type(req.header("content-type")) != "application/x-www-form-urlencoded":
        return code
    var b = req.body_bytes()
    if _urlencoded_problem(Int(b.unsafe_ptr()), len(b)).byte_length() > 0:
        return ERR_FORM
    return code


def _open_spool[R: AnyType](req: Request) -> Int:
    """A `_Spool` for the request's body, if R has Form or File inputs and
    the body is multipart; else 0 (the body is collected, as for any
    route). Without a boundary, the spool refuses it. With overrides, the
    forms of the effective graph."""
    if _route_forms[R](req):
        var ct = req.header_bytes("content-type")
        var media = _media_type(StringSlice(unsafe_from_utf8=ct)) if _utf8(ct) else String()
        if media != "multipart/form-data":
            return 0
        var boundary = _option(ct, "boundary")
        var config = req.server_config()
        # The Api's own limit, if it has set one; else the server's setting.
        var limit = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=Int(req.param("*upload").unsafe_ptr()))[]
        if limit <= 0:
            limit = config.max_upload
        var p = unsafe_alloc[_Spool](1)
        p.unsafe_write(
            _Spool(Span(boundary.value()) if boundary else Span[UInt8, ImmUntrackedOrigin](), limit, config.max_upload_memory)
        )
        if _declared_length(req.header_bytes("content-length")) > limit:
            # The body says itself that it is more than the server takes:
            # refused now (`_spool_declined`), not when that much of it has
            # been received and written to disk.
            p[].too_large()
        if not boundary:
            p[].fail("Missing boundary in multipart.")
        return Int(p)
    return 0

def _declared_length(value: Span[UInt8, _]) -> Int:
    """A Content-Length's number, or -1 when there is none or it isn't one
    (the server has refused a request whose framing it couldn't read; what
    such a body turns out to hold is counted as it arrives). One too long
    to be an Int is more than any limit."""
    if len(value) == 0:
        return -1
    var n = 0
    for k in range(len(value)):
        var c = Int(value[k])
        if c < 0x30 or c > 0x39:
            return -1
        if k >= 18:
            return 1 << 62
        n = n * 10 + (c - 0x30)
    return n

@no_inline
def _spool_declined(spool: Int) -> Int:
    """Before the first read: ERR_TOO_LARGE for a body whose declared
    length is past the upload limit, else 0. Nothing of such a body is
    read, and a client that asked first (`Expect: 100-continue`) is
    answered 413, not told to send it: reading is what says continue."""
    if spool == 0:
        return 0
    return ERR_TOO_LARGE if _spool_at(spool)[].error == ERR_TOO_LARGE else 0

def _utf8(b: Span[UInt8, _]) -> Bool:
    try:
        _ = StringSlice(from_utf8=b)
        return True
    except:
        return False

def _spool_file(mut path: String) raises -> Int:
    """A new, empty file for a body's parts on disk, open: its
    descriptor, and its name in `path`. The name comes from the system's
    random source, and the file is created by this call or not at all (a
    symbolic link left at the name is refused too), for its owner only."""
    var dir = gettempdir()
    if not dir:
        raise Error("no temporary directory")
    comptime DIGITS = "0123456789abcdef"
    for _ in range(100):
        var raw = List[UInt8](length=16, fill=0)
        if external_call["getentropy", c_int](raw.unsafe_ptr(), 16) != 0:
            raise Error("no random bytes for a temporary file's name")
        var name = String(dir.value(), "/mojo-http-upload-")
        for k in range(16):
            var v = Int(raw[k])
            name += String(DIGITS[byte = v >> 4 : (v >> 4) + 1])
            name += String(DIGITS[byte = v & 15 : (v & 15) + 1])
        var fd = create_new_file(name)
        if fd >= 0:
            path = name^
            return fd
    raise Error("could not create a temporary file")

def _write_all(fd: Int, b: Span[UInt8, _]) raises:
    """All of `b` to the spool's file, at its end."""
    var done = 0
    while done < len(b):
        var n = sys_write(fd, Int(b.unsafe_ptr()) + done, len(b) - done)
        if n > 0:
            done += n
        elif n == 0 or errno() != EINTR:
            raise Error("writing an upload's temporary file failed")

def _sink(mut sp: _Spool, b: List[UInt8], start: Int, end: Int) raises:
    """Bytes of the current part."""
    var n = end - start
    if n <= 0:
        return
    if not sp.file:
        if len(sp.text) + n > _MAX_PART:
            sp.fail(String("Part exceeded maximum size of ", _MAX_PART // 1024, "KB."))
            return
        if sp.text_memory + n > sp.memory:
            sp.too_large()  # fields have nowhere to go but memory
            return
        sp.text_memory += n
        for k in range(start, end):
            sp.text.append(b[k])
        return
    sp.current.size += n
    if not sp.current.on_disk and len(sp.current.data) + n <= _SPOOL_SIZE and sp.file_memory + n <= sp.memory:
        sp.file_memory += n
        for k in range(start, end):
            sp.current.data.append(b[k])
        return
    if not sp.disk:
        # The body's first part to go to disk makes its temporary file. It
        # stays open while the body is kept and every piece goes through
        # that descriptor: opened again by name for each piece, a piece
        # went to whatever had been put at the name since. One file for
        # the body, not one for each part: a file each, open for as long,
        # was a descriptor for every small part after the first few
        # megabytes, a thousand of them in one body.
        var made = _spool_file(sp.path)
        sp.disk = ArcPointer(_SpoolFile(made, sp.path.copy()))
    var fd = sp.disk.value()[].fd
    if not sp.current.on_disk:
        # Past the spool size, or the body's files have all the memory they
        # may: to the end of the file, with what it held. Only the current
        # part is written, so a part's bytes follow one another.
        sp.current.on_disk = True
        sp.current.offset = sp.written
        _write_all(fd, Span(sp.current.data))
        sp.written += len(sp.current.data)
        sp.file_memory -= len(sp.current.data)
        sp.current.data = List[UInt8]()
    _write_all(fd, Span(b)[start:end])
    sp.written += n

def _new_part(mut sp: _Spool):
    sp.head_names = List[String]()
    sp.head_values = List[List[UInt8]]()

def _begin_part(mut sp: _Spool):
    """Its headers are in: Starlette's checks, then its data."""
    var disposition = List[UInt8]()
    var content_type = Optional[String](None)
    for k in range(len(sp.head_names)):
        if sp.head_names[k] == "content-disposition":
            disposition = sp.head_values[k].copy()  # (the last one)
        elif sp.head_names[k] == "content-type" and not content_type:
            content_type = _text(StringSlice(unsafe_from_utf8=Span(sp.head_values[k])))  # (the first)
    var name = _option(disposition, "name")
    if not name:
        sp.fail('The Content-Disposition header field "name" must be provided.')
        return
    sp.name = _text(StringSlice(unsafe_from_utf8=Span(name.value())))
    var filename = _option(disposition, "filename")
    sp.file = Bool(filename)
    if sp.file:
        sp.file_count += 1
        if sp.file_count > _MAX_FILES:
            sp.fail(String("Too many files. Maximum number of files is ", _MAX_FILES, "."))
            return
        sp.filename = _text(StringSlice(unsafe_from_utf8=Span(filename.value())))
    else:
        sp.fields += 1
        if sp.fields > _MAX_FIELDS:
            sp.fail(String("Too many fields. Maximum number of fields is ", _MAX_FIELDS, "."))
            return
        sp.filename = String()
    sp.content_type = content_type^
    sp.text = List[UInt8]()
    sp.current = _Stored()

def _end_part(mut sp: _Spool):
    """The current part is complete (its delimiter arrived)."""
    if sp.file:
        sp.parts.append(_Part(sp.name.copy(), True, String(), sp.filename.copy(), sp.content_type.copy(), len(sp.files), sp.current.size))
        var done = _Stored()
        swap(done, sp.current)
        sp.files.append(done^)
    else:
        sp.parts.append(_Part(sp.name.copy(), False, _text(StringSlice(unsafe_from_utf8=Span(sp.text))), String(), None, 0, 0))

def _drop_stored(mut st: _Stored):
    """The part goes. What it wrote to the body's temporary file stays
    there, unused, until the file goes (it has been counted against the
    body's limit)."""
    st = _Stored()

def _token(c: UInt8) -> Bool:
    """RFC 7230's tchar."""
    if (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A):
        return True
    return c == 0x21 or (c >= 0x23 and c <= 0x27) or c == 0x2A or c == 0x2B or c == 0x2D or c == 0x2E or c == 0x5E or c == 0x5F or c == 0x60 or c == 0x7C or c == 0x7E

def _header_line(mut sp: _Spool, b: List[UInt8], i: Int) -> Int:
    """A header line at `i`: where the next one starts, or -1 to wait for
    more bytes (or an error)."""
    if len(sp.head_names) + 1 > _MAX_HEADERS:
        sp.fail(_INVALID)
        return -1
    var j = i
    while j < len(b) and b[j] != 0x3A:
        if not _token(b[j]):
            sp.fail(_INVALID)
            return -1
        j += 1
    if j == len(b):
        if j - i > _MAX_HEADER_SIZE:
            sp.fail(_INVALID)
        return -1
    if j == i:
        sp.fail(_INVALID)  # a 0-length header name
        return -1
    var size = j - i + 1
    var v = j + 1
    while v < len(b) and b[v] == 0x20:
        size += 1
        v += 1
    if size > _MAX_HEADER_SIZE:
        sp.fail(_INVALID)
        return -1
    if v == len(b):
        return -1
    var cr = _index(b, 0x0D, v, len(b))
    var last = cr if cr >= 0 else len(b)
    if size + (last - v) > _MAX_HEADER_SIZE:
        sp.fail(_INVALID)
        return -1
    if cr < 0 or cr + 1 >= len(b):
        return -1
    if b[cr + 1] != 0x0A:
        sp.fail(_INVALID)
        return -1
    var name = String(StringSlice(unsafe_from_utf8=Span(b)[i:j])).lower()
    sp.head_names.append(name^)
    sp.head_values.append(List[UInt8](Span(b)[v:cr]))
    return cr + 2

def _feed(mut sp: _Spool, chunk: Span[UInt8, _]) raises:
    """The next bytes of the body."""
    for c in chunk:
        sp.buf.append(c)
    var b = sp.buf^
    sp.buf = List[UInt8]()
    var i = 0
    var dl = len(sp.delim)
    while sp.error == 0:
        if sp.state == _S_START:
            if i >= len(b):
                break
            sp.state = _S_SKIP if b[i] == 0x0D or b[i] == 0x0A else _S_FIRST
        elif sp.state == _S_SKIP:
            var dash = _index(b, 0x2D, i, len(b))
            if dash < 0:
                i = len(b)
                break
            i = dash
            sp.state = _S_FIRST
        elif sp.state == _S_FIRST:
            var have = len(b) - i
            for k in range(min(have, dl)):
                if b[i + k] != sp.delim[k]:
                    sp.fail(_INVALID)
                    break
            if sp.error != 0:
                break
            if have <= dl:
                break
            var c1 = b[i + dl]
            if c1 != 0x0D and c1 != 0x2D:
                sp.fail(_INVALID)
                break
            if have < dl + 2:
                break
            var c2 = b[i + dl + 1]
            if c1 == 0x0D and c2 == 0x0A:
                i += dl + 2
                _new_part(sp)
                sp.state = _S_HEAD
            elif c1 == 0x2D and c2 == 0x2D:
                sp.state = _S_DONE
            else:
                sp.fail(_INVALID)
        elif sp.state == _S_HEAD:
            if i >= len(b):
                break
            if b[i] == 0x0D:
                if len(b) - i < 2:
                    break
                if b[i + 1] != 0x0A:
                    sp.fail(_INVALID)
                    break
                i += 2
                _begin_part(sp)
                sp.state = _S_BODY
                continue
            var next = _header_line(sp, b, i)
            if next < 0:
                break
            i = next
        elif sp.state == _S_BODY:
            var at = i
            var stop = -1
            var wait = False
            var last = False
            while True:
                var j = _find_in(b, at, Span(sp.delim), True)
                if j < 0:
                    break
                var after = j + 2 + dl
                if after + 2 > len(b):
                    stop = j
                    wait = True
                    break
                if b[after] == 0x0D and b[after + 1] == 0x0A:
                    stop = j
                    break
                if b[after] == 0x2D and b[after + 1] == 0x2D:
                    stop = j
                    last = True
                    break
                at = j + 1  # not a delimiter: data
            if stop < 0:
                # Keep what could be the start of a delimiter.
                var keep = max(i, len(b) - (dl + 2) + 1)
                _sink(sp, b, i, keep)
                i = keep
                break
            _sink(sp, b, i, stop)
            i = stop
            if sp.error != 0 or wait:
                break
            _end_part(sp)
            if last:
                sp.state = _S_DONE
            else:
                i = stop + 2 + dl + 2
                _new_part(sp)
                sp.state = _S_HEAD
        else:
            i = len(b)
            break
    if sp.error == 0:
        for k in range(i, len(b)):
            sp.buf.append(b[k])

def _spool_end(mut sp: _Spool):
    """The body is over: an unfinished part is dropped, as python-multipart
    leaves it."""
    if sp.state == _S_BODY:
        _drop_stored(sp.current)
    sp.buf = List[UInt8]()

@no_inline
def _spool_step(spool: Int, req: Request, n: Int) -> Int:
    """After a read of `n`: 1 to read on, else the body's outcome (0, or
    ERR_TOO_LARGE past the upload limit or past its fields' memory,
    ERR_FORM past a part's limits, or the read's error). Without a spool,
    `n` is `read_body`'s outcome."""
    if spool == 0:
        return n
    if n < 0:
        return n
    ref sp = _spool_at(spool)[]
    if sp.error != 0:
        return sp.error  # (no boundary)
    if n == 0:
        _spool_end(sp)
        return sp.error
    sp.total += n
    if sp.total > sp.limit:
        return ERR_TOO_LARGE
    try:
        _feed(sp, req.chunk_bytes())
    except e:
        print("mojo_http.api: spooling an upload: ", e, sep="", file=stderr)
        sp.fail("There was an error parsing the body")
        return ERR_FORM
    return 1 if sp.error == 0 else sp.error

@no_inline
def _shed_spool(spool: Int):
    """The route is done with the form, and only its dependencies' cleanups
    are still to run: what the spool has in memory goes now (each
    `UploadFile` has its own copy), its temporary file stays."""
    if spool == 0:
        return
    ref sp = _spool_at(spool)[]
    sp.parts = List[_Part]()
    sp.buf = List[UInt8]()
    sp.text = List[UInt8]()
    for k in range(len(sp.files)):
        sp.files[k].data = List[UInt8]()
    sp.current.data = List[UInt8]()

@no_inline
def _close_spool(spool: Int):
    """The request is over: the spool's temporary file is closed and
    removed."""
    if spool == 0:
        return
    var p = _spool_at(spool)
    if p[].disk:
        # Whoever still has an `UploadFile` for a part of it has a closed
        # file from here on.
        p[].disk.value()[].close()
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Spool].single()))

@always_inline
__async def _receive(req: Request, spool: Int) -> Int:
    """The body: collected, or streamed into `spool` (unless its declared
    length is refused before any of it is read). One wait loop whose
    exits are inside it (the envelope's rules 6 and 7)."""
    var declined = _spool_declined(spool)
    while declined == 0:
        var n = __await (req.read() if spool != 0 else req.read_body())
        var step = _spool_step(spool, req, n)
        if step != 1:
            return step
    return declined

def _upload(req: Request, form: _FormData, part: _Part) -> UploadFile:
    """A file part (only a multipart body, streamed, has them)."""
    return _upload_of(_spool_at(form.spool)[], part)

def _upload_of(sp: _Spool, part: _Part) -> UploadFile:
    """What a route is given for a file part of `sp`: its bytes, or where
    they are in the temporary file, as the spool has it open."""
    ref f = sp.files[part.start]
    if not f.on_disk:
        return UploadFile(part.filename.copy(), part.content_type.copy(), f.size, f.data.copy())
    return UploadFile(part.filename.copy(), part.content_type.copy(), f.size, List[UInt8](), sp.path, sp.disk, f.offset)

def _content(req: Request, form: _FormData, part: _Part) raises -> List[UInt8]:
    """A part's bytes: a file's content, or a text field's UTF-8."""
    if not part.file:
        return List[UInt8](part.text.as_bytes())
    return _upload(req, form, part).read()

def _file_error(name: StringSpan, index: Int, part: _Part) -> String:
    """A text part where a file was expected. FastAPI's message names a
    Python class ("received: <class 'str'>") and its ctx is an empty
    exception: neither means anything here, so they aren't copied."""
    return error_json("value_error", _loc("body", name, index), "Value error, Expected UploadFile, received text", quote(part.text))


struct FormData(Movable, Sized):
    """A request's form, as Starlette's `await request.form()` reads it:
    the text fields in order (`keys`, `values`, a name repeated as often as
    it was sent) and the files in order (`file_keys`, `files`). Its length
    is the number of names, as Starlette's; `get` and `getlist` look at
    the text fields. From `read_form`."""

    var keys: List[String]
    var values: List[String]
    var file_keys: List[String]
    var files: List[UploadFile]

    def __init__(out self):
        self.keys = List[String]()
        self.values = List[String]()
        self.file_keys = List[String]()
        self.files = List[UploadFile]()

    def __len__(self) -> Int:
        var names = Set[String]()
        for k in self.keys:
            names.add(k)
        for k in self.file_keys:
            names.add(k)
        return len(names)

    def get(self, name: StringSpan) -> Optional[String]:
        """The last text field named `name`, as Starlette's `form.get`."""
        var k = len(self.keys) - 1
        while k >= 0:
            if self.keys[k] == name:
                return self.values[k].copy()
            k -= 1
        return None

    def getlist(self, name: StringSpan) -> List[String]:
        """Every text field named `name`, in order."""
        var out = List[String]()
        for k in range(len(self.keys)):
            if self.keys[k] == name:
                out.append(self.values[k].copy())
        return out^


def read_form(req: Request) raises -> FormData:
    """The request's form, for a plain handler (a route's `Form` and `File`
    inputs read it themselves): an urlencoded body, or a multipart one,
    by the same parser and limits as those inputs, which are Starlette's
    (at most 1000 fields and 1000 files, a text field 1 MiB; a multipart
    body's files in memory up to `max_upload_memory`, then in a temporary
    file removed with the last `UploadFile` that holds it). A body of
    another type is an empty form. Raises `HTTPException(400, ...)` with
    Starlette's words for a form FastAPI refuses, and
    `HTTPException(413, ...)` for one past `max_upload`, or whose text
    fields pass `max_upload_memory`."""
    var out = FormData()
    var ct = req.header_bytes("content-type")
    var media = _media_type(StringSlice(unsafe_from_utf8=ct)) if _utf8(ct) else String()
    var b = req.body_bytes()
    var p = Int(b.unsafe_ptr())
    var n = len(b)
    if media == "application/x-www-form-urlencoded":
        var problem = _urlencoded_problem(p, n)
        if problem.byte_length() > 0:
            raise HTTPException(400, problem)
        var q = _Query(span(p, n))
        out.keys = q.keys.copy()
        out.values = q.values.copy()
        return out^
    if media != "multipart/form-data":
        return out^
    var boundary = _option(ct, "boundary")
    var config = req.server_config()
    var sp = _Spool(Span(boundary.value()) if boundary else Span[UInt8, ImmUntrackedOrigin](), config.max_upload, config.max_upload_memory)
    if not boundary:
        sp.fail("Missing boundary in multipart.")
    if sp.error == 0:
        sp.total = n
        if n > sp.limit:
            sp.too_large()
        else:
            try:
                _feed(sp, b)
            except e:
                print("mojo_http.api: reading a form: ", e, sep="", file=stderr)
                sp.fail("There was an error parsing the body")
            _spool_end(sp)
    if sp.error == ERR_FORM:
        raise HTTPException(400, sp.problem)
    if sp.error != 0:
        raise HTTPException(413, "Request Entity Too Large")
    for k in range(len(sp.parts)):
        ref part = sp.parts[k]
        if part.file:
            out.file_keys.append(part.name.copy())
            out.files.append(_upload_of(sp, part))
        else:
            out.keys.append(part.name.copy())
            out.values.append(part.text.copy())
    return out^
