# The outbound client (mojo_http/client/client.mojo) against this server:
# a response read, its connection pooled and reused; a chunked response; a
# body sent; HTTP errors as ordinary responses; HEAD; a deadline that
# passes; a refused connection; a name looked up (localhost); and the
# requests it refuses (TLS to a plain server, a field it writes itself).
# Then HTTPS against this server's TLS (tests/client/data's certificate):
# by name and by address, pooled, chunked, bodies of several records, and
# an untrusted certificate refused. Then an API route calling an upstream
# through http_app.outbound, its handler raising right after the await, as
# examples/outbound_app.mojo's does.

from std.os import abort
from std.pathlib import Path
from std.testing import assert_equal, assert_true, TestSuite

from http_app.outbound import Client as OutboundClient
from mojo_http.api import Api, AsyncRoute, HTTPException, State
from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import ERR_HTTP_CLIENT, Request, Response
from mojo_http.http import HttpServer, Request as ServerRequest, Response as ServerResponse, Router
from mojo_http.runtime import Runtime, now_ns, sleep_ms
from mojo_http.runtime.io import ERR_TIMED_OUT
from mojo_http.tls.client import ERR_TLS_CERTIFICATE, ERR_TLS_CLIENT


def hello(req: ServerRequest, res: ServerResponse):
    res.header("Content-Type", "text/plain")
    res.text("hello")


__async def parts(req: ServerRequest, res: ServerResponse) -> Int:
    res.text("p0;")
    var i = 1
    while i < 4:
        if __await res.send(String("p", i, ";")) != 0:
            return 1
        _ = __await sleep_ms(5)
        i += 1
    return 0


__async def echo(req: ServerRequest, res: ServerResponse) -> Int:
    if __await req.read_body() != 0:
        return 1
    res.header("X-Method", String(req.method()))
    res.write_bytes(req.body_bytes())
    return 0


__async def sleepy(req: ServerRequest, res: ServerResponse) -> Int:
    _ = __await sleep_ms(300)
    res.text("slept")
    return 0


def routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get[parts]("/parts")
    r.post[echo]("/echo")
    r.get[sleepy]("/sleepy")
    return r^


def start() raises -> HttpServer:
    return HttpServer.start(routes(), "127.0.0.1", 0, workers=1)


comptime DATA = "tests/client/data/"


def start_tls() raises -> HttpServer:
    var cert = Path(String(DATA, "server_cert.pem")).read_text()
    var key = Path(String(DATA, "server_key.pem")).read_text()
    return HttpServer.start_tls(routes(), "127.0.0.1", 0, cert, key, workers=1)


# ------------------------------------------------------------ client side


@no_inline
def make_client(ca_file: StaticString = "") -> Client:
    try:
        return Client(ClientTlsConfig(ca_file), capacity=4, per_origin=2)
    except e:
        abort(String(e))


@no_inline
def make(url: String, method: StaticString = "GET", body: StaticString = "") -> Request:
    try:
        return Request(url, method, body)
    except e:
        abort(String(e))


@no_inline
def url(port: Int, path: StaticString, host: StaticString = "127.0.0.1") -> String:
    return String("http://", host, ":", port, path)


@no_inline
def record(dest: Int, i: Int, var o: TaskOutcome[Response]):
    """status|body|reused|chunked, or "failed CODE: message" or "cancelled",
    to the `i`th String at `dest`."""
    var s = Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)
    var text: String
    if o.is_success():
        var r = o.take_value()
        var body = String(StringSlice(unsafe_from_utf8=Span(r.body)))
        var x = String()
        for h in r.headers:
            if h.name == "x-method":
                x = String(StringSlice(unsafe_from_utf8=Span(h.value)))
        text = String(r.status, "|", body, "|", r.reused, "|", r.chunked, "|", x)
    elif o.kind == TaskOutcome[Response].CANCELLED:
        text = "cancelled"
    else:
        text = String("failed ", o.error.code, ": ", o.error.message)
    s[][i] = text^


@no_inline
def idle(client: Client) -> Int:
    return client.idle_count()


