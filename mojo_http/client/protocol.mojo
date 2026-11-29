"""The outbound client's HTTP/1.1 messages: absolute URLs, requests and
their encoding, and responses as they are read (the head, then the body's
framing). The code stands on the server parser's checks
(`mojo_http/http/parser.mojo`).

Refused, as there: a URL that isn't absolute `http://` or `https://`, with
userinfo, a fragment, raw non-ASCII, a scoped IPv6 address or a host that
isn't an ASCII DNS name or an IP literal (an IPv4 address is four decimal
numbers, `a.b.c.d`, and nothing else that ends in a number is a host:
`127.1`, `2130706433` and `0x7f.0.0.1` are addresses to `getaddrinfo`
and names to whoever reads `URL.host`); a request that supplies Host or
a framing field (Content-Length, Transfer-Encoding), a connection-control
field (Connection, Keep-Alive, Proxy-Connection, TE, Trailer, Upgrade) or
Expect; CONNECT and TRACE."""

from mojo_http.http.parser import eq_ignore_case, field_value_ok, is_token, path_query_valid, utf8_valid
from mojo_http.platform.socket import Ipv6, format_ipv4, parse_ipv4, parse_ipv6

comptime ERR_HTTP_CLIENT = 7300
"""A request this client refuses to send, or a response it can't read."""
comptime ERR_HTTP_LIMIT = 7301
"""A request or response past the client's limits."""
comptime ERR_POOL_BUSY = -13
"""Every connection the pool may hold is in use."""
comptime ERR_WRONG_WORKER = -5
"""The client belongs to another worker."""

comptime MAX_URL = 8192
comptime MAX_HEAD = 32768
"""A response head's most bytes."""
comptime MAX_LINE = 8192
"""A status or field line's most bytes."""
comptime MAX_FIELDS = 100
comptime MAX_INTERIM = 16
"""The most interim (1xx) responses before a final one."""


def ascii_lower(text: StringSpan) -> String:
    var out = String(capacity_bytes=text.byte_length())
    for b in text.as_bytes():
        out += chr(Int(b) + 32) if b >= 0x41 and b <= 0x5A else chr(Int(b))
    return out^


def _dns_name(host: StringSpan) -> Bool:
    """An ASCII DNS name (IDNA A-labels for others): dot-separated labels of
    letters, digits and hyphens, 1-63 bytes, not starting or ending with a
    hyphen; at most 253 bytes."""
    var b = host.as_bytes()
    if len(b) == 0 or len(b) > 253:
        return False
    var label = 0
    for i in range(len(b)):
        var c = b[i]
        if c == 0x2E:
            if label == 0 or b[i - 1] == 0x2D:
                return False
            label = 0
            continue
        var ok = (c >= 0x61 and c <= 0x7A) or (c >= 0x30 and c <= 0x39) or c == 0x2D
        if not ok or (label == 0 and c == 0x2D):
            return False
        label += 1
        if label > 63:
            return False
    return label > 0 and b[len(b) - 1] != 0x2D


def _ends_in_number(host: StringSpan) -> Bool:
    """Whether the host's last label is a number as `inet_aton` reads one:
    digits only, or `0x` and hexadecimal digits, in either case (the URL
    Standard's "ends in a number": such a host is an IPv4 address or
    nothing)."""
    var b = host.as_bytes()
    var start = len(b)
    while start > 0 and b[start - 1] != 0x2E:
        start -= 1
    if start == len(b):
        return False
    var hex = len(b) - start >= 2 and b[start] == 0x30 and (b[start + 1] | 0x20) == 0x78
    for i in range(start + 2 if hex else start, len(b)):
        var c = b[i]
        if not ((c >= 0x30 and c <= 0x39) or (hex and (c | 0x20) >= 0x61 and (c | 0x20) <= 0x66)):
            return False
    return True


def host_is_an_address_or_a_name(host: StringSpan) -> Bool:
    """The one check on a host that isn't a bracketed IPv6 literal, for
    every way a host comes in (a URL, a `Location`, an `H2Origin`): False
    for one that ends in a number without being an IPv4 address written
    the one way, `a.b.c.d` in decimal with no leading zeros. `127.1`,
    `2130706433` and `0x7f.0.0.1` are 127.0.0.1 to `getaddrinfo`, and
    names to whoever reads the host; so they are nothing here, and only
    names go to the resolver. (An IPv6 address, which has a colon, is
    not this check's.)"""
    if host.find(":") >= 0 or not _ends_in_number(host):
        return True
    var v4 = parse_ipv4(host)
    return v4 >= 0 and format_ipv4(UInt32(v4)) == host


