"""Testing an application without deploying it: `TestClient`.

    from mojo_http.testing import TestClient

    def test_items() raises:
        var client = TestClient(make_router())      # any App: a Router, an Api, ...
        var r = client.get("/items/7")
        assert_equal(r.status, 200)
        assert_equal(r.text(), '{"id":7}')
        var created = client.post("/items", '{"name":"x"}', content_type="application/json")
        assert_equal(created.status, 201)

As FastAPI's `TestClient(app)`, it is called from an ordinary synchronous
test, and nothing outside the process is needed: no server to start, no
port to pick. Unlike FastAPI's, the requests go through the real server:
the application runs on a server of its own in this process (one worker, on
an ephemeral loopback port, stopped when the client goes), and each request
is real HTTP/1.1 over that connection. So what a test sees is what a client
would: the parser, the framing, the limits, compression, async handlers
and dependencies all take part.

Cookies a response sets are kept and sent with the next requests (name and
value; attributes are ignored, and `Max-Age=0` or an empty value removes
one), so a session that lives in a cookie carries across calls. Redirects
are followed (five at most) unless `follow_redirects=False`.

Each call blocks until the response is whole. A failure to get one (the
server gone, a malformed response) raises.
"""

from std.memory import dealloc, Layout, ThinAllocation
from std.os import abort
from std.memory.alloc import unsafe_alloc

from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Header, Request as OutRequest, Response as OutResponse, ascii_lower
from mojo_http.http.app import App
from mojo_http.http.lifecycle import HttpServer
from mojo_http.http.server import ServerConfig
from mojo_http.runtime import Runtime


struct TestResponse(Movable):
    """What the application answered: the status, the fields (names in
    lower case, in order, duplicates kept), and the body with its transfer
    framing undone (a compressed body stays compressed: send no
    Accept-Encoding, the default, to get it plain)."""

    var status: Int
    var headers: List[Header]
    var body: List[UInt8]

    def __init__(out self, var r: OutResponse):
        self.status = r.status
        self.headers = List[Header]()
        self.body = List[UInt8]()
        swap(self.headers, r.headers)
        swap(self.body, r.body)

    def header(self, name: StringSpan) -> String:
        """The first field named `name` (any case), or ""."""
        var want = ascii_lower(name)
        for h in self.headers:
            if h.name == want:
                return String(StringSpan(unsafe_from_utf8=Span(h.value)))
        return String()

    def header_all(self, name: StringSpan) -> List[String]:
        """Every field named `name` (any case), in order."""
        var want = ascii_lower(name)
        var out = List[String]()
        for h in self.headers:
            if h.name == want:
                out.append(String(StringSpan(unsafe_from_utf8=Span(h.value))))
        return out^

    def text(self) raises -> String:
        """The body as UTF-8 (raises if it isn't)."""
        return String(StringSpan(from_utf8=Span(self.body)))


struct _Exchange(Movable):
    """One request on its way, and its outcome: on the heap while the
    request's task runs (the async envelope: the task's frame holds its
    address)."""

    var request: OutRequest
    var redirects: Int
    var outcome: TaskOutcome[OutResponse]

    def __init__(out self, var request: OutRequest, redirects: Int):
        self.request = request^
        self.redirects = redirects
        self.outcome = TaskOutcome[OutResponse].cancelled()


comptime _ExchangePtr = Pointer[_Exchange, MutUntrackedOrigin]


@no_inline
def _client() -> Client:
    try:
        return Client(ClientTlsConfig(), capacity=2, per_origin=1)
    except e:
        abort(String("TestClient: ", e))


@no_inline
def _request_of(x: Int) -> OutRequest:
    var p = _ExchangePtr(unsafe_from_address=x)
    return OutRequest(p[].request.url, p[].request.method.copy(), p[].request.headers.copy(), p[].request.body.copy())


@no_inline
def _redirects_of(x: Int) -> Int:
    return _ExchangePtr(unsafe_from_address=x)[].redirects


@no_inline
def _keep(x: Int, var outcome: TaskOutcome[OutResponse]):
    _ExchangePtr(unsafe_from_address=x)[].outcome = outcome^


__async def _exchange(x: Int) -> Int:
    var client = _client()
    var request = _request_of(x)
    var outcome = __await client.fetch(request, _redirects_of(x))
    _keep(x, outcome^)
    return 0


