"""`RateLimit`: so many requests a client, so often; the rest get a 429.

    api.add_middleware(RateLimit(100, per_seconds=60))             # by client address
    api.add_middleware(RateLimit(10, per_seconds=1, burst=30, by_header="X-API-Key"))

- **The rule.** A client may make `requests` every `per_seconds`, evenly
  (one every `per_seconds / requests`), and up to `burst` at once after a
  pause (by default `requests`: its whole allowance). This is the generic
  cell rate algorithm (a token bucket): there is no window whose edge lets
  twice the rate through.
- **A client** is its address: the IPv4 address, or an IPv6 address's
  first 64 bits (one network). Behind a proxy, give the proxies to trust
  (`proxy=ProxyHeaders(...)`): then it is the address they forward. With
  `by_header`, it is that request field's value (an API key, say), and the
  address for requests without one.
- **All the workers of a process count together,** in one table they
  share (`slots` clients, 16 bytes each: 1 MiB by default), without locks.
  Processes do not: several of them (the ASGI launcher's, several
  machines) each allow the rate. When more clients are active at once
  than the table has room near their place, the newest are let through
  uncounted rather than refused.
- **A request over the limit** gets a 429 with `Retry-After` (seconds) and
  `{"detail":"Too Many Requests"}`; the handler does not run.
- **Every response says where the client stands** (unless
  `headers=False`): `RateLimit-Limit`, `RateLimit-Remaining` and
  `RateLimit-Reset` (seconds until the allowance is whole again).
- `exempt` lists path prefixes that are not counted (a health check).
- Add it early, after `RequestId`: what it refuses then costs little.
"""

from std.atomic import Atomic, Ordering
from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.http import Middleware, ProxyHeaders, Request, Response

comptime _NOTE = "*rate_limit"
"""What `before` found for the request, for `on_head`: the requests left,
and the seconds until the allowance is whole."""
comptime _PROBES = 8
comptime _Words = Pointer[Atomic[Int], MutUntrackedOrigin]


@always_inline
def _mix(x: UInt64) -> UInt64:
    """splitmix64's finalizer."""
    var z = x + 0x9E3779B97F4A7C15
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) * 0x94D049BB133111EB
    return z ^ (z >> 31)


def _hash(text: Span[UInt8, _]) -> UInt64:
    """FNV-1a, then mixed."""
    var h: UInt64 = 0xCBF29CE484222325
    for b in text:
        h = (h ^ UInt64(b)) * 0x100000001B3
    return _mix(h)