struct URL(ImplicitlyCopyable):
    """An absolute `http://` or `https://` URL: `host` (lower case, an IPv6
    address without its brackets), `port`, `authority` (for the Host field:
    the port only when it isn't the scheme's) and `target` (the path and
    query, `/` at least)."""

    var secure: Bool
    var host: String
    var port: Int
    var authority: String
    var target: String

    def __init__(out self, text: StringSpan) raises:
        if text.byte_length() > MAX_URL:
            raise Error("URL too long")
        # Sliced by bytes below: the standard library aborts the process on a
        # slice that begins or ends inside a character, so the text must be
        # UTF-8 before it is taken apart (a redirect's Location is a peer's bytes).
        if not utf8_valid(Int(text.unsafe_ptr()), text.byte_length()):
            raise Error("URL is not UTF-8")
        var start = text.find("://")
        if start < 0:
            raise Error("absolute http:// or https:// URL required")
        var scheme = ascii_lower(text[byte=0:start])
        # (ws and wss are http and https to a connection: RFC 6455 3.)
        if scheme != "http" and scheme != "https" and scheme != "ws" and scheme != "wss":
            raise Error("unsupported URL scheme")
        self.secure = scheme == "https" or scheme == "wss"
        start += 3
        var b = text.as_bytes()
        var end = start
        while end < len(b) and b[end] != 0x2F and b[end] != 0x3F:
            end += 1
        var authority = String(text[byte=start:end])
        if authority.byte_length() == 0:
            raise Error("missing URL authority")
        var host: String
        var port_text = String()
        var has_port = False
        var ab = authority.as_bytes()
        if ab[0] == 0x5B:
            var close = authority.find("]")
            if close < 0:
                raise Error("invalid IPv6 URL")
            host = ascii_lower(authority[byte=1:close])
            var v6 = Ipv6(0, 0)
            if host.find("%") >= 0 or not parse_ipv6(host, v6):
                raise Error("unsupported URL IP scope or brackets")
            if close + 1 < len(ab):
                if ab[close + 1] != 0x3A:
                    raise Error("invalid IPv6 authority suffix")
                port_text = String(authority[byte = close + 2 :])
                has_port = True
        else:
            var colon = authority.find(":")
            if colon >= 0:
                host = ascii_lower(authority[byte=0:colon])
                port_text = String(authority[byte = colon + 1 :])
                has_port = True
            else:
                host = ascii_lower(authority)
            if not host_is_an_address_or_a_name(host):
                # An address is written one way: what goes to the resolver
                # is a name, and `host` reads as what is connected to.
                raise Error("invalid URL host; an IPv4 address is four decimal numbers, a.b.c.d")
            elif not _ends_in_number(host) and not _dns_name(host):
                raise Error("invalid URL host; use ASCII DNS or an IP literal")
        self.host = host^
        var default_port = 443 if self.secure else 80
        self.port = default_port
        if has_port:
            var n = 0
            var pb = port_text.as_bytes()
            if len(pb) == 0 or len(pb) > 5:
                raise Error("invalid URL port")
            for c in pb:
                if c < 0x30 or c > 0x39:
                    raise Error("invalid URL port")
                n = n * 10 + Int(c - 0x30)
            if n < 1 or n > 65535:
                raise Error("invalid URL port")
            self.port = n
        self.authority = String("[", self.host, "]") if self.host.find(":") >= 0 else self.host.copy()
        if self.port != default_port:
            self.authority += String(":", self.port)
        self.target = String(text[byte=end:]) if end < len(b) else String("/")
        if self.target.as_bytes()[0] == 0x3F:
            self.target = String("/", self.target)
        if not path_query_valid(Int(self.target.unsafe_ptr()), self.target.byte_length()):
            raise Error("invalid URL target; percent-encode non-ASCII bytes")

    def same_origin(self, other: Self) -> Bool:
        return self.secure == other.secure and self.port == other.port and self.host == other.host