struct TestClient(Movable):
    """Requests to an application from a test (module docs). It owns the
    application, and the server it runs on stops when the client goes."""

    var _server: HttpServer
    var _base: String
    var _jar_names: List[String]
    var _jar_values: List[String]
    var follow_redirects: Bool

    def __init__[A: App](out self, var app: A, config: ServerConfig = ServerConfig.default()) raises:
        """Start `app` on a server of its own in this process (one worker,
        an ephemeral port on 127.0.0.1), with `config`."""
        self._server = HttpServer.start(app^, "127.0.0.1", 0, 1, config)
        self._base = String("http://127.0.0.1:", self._server.port())
        self._jar_names = List[String]()
        self._jar_values = List[String]()
        self.follow_redirects = True

    def __deinit__(deinit self):
        self._server.stop()

    def port(self) -> Int:
        """The port the application listens on (to reach it some other
        way: a WebSocket client, a raw socket)."""
        return self._server.port()

    def url(self, path: StringSpan) -> String:
        """The absolute URL of `path` on the application."""
        return String(self._base, path)

    def get(mut self, path: StringSpan, headers: List[Header] = List[Header]()) raises -> TestResponse:
        return self.request("GET", path, headers=headers)

    def delete(mut self, path: StringSpan, headers: List[Header] = List[Header]()) raises -> TestResponse:
        return self.request("DELETE", path, headers=headers)

    def head(mut self, path: StringSpan, headers: List[Header] = List[Header]()) raises -> TestResponse:
        return self.request("HEAD", path, headers=headers)

    def options(mut self, path: StringSpan, headers: List[Header] = List[Header]()) raises -> TestResponse:
        return self.request("OPTIONS", path, headers=headers)

    def post(
        mut self, path: StringSpan, body: StringSpan = "", content_type: StringSpan = "", headers: List[Header] = List[Header]()
    ) raises -> TestResponse:
        return self.request("POST", path, body, content_type, headers)

    def put(
        mut self, path: StringSpan, body: StringSpan = "", content_type: StringSpan = "", headers: List[Header] = List[Header]()
    ) raises -> TestResponse:
        return self.request("PUT", path, body, content_type, headers)

    def patch(
        mut self, path: StringSpan, body: StringSpan = "", content_type: StringSpan = "", headers: List[Header] = List[Header]()
    ) raises -> TestResponse:
        return self.request("PATCH", path, body, content_type, headers)

    def request(
        mut self,
        method: StringSpan,
        path: StringSpan,
        body: StringSpan = "",
        content_type: StringSpan = "",
        headers: List[Header] = List[Header](),
    ) raises -> TestResponse:
        """`method` on `path` (with its query, if any), `body` with its
        length, `content_type` as Content-Type if given, then `headers`,
        then the cookies kept. Raises if no response came."""
        return self.request_bytes(method, path, body.as_bytes(), content_type, headers)

    def request_bytes(
        mut self,
        method: StringSpan,
        path: StringSpan,
        body: Span[UInt8, _],
        content_type: StringSpan = "",
        headers: List[Header] = List[Header](),
    ) raises -> TestResponse:
        """`request` with a body of any bytes."""
        if not path.startswith("/"):
            raise Error("a TestClient path starts with '/': ", path)
        var r = OutRequest(self.url(path), method)
        r.body = List[UInt8](body)
        if content_type.byte_length() > 0:
            r.header("Content-Type", content_type)
        for h in headers:
            r.headers.append(h.copy())
        var cookie = self._cookie_header()
        if cookie.byte_length() > 0:
            r.header("Cookie", cookie)
        var x = unsafe_alloc[_Exchange](1)
        x.unsafe_write(_Exchange(r^, 5 if self.follow_redirects else 0))
        var rt = Runtime()
        _ = rt.block_on(_exchange(Int(x)))
        _ = rt^
        var outcome = TaskOutcome[OutResponse].cancelled()
        swap(outcome, x[].outcome)
        x.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=x).unsafe_with_layout(Layout[_Exchange].single()))
        if not outcome.is_success():
            raise Error("TestClient: ", method, " ", path, " got no response: ", outcome.error.message)
        var response = TestResponse(outcome.take_value())
        self._keep_cookies(response)
        return response^

    # ------------------------------------------------------------- cookies

    def cookie(self, name: StringSpan) -> String:
        """The value kept for cookie `name`, or ""."""
        for i in range(len(self._jar_names)):
            if self._jar_names[i] == name:
                return self._jar_values[i].copy()
        return String()

    def set_cookie(mut self, name: StringSpan, value: StringSpan):
        """Keep `name=value` as if a response had set it ("" removes it)."""
        for i in range(len(self._jar_names)):
            if self._jar_names[i] == name:
                if value.byte_length() == 0:
                    _ = self._jar_names.pop(i)
                    _ = self._jar_values.pop(i)
                else:
                    self._jar_values[i] = String(value)
                return
        if value.byte_length() > 0:
            self._jar_names.append(String(name))
            self._jar_values.append(String(value))

    def clear_cookies(mut self):
        self._jar_names.clear()
        self._jar_values.clear()

    def _cookie_header(self) -> String:
        var out = String()
        for i in range(len(self._jar_names)):
            if i > 0:
                out += "; "
            out += self._jar_names[i]
            out += "="
            out += self._jar_values[i]
        return out^

    def _keep_cookies(mut self, response: TestResponse):
        for line in response.header_all("set-cookie"):
            var pair_end = line.find(";").or_else(-1)
            var pair = line[byte=0 : pair_end if pair_end >= 0 else line.byte_length()]
            var eq = pair.find("=").or_else(-1)
            if eq <= 0:
                continue
            var name = String(pair[byte=0:eq].strip())
            var value = String(pair[byte = eq + 1 :].strip())
            if pair_end >= 0 and _expires_now(line[byte=pair_end:]):
                value = String()
            self.set_cookie(name, value)


@no_inline
def _expires_now(attrs: StringSpan) -> Bool:
    """Whether a cookie's attributes (`; Path=/; Max-Age=0`) remove it."""
    var a = ascii_lower(attrs)
    var at = 0
    while at < a.byte_length():
        var end = a.find(";", at).or_else(-1)
        if end < 0:
            end = a.byte_length()
        if String(a[byte=at:end].strip()) == "max-age=0":
            return True
        at = end + 1
    return False
