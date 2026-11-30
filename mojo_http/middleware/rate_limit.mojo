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
  (`proxy=ProxyHeaders(...)`): then it is the address they forward,
  counted the same way however it is written (an IPv6 address by its
  first 64 bits, an IPv4-mapped one as the IPv4 address). A request whose
  `X-Forwarded-For` has an entry that is not an address is counted as the
  proxy's own. With `by_header`, it is that request field's value (an API
  key, say), and the address for requests without one.
- **`by_header` takes the field at its word.** Anyone can send any value,
  and each new value is a new client with a whole allowance. So it is for
  a value something has already checked: a gateway's consumer id, or a key
  verified before this middleware runs. Where callers choose the value
  themselves, put a limit by address ahead of it; a request must pass
  both, and the response's fields are those of the one with less left:

      api.add_middleware(RateLimit(600, per_seconds=60))                      # an address
      api.add_middleware(RateLimit(60, per_seconds=60, by_header="X-API-Key"))  # a key

- **All the workers of a process count together,** in one table they
  share (`slots` clients, 16 bytes each: 1 MiB by default), without locks.
  Processes do not: several of them (the ASGI launcher's, several
  machines) each allow the rate.
- **No request goes uncounted.** When more clients are active at once than
  the table has room near their place, a new one takes the place of the
  client there with the least against it and is counted from where that
  one stood: a full table makes clients share an allowance, never have
  none, and the client furthest over its allowance is the last to lose
  its place. Where a client's count is kept depends on a number drawn when
  the limiter is made, so values can't be picked from outside to crowd
  one place.
- **A request over the limit** gets a 429 with `Retry-After` (seconds) and
  `{"detail":"Too Many Requests"}`; the handler does not run.
- **Every response says where the client stands** (unless
  `headers=False`): `RateLimit-Limit`, `RateLimit-Remaining` and
  `RateLimit-Reset` (seconds until the allowance is whole again).
- `exempt` lists path prefixes that are not counted (a health check).
- Add it early, after `RequestId`: what it refuses then costs little.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.time import perf_counter_ns

from mojo_http.http import Middleware, ProxyHeaders, Request, Response
from mojo_http.platform.clock import deadline_after, scaled
from mojo_http.platform.socket import Ipv6, parse_ipv4, parse_ipv6

comptime _NOTE = "*rate_limit"
"""Where the request stands with the limiter that has the least left for
it, for `on_head`: the requests left and, above their 32 bits, the seconds
until the allowance is whole; then which limiter that is (its table), so
that of several only it writes the fields. 0 for the limiter once one has
refused the request and written its own."""
comptime _LEFT_MASK = 0xFFFFFFFF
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


