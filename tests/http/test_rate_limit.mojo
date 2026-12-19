# The rate limiter (mojo_http/middleware/rate_limit.mojo): the allowance and
# its refill, clients told apart (by a field, and by the address a trusted
# proxy forwards), paths left out, and one table for all the workers of a
# server.

from std.testing import assert_equal, assert_true, TestSuite
from std.time import perf_counter_ns, sleep

from mojo_http.client.protocol import Header
from mojo_http.http import HttpServer, ProxyHeaders, Request, Response, Router, WithMiddleware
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


comptime CLOCK_SLACK_NS = 1_000_000
"""A worker reads its clock once a scheduler tick: a request may be stamped
that much before this test saw it sent."""


struct Allowance(Movable):
    """What a client's allowance can be, by this test's own clock (a steady
    one, as the server's is: only spans of time are compared): it grows
    by `rate` a nanosecond up to `burst`, and each request let through takes
    one. The server stamped a request somewhere between its sending and its
    answer, so the allowance is known between two bounds, `least` and
    `most`. An answer the bounds leave no choice about is asserted. One
    they leave open (the test was held up, at the wrong moment, for about
    as long as the limiter's interval) is taken as it comes and narrows
    them: a machine that is slow makes this test say less, never fail."""

    var rate: Float64
    var burst: Float64
    var least: Float64
    var most: Float64
    var sent: Int
    var answered: Int

    def __init__(out self, requests: Int, per_seconds: Int, burst: Int):
        self.rate = Float64(requests) / (Float64(per_seconds) * 1e9)
        self.burst = Float64(burst)
        self.least = Float64(burst)
        self.most = Float64(burst)
        self.sent = perf_counter_ns()
        self.answered = self.sent


def ask(mut client: TestClient, mut allowance: Allowance) raises -> Int:
    """One request: its status, checked against the allowance's bounds."""
    var sent = perf_counter_ns()
    var status = client.get("/hello").status
    var answered = perf_counter_ns()
    var shortest = max(sent - CLOCK_SLACK_NS - allowance.answered, 0)
    var longest = answered - allowance.sent + CLOCK_SLACK_NS
    allowance.least = min(allowance.burst, allowance.least + allowance.rate * Float64(shortest))
    allowance.most = min(allowance.burst, allowance.most + allowance.rate * Float64(longest))
    allowance.sent = sent
    allowance.answered = answered
    # (1e-9 of a request is this arithmetic's own error, far below one of
    # the limiter's nanoseconds.)
    if allowance.least >= 1.0 - 1e-9:
        assert_equal(status, 200)
    elif allowance.most < 1.0 - 1e-9:
        assert_equal(status, 429)
    if status == 200:
        allowance.least = max(allowance.least, 1.0) - 1.0
        allowance.most = max(allowance.most, 1.0) - 1.0
    else:
        assert_equal(status, 429)
        allowance.most = min(allowance.most, 1.0)
    return status


def test_it_refills_evenly() raises:
    var app = WithMiddleware(routes())
    app.add(RateLimit(10, per_seconds=1, burst=2))  # one every 100 ms, two at once
    var client = TestClient(app^)
    var allowance = Allowance(10, 1, 2)
    # Two at once and no third; after 150 ms one more, not two; after
    # another 350 ms two, though more than two intervals have gone by. On a
    # machine that keeps up, each of the eight answers is the only one the
    # bounds allow: 200 200 429, 200 429, 200 200 429.
    _ = ask(client, allowance)
    _ = ask(client, allowance)
    _ = ask(client, allowance)
    sleep(0.15)
    _ = ask(client, allowance)
    _ = ask(client, allowance)
    sleep(0.35)
    _ = ask(client, allowance)
    _ = ask(client, allowance)
    _ = ask(client, allowance)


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


def from_address(mut client: TestClient, address: StringSpan) raises -> Int:
    """The status of a request the proxy says came from `address`."""
    return client.get("/hello", one("X-Forwarded-For", address)).status


def test_a_forwarded_client_is_counted_as_a_connections_is() raises:
    """Behind a trusted proxy (the test's own address) a client is the
    address forwarded, as a connection from it would be counted: an IPv6
    address by its first 64 bits, however it is written, and an
    IPv4-mapped one as the IPv4 address."""
    var app = WithMiddleware(routes())
    app.add(RateLimit(2, per_seconds=60, proxy=ProxyHeaders("127.0.0.1")))
    var client = TestClient(app^)
    # One /64 is one client, whatever its last 64 bits and their spelling.
    assert_equal(from_address(client, "2001:db8:1:2::1"), 200)
    assert_equal(from_address(client, "2001:db8:1:2::2"), 200)
    assert_equal(from_address(client, "2001:db8:1:2::3"), 429)
    assert_equal(from_address(client, "2001:0DB8:1:2:0:0:0:9"), 429)
    assert_equal(from_address(client, "2001:db8:1:2:ffff:ffff:ffff:ffff"), 429)
    # Another network is another client.
    assert_equal(from_address(client, "2001:db8:1:3::1"), 200)
    # An IPv4 client, and the same one written as an IPv4-mapped address.
    assert_equal(from_address(client, "203.0.113.7"), 200)
    assert_equal(from_address(client, "::ffff:203.0.113.7"), 200)
    assert_equal(from_address(client, "203.0.113.7"), 429)
    assert_equal(from_address(client, "::ffff:cb00:7107"), 429)
    assert_equal(from_address(client, "203.0.113.8"), 200)
    # The proxy's own requests (nothing forwarded) are the proxy's.
    assert_equal(client.get("/hello").status, 200)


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