struct RateLimit(Copyable, Middleware):
    """See the module docs."""

    var _table: Int
    """The table every copy shares: a count of the copies, then `_slots`
    pairs of words (a client's hash, or 0; and when its allowance would be
    whole again if it stopped now, in the clock's nanoseconds)."""
    var _slots: Int
    var _interval: Int
    """Nanoseconds a request."""
    var _tolerance: Int
    """How far ahead of the even rate a client may be: `burst - 1` intervals."""
    var _limit: Int
    var _proxy: ProxyHeaders
    var _by: String
    var _exempt: List[String]
    var _fields: Bool

    def __init__(
        out self,
        requests: Int,
        per_seconds: Int = 60,
        *,
        burst: Int = 0,
        by_header: String = "",
        proxy: ProxyHeaders = ProxyHeaders(),
        exempt: List[String] = List[String](),
        headers: Bool = True,
        slots: Int = 65536,
    ):
        self._limit = max(requests, 1)
        self._interval = max(max(per_seconds, 1) * 1_000_000_000 // self._limit, 1)
        self._tolerance = self._interval * (max(burst if burst > 0 else self._limit, 1) - 1)
        self._proxy = proxy.copy()
        self._by = by_header
        self._exempt = exempt.copy()
        self._fields = headers
        self._slots = max(slots, _PROBES)
        var words = 1 + 2 * self._slots
        var mem = alloc(Layout[Atomic[Int]](count=words))
        self._table = Int(mem^.unsafe_leak())
        var p = _Words(unsafe_from_address=self._table)
        for i in range(words):
            p.unsafe_offset(i).unsafe_write(Atomic[Int](0))
        p[].store[ordering=Ordering.RELEASE](1)

    def __init__(out self, *, copy: Self):
        self._table = copy._table
        self._slots = copy._slots
        self._interval = copy._interval
        self._tolerance = copy._tolerance
        self._limit = copy._limit
        self._proxy = copy._proxy.copy()
        self._by = copy._by.copy()
        self._exempt = copy._exempt.copy()
        self._fields = copy._fields
        _ = _Words(unsafe_from_address=self._table)[].fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)

    def __deinit__(deinit self):
        var p = _Words(unsafe_from_address=self._table)
        if p[].fetch_add[ordering=Ordering.ACQUIRE_RELEASE](-1) == 1:
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Atomic[Int]](count=1 + 2 * self._slots)))

    def _client(self, req: Request) -> UInt64:
        """Who is asking, as a number (never 0)."""
        var h: UInt64 = 0
        if self._by.byte_length() > 0 and req.has_header(self._by):
            h = _hash(req.header_bytes(self._by)) ^ 0x5555555555555555
        if h == 0 and self._proxy.active():
            var forwarded = self._proxy.resolve(req).client.copy()
            if forwarded.byte_length() > 0:
                h = _hash(forwarded.as_bytes())
        if h == 0:
            var v6 = req.peer_ipv6()
            if v6.hi != 0 or v6.lo != 0:
                h = _mix(v6.hi)
            else:
                h = _mix(UInt64(req.peer_ip()) | (UInt64(1) << 40))
        return h | 1

    def _slot(self, client: UInt64, now: Int) -> Int:
        """The table's pair for `client` (the index of its first word), its
        own already or taken over from a client whose allowance is whole;
        -1 if there is no room near its place."""
        var table = _Words(unsafe_from_address=self._table)
        var want = Int(client >> 1)  # (a positive Int; never 0 for a real client)
        if want == 0:
            want = 1
        var at = Int(client % UInt64(self._slots))
        var idle = -1
        for _ in range(_PROBES):
            var i = 1 + 2 * at
            var has = table[unsafe_offset=i].load[ordering=Ordering.ACQUIRE]()
            if has == want:
                return i
            if has == 0:
                var empty = 0
                if table[unsafe_offset=i].compare_exchange[
                    success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
                ](empty, want) or empty == want:
                    return i
            elif idle < 0 and table[unsafe_offset=i + 1].load[ordering=Ordering.ACQUIRE]() <= now:
                idle = i
            at = at + 1 if at + 1 < self._slots else 0
        if idle >= 0:
            # Another client's, whose allowance is whole: it loses nothing
            # by being forgotten, and what it left reads as "now".
            var other = table[unsafe_offset=idle].load[ordering=Ordering.ACQUIRE]()
            if other != want and table[unsafe_offset=idle + 1].load[ordering=Ordering.ACQUIRE]() <= now:
                if not table[unsafe_offset=idle].compare_exchange[
                    success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
                ](other, want) and other != want:
                    return -1
            return idle
        return -1

    def before(mut self, req: Request, res: Response) -> Bool:
        var path = req.path()
        for prefix in self._exempt:
            if path.startswith(prefix):
                return True
        var now = req.context().now_ns()
        var i = self._slot(self._client(req), now)
        if i < 0:
            return True  # no room to count this client: let through
        var table = _Words(unsafe_from_address=self._table)
        var whole = table[unsafe_offset=i + 1].load[ordering=Ordering.ACQUIRE]()
        while True:
            var base = max(whole, now)
            if base - now > self._tolerance:
                # Over: when the next request would be let through.
                var wait_s = (base - now - self._tolerance + 999_999_999) // 1_000_000_000
                res.status(429)
                res.header("Retry-After", String(wait_s))
                if self._fields:
                    res.header("RateLimit-Limit", String(self._limit))
                    res.header("RateLimit-Remaining", "0")
                    res.header("RateLimit-Reset", String((base - now + 999_999_999) // 1_000_000_000))
                res.header("Content-Type", "application/json")
                res.text("{\"detail\":\"Too Many Requests\"}")
                return False
            var next = base + self._interval
            if table[unsafe_offset=i + 1].compare_exchange[
                success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
            ](whole, next):
                if self._fields:
                    var left = (self._tolerance + self._interval - (next - now)) // self._interval
                    req._note(_NOTE, left, (next - now + 999_999_999) // 1_000_000_000)
                return True
            # (Another worker counted a request of this client's: again.)

    def on_head(mut self, req: Request, res: Response):
        var left = 0
        var reset = 0
        if self._fields and req._noted(_NOTE, 0, left, reset):
            res.header("RateLimit-Limit", String(self._limit))
            res.header("RateLimit-Remaining", String(left))
            res.header("RateLimit-Reset", String(reset))