def _forwarded_client(text: String) -> UInt64:
    """A forwarded address as the same client its connection would be: the
    IPv4 address (an IPv4-mapped one too), or an IPv6 address's first 64
    bits, however it is written."""
    var v6 = Ipv6(0, 0)
    if text.find(":") >= 0 and parse_ipv6(text, v6):
        var mapped = v6.mapped_ipv4()
        if mapped >= 0:
            return _mix(UInt64(mapped) | (UInt64(1) << 40))
        return _mix(v6.hi)
    var v4 = parse_ipv4(text)
    if v4 >= 0:
        return _mix(UInt64(v4) | (UInt64(1) << 40))
    return _hash(text.as_bytes())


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
    var _seed: UInt64
    """Mixed into every client's hash: eight bytes of the system's entropy,
    drawn when the limiter is made. Where a client's count is kept can't
    then be worked out from outside."""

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
        self._interval = max(scaled(max(per_seconds, 1), 1_000_000_000) // self._limit, 1)
        self._tolerance = scaled(max(burst if burst > 0 else self._limit, 1) - 1, self._interval)
        self._proxy = proxy.copy()
        self._by = by_header
        self._exempt = exempt.copy()
        self._fields = headers
        self._slots = max(slots, _PROBES)
        var seed = List[UInt64](length=1, fill=0)
        if Int(external_call["getentropy", c_int](seed.unsafe_ptr(), 8)) != 0:
            # No entropy to be had: the clock, which is at least not a constant.
            seed[0] = _mix(UInt64(perf_counter_ns()))
        self._seed = seed[0]
        _ = seed^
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
        self._seed = copy._seed
        _ = _Words(unsafe_from_address=self._table)[].fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)

    def __deinit__(deinit self):
        var p = _Words(unsafe_from_address=self._table)
        if p[].fetch_add[ordering=Ordering.ACQUIRE_RELEASE](-1) == 1:
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Atomic[Int]](count=1 + 2 * self._slots)))

    def _client(self, req: Request) -> UInt64:
        """Who is asking, as a number (never 0) that can't be foreseen
        without the limiter's seed."""
        var h: UInt64 = 0
        if self._by.byte_length() > 0 and req.has_header(self._by):
            h = _hash(req.header_bytes(self._by)) ^ 0x5555555555555555
        if h == 0 and self._proxy.active():
            var forwarded = self._proxy.resolve(req).client.copy()
            if forwarded.byte_length() > 0:
                h = _forwarded_client(forwarded)
        if h == 0:
            var v6 = req.peer_ipv6()
            if v6.hi != 0 or v6.lo != 0:
                h = _mix(v6.hi)
            else:
                h = _mix(UInt64(req.peer_ip()) | (UInt64(1) << 40))
        return _mix(h ^ self._seed) | 1

    def _slot(self, client: UInt64, now: Int) -> Int:
        """The table's pair for `client` (the index of its first word): its
        own already, a free one, or one taken over. Taken over first from a
        client whose allowance is whole, which loses nothing by being
        forgotten. With none of those near its place, from the client
        there with the least against it, whose count the new one goes on
        from: so a request is never let through uncounted, and the client
        furthest over its allowance is the last to lose its place."""
        var table = _Words(unsafe_from_address=self._table)
        var want = Int(client >> 1)  # (a positive Int; never 0 for a real client)
        if want == 0:
            want = 1
        var at = Int(client % UInt64(self._slots))
        var take = 1 + 2 * at  # (if every place changes hands as it's looked at)
        var idle = -1
        var least = -1
        var least_whole = 0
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
            else:
                var whole = table[unsafe_offset=i + 1].load[ordering=Ordering.ACQUIRE]()
                if whole <= now:
                    if idle < 0:
                        idle = i
                elif least < 0 or whole < least_whole:
                    least = i
                    least_whole = whole
            at = at + 1 if at + 1 < self._slots else 0
        if idle >= 0:
            take = idle
        elif least >= 0:
            take = least
        # The place is this client's from here on. If another worker gives
        # it to a third client at the same moment, the two are counted
        # together there: still counted.
        var other = table[unsafe_offset=take].load[ordering=Ordering.ACQUIRE]()
        if other != want:
            _ = table[unsafe_offset=take].compare_exchange[
                success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
            ](other, want)
        return take

    def before(mut self, req: Request, res: Response) -> Bool:
        var path = req.path()
        for prefix in self._exempt:
            if path.startswith(prefix):
                return True
        var now = req.context().now_ns()
        var i = self._slot(self._client(req), now)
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
                # No limiter in front of this one adds its fields to the refusal.
                req._note(_NOTE, 0, 0)
                return False
            var next = deadline_after(base, self._interval)
            if table[unsafe_offset=i + 1].compare_exchange[
                success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
            ](whole, next):
                if self._fields:
                    var left = (self._tolerance + self._interval - (next - now)) // self._interval
                    var reset = (next - now + 999_999_999) // 1_000_000_000
                    # Of several limiters, the response's fields are those of
                    # the one that leaves the request the least.
                    var stands = 0
                    var whose = 0
                    if not (req._noted(_NOTE, 0, stands, whose) and (stands & _LEFT_MASK) <= left):
                        req._note(_NOTE, left | (min(reset, 0x7FFFFFFF) << 32), self._table)
                return True
            # (Another worker counted a request of this client's: again.)

    def on_head(mut self, req: Request, res: Response):
        var stands = 0
        var whose = 0
        if self._fields and req._noted(_NOTE, 0, stands, whose) and whose == self._table:
            res.header("RateLimit-Limit", String(self._limit))
            res.header("RateLimit-Remaining", String(stands & _LEFT_MASK))
            res.header("RateLimit-Reset", String(stands >> 32))