struct Header(Copyable):
    """A field: its name in lower case, its value as bytes."""

    var name: String
    var value: List[UInt8]

    def __init__(out self, name: StringSpan, value: StringSpan):
        self.name = ascii_lower(name)
        self.value = List[UInt8](value.as_bytes())

    def __init__(out self, var name: String, var value: List[UInt8]):
        self.name = name^
        self.value = value^

    def text(self) raises -> String:
        """The value as UTF-8 (raises if it isn't)."""
        return String(StringSlice(from_utf8=Span(self.value)))


struct Request(Movable):
    """An outbound request: an absolute URL, a method, fields and a body (as
    bytes; assign `body` for binary data). The client writes Host and the
    framing fields itself."""

    var url: URL
    var method: String
    var headers: List[Header]
    var body: List[UInt8]
    var host: String
    """The Host field to send, where it isn't the URL's authority (a
    server reached by address, a proxy passing its client's on); "" for
    the URL's."""

    def __init__(out self, url: StringSpan, method: StringSpan = "GET", body: StringSpan = "") raises:
        self.url = URL(url)
        self.method = String(method)
        self.headers = List[Header]()
        self.body = List[UInt8](body.as_bytes())
        self.host = String()

    def __init__(out self, url: URL, var method: String, var headers: List[Header], var body: List[UInt8]):
        """A request from its parts (a redirect's next one)."""
        self.url = url
        self.method = method^
        self.headers = headers^
        self.body = body^
        self.host = String()

    def header(mut self, name: StringSpan, value: StringSpan):
        self.headers.append(Header(name, value))


struct Response(Movable):
    """A response: its status, its fields (names in lower case, in order,
    duplicates kept), and its body, the transfer framing decoded (not any
    content encoding). `reused`: it came on a pooled connection;
    `reusable`: the connection can serve another request; `length`: the
    Content-Length (-1 for none); `chunked`."""

    var status: Int
    var headers: List[Header]
    var body: List[UInt8]
    var reusable: Bool
    var reused: Bool
    var length: Int
    var chunked: Bool

    def __init__(out self):
        self.status = 0
        self.headers = List[Header]()
        self.body = List[UInt8]()
        self.reusable = True
        self.reused = False
        self.length = -1
        self.chunked = False

    def text(self) raises -> String:
        """The body as UTF-8 (raises if it isn't)."""
        return String(StringSlice(from_utf8=Span(self.body)))


# --------------------------------------------------------------- requests


comptime _REFUSED_FIELDS: List[StaticString] = [
    "host", "content-length", "transfer-encoding", "connection", "keep-alive", "proxy-connection",
    "te", "trailer", "upgrade", "expect", "http2-settings",
]


def encode_request(
    request: Request, max_body: Int, mut out: List[UInt8], streamed: Bool = False, length: Int = -1, upgrade: StringSpan = ""
) -> Tuple[Int, String]:
    """`request` as HTTP/1.1 bytes, appended to `out`: (0, "") or an error
    code and why, with nothing appended. `streamed`: the head only, its
    body to follow (`request.body` must be empty), in chunks, or as
    `length` bytes with a Content-Length if that is given. `upgrade`: the
    head asks to switch to that protocol (`Connection: Upgrade`)."""
    var m = request.method.as_bytes()
    if not is_token(Int(request.method.unsafe_ptr()), len(m)):
        return (ERR_HTTP_CLIENT, String("invalid request method"))
    if request.method == "CONNECT" or request.method == "TRACE":
        return (ERR_HTTP_CLIENT, String(request.method, " is not supported"))
    if len(request.body) > max_body:
        return (ERR_HTTP_LIMIT, String("request body past the client's limit"))
    if streamed and len(request.body) > 0:
        return (ERR_HTTP_CLIENT, String("a streamed request's body is written piece by piece, not given with it"))
    for h in request.headers:
        if not is_token(Int(h.name.unsafe_ptr()), h.name.byte_length()):
            return (ERR_HTTP_CLIENT, String("invalid field name"))
        if not field_value_ok(Int(h.value.unsafe_ptr()), len(h.value)):
            return (ERR_HTTP_CLIENT, String("invalid value for field ", h.name))
        var lower = ascii_lower(h.name)
        for refused in materialize[_REFUSED_FIELDS]():
            if lower == refused:
                return (ERR_HTTP_CLIENT, String("the client writes ", h.name, " itself, or refuses it"))
    var host = request.url.authority.copy()
    if request.host.byte_length() > 0:
        if not field_value_ok(Int(request.host.unsafe_ptr()), request.host.byte_length()):
            return (ERR_HTTP_CLIENT, String("invalid Host"))
        host = request.host.copy()
    if upgrade.byte_length() > 0 and not is_token(Int(upgrade.unsafe_ptr()), upgrade.byte_length()):
        return (ERR_HTTP_CLIENT, String("invalid protocol to upgrade to"))
    var head = String(request.method, " ", request.url.target, " HTTP/1.1\r\nHost: ", host, "\r\n")
    out.extend(head.as_bytes())
    for h in request.headers:
        out.extend(h.name.as_bytes())
        out.extend(StringSlice(": ").as_bytes())
        out.extend(Span(h.value))
        out.extend(StringSlice("\r\n").as_bytes())
    var body_method = request.method == "POST" or request.method == "PUT" or request.method == "PATCH"
    if upgrade.byte_length() > 0:
        out.extend(String("Connection: Upgrade\r\nUpgrade: ", upgrade, "\r\n").as_bytes())
    if streamed and length >= 0:
        out.extend(String("Content-Length: ", length, "\r\n").as_bytes())
    elif streamed:
        out.extend(StringSlice("Transfer-Encoding: chunked\r\n").as_bytes())
    elif len(request.body) > 0 or body_method:
        out.extend(String("Content-Length: ", len(request.body), "\r\n").as_bytes())
    out.extend(StringSlice("\r\n").as_bytes())
    out.extend(Span(request.body))
    return (0, String())


