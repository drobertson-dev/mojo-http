# The rate limiter (mojo_http/middleware/rate_limit.mojo): the allowance and
# its refill, clients told apart, paths left out, and one table for all the
# workers of a server.

from std.testing import assert_equal, assert_true, TestSuite
from std.time import sleep

from mojo_http.client.protocol import Header
from mojo_http.http import HttpServer, Request, Response, Router, WithMiddleware
from mojo_http.middleware import RateLimit
from mojo_http.net import connect
from mojo_http.runtime import Runtime, current_executor, now_ns
from mojo_http.testing import TestClient


def hello(req: Request, res: Response):
    res.text("hello")


def who(req: Request, res: Response):
    """Which worker answers: its executor's address."""
    res.text(Int(current_executor()))


def routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get("/who", who)
    r.get("/health", hello)
    return r^


def one(name: StringSpan, value: StringSpan) -> List[Header]:
    var out = List[Header]()
    out.append(Header(name, value))
    return out^


def test_an_allowance_and_what_is_over_it() raises:
    var app = WithMiddleware(routes())
    app.add(RateLimit(5, per_seconds=60))
    var client = TestClient(app^)
    for i in range(5):
        var r = client.get("/hello")
        assert_equal(r.status, 200)
        assert_equal(r.header("ratelimit-limit"), "5")
        assert_equal(r.header("ratelimit-remaining"), String(4 - i))
    var over = client.get("/hello")
    assert_equal(over.status, 429)
    assert_equal(over.text(), "{\"detail\":\"Too Many Requests\"}")
    assert_equal(over.header("content-type"), "application/json")
    assert_equal(over.header("ratelimit-remaining"), "0")
    var wait = Int(over.header("retry-after"))
    assert_true(wait >= 1 and wait <= 12, over.header("retry-after"))
    assert_equal(client.get("/hello").status, 429)


def test_it_refills_evenly() raises:
    var app = WithMiddleware(routes())
    app.add(RateLimit(10, per_seconds=1, burst=2))  # one every 100 ms, two at once
    var client = TestClient(app^)
    assert_equal(client.get("/hello").status, 200)
    assert_equal(client.get("/hello").status, 200)
    assert_equal(client.get("/hello").status, 429)
    sleep(0.15)
    assert_equal(client.get("/hello").status, 200)
    assert_equal(client.get("/hello").status, 429)
    sleep(0.35)
    assert_equal(client.get("/hello").status, 200)
    assert_equal(client.get("/hello").status, 200)
    assert_equal(client.get("/hello").status, 429)


def test_clients_told_apart_by_a_field() raises:
    var app = WithMiddleware(routes())
    app.add(RateLimit(2, per_seconds=60, by_header="X-API-Key"))
    var client = TestClient(app^)
    assert_equal(client.get("/hello", one("X-API-Key", "alpha")).status, 200)
    assert_equal(client.get("/hello", one("X-API-Key", "alpha")).status, 200)
    assert_equal(client.get("/hello", one("X-API-Key", "alpha")).status, 429)
    # Another key has its own allowance; so has the address, without a key.
    assert_equal(client.get("/hello", one("X-API-Key", "beta")).status, 200)
    assert_equal(client.get("/hello").status, 200)
    assert_equal(client.get("/hello").status, 200)
    assert_equal(client.get("/hello").status, 429)
    assert_equal(client.get("/hello", one("X-API-Key", "beta")).status, 200)
    assert_equal(client.get("/hello", one("X-API-Key", "beta")).status, 429)


def test_paths_left_out_and_no_fields() raises:
    var app = WithMiddleware(routes())
    var exempt: List[String] = ["/health"]
    app.add(RateLimit(1, per_seconds=60, exempt=exempt, headers=False))
    var client = TestClient(app^)
    var first = client.get("/hello")
    assert_equal(first.status, 200)
    assert_equal(first.header("ratelimit-limit"), "")
    assert_equal(client.get("/hello").status, 429)
    for _ in range(5):
        assert_equal(client.get("/health").status, 200)


def test_a_table_too_small_lets_through() raises:
    var app = WithMiddleware(routes())
    app.add(RateLimit(1, per_seconds=60, by_header="X-API-Key", slots=8))
    var client = TestClient(app^)
    var refused = 0
    for i in range(40):
        # Forty clients, each asking twice: the second is refused for those
        # the table had room for; none is refused the first time.
        var key = String("client-", i)
        assert_equal(client.get("/hello", one("X-API-Key", key)).status, 200, key)
        if client.get("/hello", one("X-API-Key", key)).status == 429:
            refused += 1
    assert_true(refused >= 8, String(refused))


@no_inline
def take(dest: Int, src: Int, n: Int):
    var out = Pointer[List[UInt8], MutUntrackedOrigin](unsafe_from_address=dest)
    for i in range(n):
        out[].append(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src + i)[])


__async def exchange(port: Int, text: Int, n: Int, dest: Int) -> Int:
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    _ = __await c.stream.write_all(text, n)
    var buffer = List[UInt8](length=4096, fill=0)
    var deadline = now_ns() + 3_000_000_000
    while True:
        var r = __await c.stream.read_until(Int(buffer.unsafe_ptr()), 4096, deadline)
        if not r.ok() or r.n == 0:
            break
        take(dest, Int(buffer.unsafe_ptr()), r.n)
    c.stream.close()
    _ = buffer^
    return 0


def on_a_new_connection(port: Int, mut body: String) -> Int:
    """A request on a connection of its own: the status, and the body."""
    var text = String("GET /who HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var got = List[UInt8]()
    var rt = Runtime()
    _ = rt.block_on(exchange(port, Int(text.unsafe_ptr()), text.byte_length(), Int(Pointer(to=got))))
    _ = rt^
    _ = text^
    var response = String(StringSlice(unsafe_from_utf8=Span(got)))
    var at = response.find("\r\n\r\n")
    body = String(response[byte = at + 4 :]) if at >= 0 else String()
    try:
        return Int(String(response[byte=9:12]))
    except:
        return -1


def test_all_the_workers_count_together() raises:
    # Sixty connections to a server of four workers, which the kernel
    # spreads among them: twelve requests are let through in all, not
    # twelve a worker; and more than one worker let some through.
    var app = WithMiddleware(routes())
    app.add(RateLimit(12, per_seconds=600))
    var server = HttpServer.start(app^, "127.0.0.1", 0, workers=4)
    var ok = 0
    var limited = 0
    var workers = List[String]()
    for _ in range(60):
        var body = String()
        var status = on_a_new_connection(server.port(), body)
        if status == 200:
            ok += 1
            if body not in workers:
                workers.append(body^)
        elif status == 429:
            limited += 1
    server.stop()
    _ = server.join()
    assert_equal(ok, 12)
    assert_equal(limited, 48)
    assert_true(len(workers) > 1, String("one worker answered them all: ", len(workers)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
