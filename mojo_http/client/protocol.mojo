"""The outbound client's HTTP/1.1 messages: absolute URLs, requests and
their encoding, and responses as they are read (the head, then the body's
framing). The surface is mojo-native-http's (`http_client`, handoff 55);
the code is this core's, on the server parser's checks
(`mojo_http/http/parser.mojo`).

Refused, as there: a URL that isn't absolute `http://` or `https://`, with
userinfo, a fragment, raw non-ASCII, a scoped IPv6 address or a host that
isn't an ASCII DNS name or an IP literal; a request that supplies Host or
a framing field (Content-Length, Transfer-Encoding), a connection-control
field (Connection, Keep-Alive, Proxy-Connection, TE, Trailer, Upgrade) or
Expect; CONNECT and TRACE."""

from mojo_http.http.parser import (
    eq_ignore_case,
    field_value_ok,
    find_head_end,
    is_token,
    path_query_valid,
)
from mojo_http.platform.socket import Ipv6, parse_ipv4, parse_ipv6

comptime ERR_HTTP_CLIENT = 7300
"""A request this client refuses to send, or a response it can't read."""
comptime ERR_HTTP_LIMIT = 7301
"""A request or response past the client's limits."""
comptime ERR_POOL_BUSY = -13
"""Every connection the pool may hold is in use."""
comptime ERR_WRONG_WORKER = -5
"""The client belongs to another worker."""

comptime MAX_URL = 8192
comptime MAX_HEAD = 65536
"""A response head's most bytes."""
comptime MAX_FIELDS = 100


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
        var start = text.find("://")
        if start < 0:
            raise Error("absolute http:// or https:// URL required")
        var scheme = ascii_lower(text[byte=0:start])
        if scheme != "http" and scheme != "https":
            raise Error("unsupported URL scheme")
        self.secure = scheme == "https"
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
            if parse_ipv4(host) < 0 or host == "localhost":
                if not _dns_name(host):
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

    def __init__(out self, url: StringSpan, method: StringSpan = "GET", body: StringSpan = "") raises:
        self.url = URL(url)
        self.method = String(method)
        self.headers = List[Header]()
        self.body = List[UInt8](body.as_bytes())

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


def encode_request(request: Request, max_body: Int, mut out: List[UInt8]) -> Tuple[Int, String]:
    """`request` as HTTP/1.1 bytes, appended to `out`: (0, "") or an error
    code and why, with nothing appended."""
    var m = request.method.as_bytes()
    if not is_token(Int(request.method.unsafe_ptr()), len(m)):
        return (ERR_HTTP_CLIENT, String("invalid request method"))
    if request.method == "CONNECT" or request.method == "TRACE":
        return (ERR_HTTP_CLIENT, String(request.method, " is not supported"))
    if len(request.body) > max_body:
        return (ERR_HTTP_LIMIT, String("request body past the client's limit"))
    for h in request.headers:
        if not is_token(Int(h.name.unsafe_ptr()), h.name.byte_length()):
            return (ERR_HTTP_CLIENT, String("invalid field name"))
        if not field_value_ok(Int(h.value.unsafe_ptr()), len(h.value)):
            return (ERR_HTTP_CLIENT, String("invalid value for field ", h.name))
        var lower = ascii_lower(h.name)
        for refused in materialize[_REFUSED_FIELDS]():
            if lower == refused:
                return (ERR_HTTP_CLIENT, String("the client writes ", h.name, " itself, or refuses it"))
    var head = String(request.method, " ", request.url.target, " HTTP/1.1\r\nHost: ", request.url.authority, "\r\n")
    out.extend(head.as_bytes())
    for h in request.headers:
        out.extend(h.name.as_bytes())
        out.extend(StringSlice(": ").as_bytes())
        out.extend(Span(h.value))
        out.extend(StringSlice("\r\n").as_bytes())
    var body_method = request.method == "POST" or request.method == "PUT" or request.method == "PATCH"
    if len(request.body) > 0 or body_method:
        out.extend(String("Content-Length: ", len(request.body), "\r\n").as_bytes())
    out.extend(StringSlice("\r\n").as_bytes())
    out.extend(Span(request.body))
    return (0, String())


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
    """A Content-Length value: digits, or a list of the same digits
    (`5, 5`); -1 if malformed or inconsistent, -2 past 2^62."""
    var value = -1
    var i = start
    while i <= end:
        var j = i
        while j < end and b[j] != 0x2C:
            j += 1
        var s = i
        var e = j
        _trim(b, s, e)
        if s == e:
            return -1
        var n = 0
        for k in range(s, e):
            if b[k] < 0x30 or b[k] > 0x39:
                return -1
            if n > (1 << 62) // 10:
                return -2
            n = n * 10 + Int(b[k] - 0x30)
        if value >= 0 and n != value:
            return -1
        value = n
        i = j + 1
    return value