def test_a_table_too_small_still_counts() raises:
    """More clients active at once than the table has places: one it has
    no place for is counted from where the client there with the least
    against it stands. None goes uncounted."""
    var app = WithMiddleware(routes())
    app.add(RateLimit(1, per_seconds=60, by_header="X-API-Key", slots=8))
    var client = TestClient(app^)
    for i in range(8):
        var key = String("client-", i)
        assert_equal(client.get("/hello", one("X-API-Key", key)).status, 200, key)
    # Every place now holds a client that has used its allowance, so a
    # ninth client is refused as their second requests are, and so on.
    for i in range(8, 40):
        var key = String("client-", i)
        assert_equal(client.get("/hello", one("X-API-Key", key)).status, 429, key)
    for i in range(8):
        var key = String("client-", i)
        assert_equal(client.get("/hello", one("X-API-Key", key)).status, 429, key)


def test_over_its_allowance_a_client_stays_refused_in_a_crowd() raises:
    """A client that has used its allowance, then thirty others crowding
    the table's eight places: whatever becomes of its place, what is
    counted against it is not forgotten."""
    var app = WithMiddleware(routes())
    app.add(RateLimit(3, per_seconds=60, by_header="X-API-Key", slots=8))
    var client = TestClient(app^)
    for _ in range(3):
        assert_equal(client.get("/hello", one("X-API-Key", "target")).status, 200)
    assert_equal(client.get("/hello", one("X-API-Key", "target")).status, 429)
    for i in range(30):
        _ = client.get("/hello", one("X-API-Key", String("other-", i)))
    assert_equal(client.get("/hello", one("X-API-Key", "target")).status, 429)
    assert_equal(client.get("/hello", one("X-API-Key", "target")).status, 429)


def test_two_limiters_a_request_passes_both() raises:
    """A limit by address ahead of one by key. Callers who make up a key
    for each request get as far as the address is allowed and no further,
    and a response carries one set of fields: those of the limiter that
    leaves the request less."""
    var app = WithMiddleware(routes())
    app.add(RateLimit(5, per_seconds=60))
    app.add(RateLimit(2, per_seconds=60, by_header="X-API-Key"))
    var client = TestClient(app^)
    var first = client.get("/hello", one("X-API-Key", "alpha"))
    assert_equal(first.status, 200)
    assert_equal(len(first.header_all("ratelimit-limit")), 1)
    assert_equal(first.header("ratelimit-limit"), "2")
    assert_equal(first.header("ratelimit-remaining"), "1")
    assert_equal(client.get("/hello", one("X-API-Key", "alpha")).status, 200)
    var over_the_key = client.get("/hello", one("X-API-Key", "alpha"))
    assert_equal(over_the_key.status, 429)
    assert_equal(len(over_the_key.header_all("ratelimit-limit")), 1)
    assert_equal(over_the_key.header("ratelimit-limit"), "2")
    # Three of the address's five are gone. A new key each time now:
    assert_equal(client.get("/hello", one("X-API-Key", "beta")).status, 200)
    var last = client.get("/hello", one("X-API-Key", "gamma"))
    assert_equal(last.status, 200)
    assert_equal(len(last.header_all("ratelimit-limit")), 1)
    assert_equal(last.header("ratelimit-limit"), "5")
    assert_equal(last.header("ratelimit-remaining"), "0")
    var over_the_address = client.get("/hello", one("X-API-Key", "delta"))
    assert_equal(over_the_address.status, 429)
    assert_equal(len(over_the_address.header_all("ratelimit-limit")), 1)
    assert_equal(over_the_address.header("ratelimit-limit"), "5")


def test_where_a_client_is_counted_cannot_be_foreseen() raises:
    """Each limiter draws a number that goes into every client's hash, and
    its copies (one a worker) share it with the table."""
    var a = RateLimit(1)
    var b = RateLimit(1)
    var c = a.copy()
    assert_true(a._seed != b._seed)
    assert_true(c._seed == a._seed)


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
    var response = String(StringSpan(unsafe_from_utf8=Span(got)))
    var at = response.find("\r\n\r\n").or_else(-1)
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


def test_a_period_too_long_for_the_clock_still_limits() raises:
    # One request in a period written as long as a number goes: one request.
    # (In nanoseconds the period used to wrap round to less than nothing, which
    # made it a nanosecond: no limit at all.)
    for seconds in [Int.max, Int.max // 1_000_000_000 + 1]:
        var app = WithMiddleware(routes())
        app.add(RateLimit(1, per_seconds=seconds))
        var client = TestClient(app^)
        var first = client.get("/hello")
        assert_equal(first.status, 200)
        assert_equal(first.header("ratelimit-remaining"), "0")
        assert_true(Int(first.header("ratelimit-reset")) > 0, first.header("ratelimit-reset"))
        var over = client.get("/hello")
        assert_equal(over.status, 429, String(seconds))
        assert_true(Int(over.header("retry-after")) > 1_000_000_000, over.header("retry-after"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