# -------------------------------------------------------------- redirects


def _without_dots(path: StringSpan) -> String:
    """RFC 3986 5.2.4: `.` and `..` segments taken out of an absolute
    path."""
    var segments = List[String]()
    var b = path.as_bytes()
    var start = 1
    var i = 1
    var trailing = False
    while i <= len(b):
        if i == len(b) or b[i] == 0x2F:
            var seg = String(path[byte=start:i])
            trailing = False
            if seg == "..":
                if len(segments) > 0:
                    _ = segments.pop()
                trailing = True
            elif seg == ".":
                trailing = True
            else:
                segments.append(seg^)
            start = i + 1
        i += 1
    var out = String()
    for k in range(len(segments)):
        out += "/"
        out += segments[k]
    if trailing or out.byte_length() == 0:
        out += "/"
    return out^


def _has_scheme(text: StringSpan) -> Bool:
    """Whether a reference begins with a scheme (RFC 3986 3.1: a letter,
    then letters, digits, `+`, `-`, `.`, up to a colon), which makes it
    absolute; a relative one has no colon in its first segment."""
    var b = text.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        var letter = (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A)
        if c == 0x3A:
            return i > 0
        if not letter and (i == 0 or not ((c >= 0x30 and c <= 0x39) or c == 0x2B or c == 0x2D or c == 0x2E)):
            return False
    return False


def resolve_location(base: URL, location: StringSpan) raises -> URL:
    """A redirect's `Location` against the request's URL (RFC 3986 5.2):
    absolute, `//host/...`, `/path`, `?query` or a relative path; a
    fragment is dropped. Raises for what isn't an http(s) URL this client
    takes."""
    if not utf8_valid(Int(location.unsafe_ptr()), location.byte_length()):
        raise Error("Location is not UTF-8")
    var text = String(location)
    var hash = text.find("#")
    if hash >= 0:
        var before = String(text[byte=:hash])
        text = before^
    var scheme = "https" if base.secure else "http"
    if _has_scheme(text):
        return URL(text)  # which takes http and https only
    if text.startswith("//"):
        return URL(String(scheme, ":", text))
    var origin = String(scheme, "://", base.authority)
    var q = base.target.find("?")
    var base_path = String(base.target[byte=:q]) if q >= 0 else base.target.copy()
    if text.byte_length() == 0:
        return URL(String(origin, base.target))
    if text.startswith("?"):
        return URL(String(origin, base_path, text))
    var tq = text.find("?")
    var path = String(text[byte=:tq]) if tq >= 0 else text.copy()
    var query = String(text[byte=tq:]) if tq >= 0 else String()
    if not path.startswith("/"):
        var slash = base_path.rfind("/")
        path = String(base_path[byte = : slash + 1], path)
    return URL(String(origin, _without_dots(path), query))