@no_inline
def with_field(var r: Request, name: StaticString) -> Request:
    r.header(name, "x")
    return r^


__async def scenario(port: Int, closed_port: Int, dest: Int) -> Int:
    var client = make_client()
    var hello_req = make(url(port, "/hello"))
    var o1 = __await client.request(hello_req)
    record(dest, 0, o1^)
    var o2 = __await client.request(hello_req)
    record(dest, 1, o2^)
    var parts_req = make(url(port, "/parts"))
    var o3 = __await client.request(parts_req)
    record(dest, 2, o3^)
    var post = make(url(port, "/echo"), "POST", "a body")
    var o4 = __await client.request(post)
    record(dest, 3, o4^)
    var missing = make(url(port, "/missing"))
    var o5 = __await client.request(missing)
    record(dest, 4, o5^)
    var head = make(url(port, "/hello"), "HEAD")
    var o6 = __await client.request(head)
    record(dest, 5, o6^)
    var slow = make(url(port, "/sleepy"))
    var o7 = __await client.request(slow, now_ns() + 50_000_000)
    record(dest, 6, o7^)
    var refused = make(url(closed_port, "/"))
    var o8 = __await client.request(refused)
    record(dest, 7, o8^)
    var named = make(url(port, "/hello", "localhost"))
    var o9 = __await client.request(named)
    record(dest, 8, o9^)
    var https = make(String("https://127.0.0.1:", port, "/"))
    var o10 = __await client.request(https, now_ns() + 300_000_000)
    record(dest, 9, o10^)
    var bad = with_field(make(url(port, "/hello")), "Content-Length")
    var o11 = __await client.request(bad)
    record(dest, 10, o11^)
    Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)[][11] = String(idle(client))
    return 0


@no_inline
def make_big(url: String) -> Request:
    """A POST of 64 KiB: a request and a response of several records."""
    try:
        return Request(url, "POST", String("0123456789abcdef") * 4096)
    except e:
        abort(String(e))


@no_inline
def url_s(port: Int, path: StaticString, host: StaticString) -> String:
    return String("https://", host, ":", port, path)


@no_inline
def record_len(dest: Int, i: Int, var o: TaskOutcome[Response]):
    """status|body length|reused, or the failure."""
    var s = Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var r = o.take_value()
        s[][i] = String(r.status, "|", len(r.body), "|", r.reused)
    else:
        s[][i] = String("failed ", o.error.code, ": ", o.error.message)


__async def secure(port: Int, dest: Int) -> Int:
    var client = make_client(DATA + "ca.pem")
    var named = make(url_s(port, "/hello", "localhost"))
    var o1 = __await client.request(named)
    record(dest, 0, o1^)
    var o2 = __await client.request(named)
    record(dest, 1, o2^)
    var parts_req = make(url_s(port, "/parts", "localhost"))
    var o3 = __await client.request(parts_req)
    record(dest, 2, o3^)
    var post = make(url_s(port, "/echo", "127.0.0.1"), "POST", "a body")
    var o4 = __await client.request(post)
    record(dest, 3, o4^)
    var big = make_big(url_s(port, "/echo", "127.0.0.1"))
    var o5 = __await client.request(big)
    record_len(dest, 4, o5^)
    var stranger = make_client("tests/tls/data/test_ecdsa_cert.pem")
    var o6 = __await stranger.request(named)
    record(dest, 5, o6^)
    Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)[][6] = String(idle(client))
    return 0