def parse_response_head(b: Span[UInt8, _], head_request: Bool, max_body: Int, mut response: Response) -> Tuple[Int, Int, String]:
    """A response head at the start of `b`: (its length, its framing, "")
    once complete; (0, 0, "") if more bytes are needed; (minus an error
    code, 0, why) if it is malformed or past the limits. `response` gets the status,
    the fields, `length`, `chunked` and `reusable`. A 1xx head comes back
    as such (FRAME_NONE); the caller reads the next one."""
    var n = len(b)
    var end = find_head_end(Int(b.unsafe_ptr()), n, 0)
    if end < 0:
        if n > MAX_HEAD:
            return (-ERR_HTTP_LIMIT, 0, String("response head past the client's limit"))
        for i in range(n):
            if b[i] == 0x0A and (i == 0 or b[i - 1] != 0x0D):
                return (-ERR_HTTP_CLIENT, 0, String("a line without CRLF"))  # (it would never end)
        return (0, 0, String())
    if end > MAX_HEAD:
        return (-ERR_HTTP_LIMIT, 0, String("response head past the client's limit"))
    # The status line: HTTP/1.x SP 3DIGIT [SP reason] CRLF.
    var line_end = 0
    while b[line_end] != 0x0A:
        line_end += 1
    if line_end < 13 or b[line_end - 1] != 0x0D:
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
    if line_end - 1 > 12:
        if b[12] != 0x20 or not field_value_ok(Int(b.unsafe_ptr()) + 13, line_end - 1 - 13):
            return (-ERR_HTTP_CLIENT, 0, String("malformed reason phrase"))
    response.status = status
    response.headers = List[Header]()
    response.length = -1
    response.chunked = False
    response.reusable = version == "HTTP/1.1"
    var chunked = False
    var transfer = False
    var length = -1
    var at = line_end + 1
    var count = 0
    while at < end - 2:
        var le = at
        while b[le] != 0x0A:
            le += 1
        if b[le - 1] != 0x0D:
            return (-ERR_HTTP_CLIENT, 0, String("a field line without CRLF"))
        if b[at] == 0x20 or b[at] == 0x09:
            return (-ERR_HTTP_CLIENT, 0, String("obsolete line folding"))
        var colon = at
        while colon < le - 1 and b[colon] != 0x3A:
            colon += 1
        if colon == le - 1 or not is_token(Int(b.unsafe_ptr()) + at, colon - at):
            return (-ERR_HTTP_CLIENT, 0, String("malformed field"))
        var vs = colon + 1
        var ve = le - 1
        _trim(b, vs, ve)
        if not field_value_ok(Int(b.unsafe_ptr()) + vs, ve - vs):
            return (-ERR_HTTP_CLIENT, 0, String("malformed field value"))
        count += 1
        if count > MAX_FIELDS:
            return (-ERR_HTTP_LIMIT, 0, String("too many response fields"))
        var name = ascii_lower(StringSlice(unsafe_from_utf8=b[at:colon]))
        if name == "content-length":
            var v = _length_value(b, vs, ve)
            if v == -2:
                return (-ERR_HTTP_LIMIT, 0, String("response body past the client's limit"))
            if v < 0 or (length >= 0 and v != length):
                return (-ERR_HTTP_CLIENT, 0, String("invalid Content-Length"))
            length = v
        elif name == "transfer-encoding":
            transfer = True
            chunked = eq_ignore_case(Int(b.unsafe_ptr()) + vs, ve - vs, "chunked") and not chunked
            if not chunked:
                return (-ERR_HTTP_CLIENT, 0, String("unsupported Transfer-Encoding"))
        elif name == "connection":
            var close = False
            var i = vs
            while i < ve:
                var j = i
                while j < ve and b[j] != 0x2C:
                    j += 1
                var s = i
                var e = j
                _trim(b, s, e)
                if eq_ignore_case(Int(b.unsafe_ptr()) + s, e - s, "close"):
                    close = True
                i = j + 1
            if close:
                response.reusable = False
        response.headers.append(Header(name^, List[UInt8](b[vs:ve])))
        at = le + 1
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