# -------------------------------------------------------------- responses


comptime FRAME_NONE = 0
"""No body: a HEAD request's response, 1xx, 204, 304."""
comptime FRAME_LENGTH = 1
comptime FRAME_CHUNKED = 2
comptime FRAME_EOF = 3
"""Until the connection closes (no Content-Length, not chunked)."""


def _trim(b: Span[UInt8, _], mut start: Int, mut end: Int):
    while start < end and (b[start] == 0x20 or b[start] == 0x09):
        start += 1
    while end > start and (b[end - 1] == 0x20 or b[end - 1] == 0x09):
        end -= 1


def _length_value(b: Span[UInt8, _], start: Int, end: Int) -> Int:
    """A Content-Length value: digits only (a list, even of one value
    repeated, is refused: RFC 9110 8.6 lets a recipient reject it); -1 if
    malformed, -2 past 2^62."""
    if start == end:
        return -1
    var n = 0
    for k in range(start, end):
        if b[k] < 0x30 or b[k] > 0x39:
            return -1
        if n > (1 << 62) // 10:
            return -2
        n = n * 10 + Int(b[k] - 0x30)
    return n


def _head_end(b: Span[UInt8, _]) -> Int:
    """Where a head ends: just past its empty line; -1 if it hasn't ended
    yet. A bare LF counts here, so a head that uses them ends, and is
    refused, at once."""
    var line_start = 0
    for i in range(len(b)):
        if b[i] == 0x0A:
            var content = i - line_start
            if content == 0 or (content == 1 and b[line_start] == 0x0D):
                return i + 1
            line_start = i + 1
    return -1


def _line(b: Span[UInt8, _], start: Int, end: Int) -> Tuple[Int, Int]:
    """The line at `start`: where its content ends (before its CR LF), and
    where the next line starts."""
    var i = start
    while i < end and b[i] != 0x0A:
        i += 1
    var stop = i - 1 if i > start and b[i - 1] == 0x0D else i
    return (stop, i + 1)