def test_https() raises:
    var server = start_tls()
    var out = List[String](length=12, fill=String())
    var rt = Runtime()
    _ = rt.block_on(secure(server.port(), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(out[0], "200|hello|False|False|")
    assert_equal(out[1], "200|hello|True|False|")  # the pooled TLS connection
    assert_equal(out[2], "200|p0;p1;p2;p3;|True|True|")
    assert_equal(out[3], "200|a body|False|False|POST")  # by address: an origin of its own
    assert_equal(out[4], String("200|", 65536, "|True"))
    assert_true(out[5].startswith(String("failed ", ERR_TLS_CERTIFICATE, ": certificate rejected")), out[5])
    assert_equal(out[6], "2")


def closed_port() raises -> Int:
    """A port nothing listens on: a server's, once it has stopped."""
    var s = start()
    var p = s.port()
    s.stop()
    _ = s.join()
    return p


struct Upstream(Copyable):
    var url: String
    var client: Optional[OutboundClient]

    def __init__(out self, var url: String):
        self.url = url^
        self.client = None

    def __init__(out self, *, copy: Self):
        self.url = copy.url.copy()
        self.client = None  # each worker makes its own


@fieldwise_init
struct Fetched(Copyable):
    var status: Int
    var body: String
    var reused: Bool


struct Fetch(AsyncRoute):
    comptime Out = Fetched
    var req: ServerRequest
    var state: State[Upstream]

    __async def handle(self) raises -> Fetched:
        if not self.state[].client:
            self.state[].client = OutboundClient(self.req.context(), ClientTlsConfig())
        var client = self.state[].client.value()
        var request = Request(self.state[].url)
        var result = __await client.request(self.req.context(), request)
        if not result.is_success():
            raise HTTPException(502, String("upstream: ", result.error.message))
        var response = result.take_value()
        return Fetched(response.status, String(StringSlice(unsafe_from_utf8=Span(response.body))), response.reused)


__async def through(port: Int, dest: Int) -> Int:
    var client = make_client()
    var r = make(url(port, "/fetch"))
    var o1 = __await client.request(r)
    record(dest, 0, o1^)
    var o2 = __await client.request(r)
    record(dest, 1, o2^)
    return 0


def test_api_route_calling_upstream() raises:
    var upstream = start()
    var gone = closed_port()
    var api = Api[Upstream](Upstream(url(upstream.port(), "/hello")), title="Through")
    api.get[Fetch]("/fetch")
    var front = HttpServer.start(api^, "127.0.0.1", 0, workers=1)
    var broken = Api[Upstream](Upstream(url(gone, "/hello")), title="Through")
    broken.get[Fetch]("/fetch")
    var front2 = HttpServer.start(broken^, "127.0.0.1", 0, workers=1)
    var out = List[String](length=12, fill=String())
    var rt = Runtime()
    _ = rt.block_on(through(front.port(), Int(Pointer(to=out))))
    var bad = List[String](length=12, fill=String())
    _ = rt.block_on(through(front2.port(), Int(Pointer(to=bad))))
    front.stop()
    _ = front.join()
    front2.stop()
    _ = front2.join()
    upstream.stop()
    _ = upstream.join()
    assert_equal(out[0], '200|{"status":200,"body":"hello","reused":false}|False|False|')
    assert_equal(out[1], '200|{"status":200,"body":"hello","reused":true}|True|False|')
    assert_true(bad[0].startswith('502|{"detail":"upstream: can'), bad[0])


def test_requests() raises:
    var server = start()
    var port = server.port()
    var nobody = closed_port()
    var out = List[String](length=12, fill=String())
    var rt = Runtime()
    _ = rt.block_on(scenario(port, nobody, Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(out[0], "200|hello|False|False|")
    assert_equal(out[1], "200|hello|True|False|")  # the pooled connection
    assert_equal(out[2], "200|p0;p1;p2;p3;|True|True|")  # chunked
    assert_equal(out[3], "200|a body|True|False|POST")
    assert_true(out[4].startswith("404|"), out[4])  # an ordinary response
    assert_equal(out[5], "200||True|False|")  # HEAD: no body
    assert_equal(out[6], String("failed ", ERR_TIMED_OUT, ": the request's deadline passed"))
    assert_true(out[7].startswith(String("failed ", ERR_HTTP_CLIENT, ": can't connect")), out[7])
    assert_true(out[8].startswith("200|hello|"), out[8])  # looked up
    assert_true(out[9].startswith(String("failed ", ERR_TLS_CLIENT, ": ")) or out[9].startswith(String("failed ", ERR_TIMED_OUT)), out[9])  # TLS to plain HTTP
    assert_true(out[10].startswith(String("failed ", ERR_HTTP_CLIENT, ": the client writes")), out[10])
    assert_true(Int(out[11]) >= 1, out[11])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