def parse_response_head(b: Span[UInt8, _], head_request: Bool, max_body: Int, mut response: Response) -> Tuple[Int, Int, String]:
    """A response head at the start of `b`: (its length, its framing, "")
    once complete; (0, 0, "") if more bytes are needed; (minus an error
    code, 0, why) if it is malformed or past the limits. `response` gets the
    status, the fields (an obsolete line fold unfolded into one space, as
    RFC 9112 5.2 asks of a user agent), `length`, `chunked` and
    `reusable`. A 1xx head comes back as such (FRAME_NONE); the caller reads
    the next one."""
    var n = len(b)
    var end = _head_end(b)
    var last_line = 0
    for i in range(end if end >= 0 else n):
        if b[i] == 0x0A:
            if i == 0 or b[i - 1] != 0x0D:
                # RFC 9112 2.2 lets a recipient take one; this client doesn't.
                return (-ERR_HTTP_CLIENT, 0, String("a bare LF in the response head (lines end in CRLF)"))
            if i + 1 < n and (b[i + 1] == 0x20 or b[i + 1] == 0x09) and last_line > 0:
                continue  # a fold: the field's line goes on, and so does its limit
            last_line = i + 1
        elif i - last_line >= MAX_LINE:
            return (-ERR_HTTP_LIMIT, 0, String("a response line past the client's limit"))
    if end < 0:
        if n > MAX_HEAD:
            return (-ERR_HTTP_LIMIT, 0, String("response head past the client's limit"))
        return (0, 0, String())
    if end > MAX_HEAD:
        return (-ERR_HTTP_LIMIT, 0, String("response head past the client's limit"))
    var p = Int(b.unsafe_ptr())
    # The status line: HTTP/1.x SP 3DIGIT [SP reason].
    var first = _line(b, 0, end)
    var stop = first[0]
    if stop < 12:
        return (-ERR_HTTP_CLIENT, 0, String("malformed status line"))
    var version = String(StringSlice(unsafe_from_utf8=b[0:8]))
    if version != "HTTP/1.1" and version != "HTTP/1.0":
        return (-ERR_HTTP_CLIENT, 0, String("unsupported response version"))
    if b[8] != 0x20:
        return (-ERR_HTTP_CLIENT, 0, String("malformed status line"))
    var status = 0
    for k in range(9, 12):
        if b[k] < 0x30 or b[k] > 0x39:
            return (-ERR_HTTP_CLIENT, 0, String("malformed status code"))
        status = status * 10 + Int(b[k] - 0x30)
    if status < 100:
        return (-ERR_HTTP_CLIENT, 0, String("malformed status code"))
    if stop > 12:
        if b[12] != 0x20 or not field_value_ok(p + 13, stop - 13):
            return (-ERR_HTTP_CLIENT, 0, String("malformed reason phrase"))
    response.status = status
    response.headers = List[Header]()
    response.length = -1
    response.chunked = False
    response.reusable = version == "HTTP/1.1"
    # The fields, folds unfolded.
    var at = first[1]
    while at < end:
        var ln = _line(b, at, end)
        var ls = at
        var le = ln[0]
        at = ln[1]
        if le == ls:
            break  # the empty line
        if b[ls] == 0x20 or b[ls] == 0x09:
            if len(response.headers) == 0:
                return (-ERR_HTTP_CLIENT, 0, String("a folded line before any field"))
            var vs = ls
            var ve = le
            _trim(b, vs, ve)
            if not field_value_ok(p + vs, ve - vs):
                return (-ERR_HTTP_CLIENT, 0, String("malformed field value"))
            ref last = response.headers[len(response.headers) - 1].value
            if ve > vs:
                if len(last) > 0:
                    last.append(0x20)
                last.extend(b[vs:ve])
            continue
        var colon = ls
        while colon < le and b[colon] != 0x3A:
            colon += 1
        if colon == le or not is_token(p + ls, colon - ls):
            return (-ERR_HTTP_CLIENT, 0, String("malformed field"))
        var vs = colon + 1
        var ve = le
        _trim(b, vs, ve)
        if not field_value_ok(p + vs, ve - vs):
            return (-ERR_HTTP_CLIENT, 0, String("malformed field value"))
        if len(response.headers) >= MAX_FIELDS:
            return (-ERR_HTTP_LIMIT, 0, String("too many response fields"))
        response.headers.append(Header(ascii_lower(StringSlice(unsafe_from_utf8=b[ls:colon])), List[UInt8](b[vs:ve])))
    # The framing, from the fields as unfolded.
    var chunked = False
    var transfer = False
    var length = -1
    for h in response.headers:
        var v = Span(h.value)
        var vp = Int(h.value.unsafe_ptr())
        if h.name == "content-length":
            var c = _length_value(v, 0, len(v))
            if c == -2:
                return (-ERR_HTTP_LIMIT, 0, String("response body past the client's limit"))
            if c < 0 or length >= 0:
                return (-ERR_HTTP_CLIENT, 0, String("invalid Content-Length"))
            length = c
        elif h.name == "transfer-encoding":
            if transfer or not eq_ignore_case(vp, len(v), "chunked"):
                return (-ERR_HTTP_CLIENT, 0, String("unsupported Transfer-Encoding"))
            transfer = True
            chunked = True
        elif h.name == "connection":
            var i = 0
            while i < len(v):
                var j = i
                while j < len(v) and v[j] != 0x2C:
                    j += 1
                var cs = i
                var ce = j
                _trim(v, cs, ce)
                if eq_ignore_case(vp + cs, ce - cs, "close"):
                    response.reusable = False
                i = j + 1
    if (status < 200 or status == 204) and (length >= 0 or transfer):
        # RFC 9110 8.6 and 6.1: no framing on a 1xx or a 204.
        return (-ERR_HTTP_CLIENT, 0, String("framing fields on a response that has no body"))
    if status < 200 or status == 204 or status == 304 or head_request:
        response.length = length
        return (end, FRAME_NONE, String())
    if transfer and length >= 0:
        return (-ERR_HTTP_CLIENT, 0, String("both Transfer-Encoding and Content-Length"))
    if chunked:
        response.chunked = True
        return (end, FRAME_CHUNKED, String())
    if length >= 0:
        if length > max_body:
            return (-ERR_HTTP_LIMIT, 0, String("response body past the client's limit"))
        response.length = length
        return (end, FRAME_LENGTH, String())
    response.reusable = False
    return (end, FRAME_EOF, String())
