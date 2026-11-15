"""A small router: an application (`app.mojo`) that picks a handler by
method and path. Written against the application interface only.

    var app = Router()
    app.get("/", index)                  # a synchronous handler
    app.get("/users/:id", show_user)     # req.param("id")
    app.post[upload]("/files/*path")     # an async handler; the rest of the path
    serve(app^, "0.0.0.0", 8080)

Patterns are split at `/`: a literal segment matches itself, `:name`
matches one non-empty segment, and a final `*name` (or `*`) matches the
rest of the path, possibly empty. Matching is exact otherwise (a trailing
slash is a different path), on the path without the query, and without
percent-decoding (parameters are the raw bytes). Routes are tried in the
order they were added; the first match wins. A GET route also answers
HEAD. A path that some route matches with another method gets 405 with an
`Allow` field (its methods, HEAD included where GET is) (or goes to the handler set with `method_not_allowed`, which
finds the methods in `req.param("*allow")`); one that no route matches goes
to the fallback (404 unless set with `fallback`).

Add every route before serving: each worker serves its own copy, so a
route added to the original afterwards reaches no worker.
"""

from std.ffi import c_int, external_call

from .app import App, AsyncHandler, Endpoint
from .parser import byte
from .server import Handler, Request, Response

comptime _LIT = 0
comptime _PARAM = 1
comptime _REST = 2


@fieldwise_init
struct _Route(ImplicitlyCopyable, Movable):
    var method_off: Int
    var method_len: Int
    """0: any method."""
    var pattern_off: Int
    var pattern_len: Int
    var seg_first: Int
    """Index of the first segment in `Router._segs` (3 ints each: kind,
    offset, length in the arena; for parameters, of the name)."""
    var seg_count: Int
    var allow_off: Int
    var allow_len: Int
    """The methods of every route with this pattern, for 405's `Allow`."""
    var endpoint: Endpoint


def _not_found(req: Request, res: Response):
    res.status(404)
    res.header("Content-Type", "text/plain")
    res.text("404 Not Found\n")


def _method_not_allowed(req: Request, res: Response):
    res.status(405)
    res.header("Allow", req.param("*allow"))
    res.header("Content-Type", "text/plain")
    res.text("405 Method Not Allowed\n")


@always_inline
def _byte(addr: Int, i: Int) -> UInt8:
    return Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[unsafe_offset=i]


comptime _HIT_MAX = 96
"""The longest method and path `Router` remembers the answer for."""
comptime _HIT_PARAMS = 2
"""How many of a route's parameters a slot keeps the places of."""
comptime _HIT_PAR = 1 + 4 * _HIT_PARAMS
comptime _HIT_SLOTS = 8
"""How many answers it remembers (a power of two), each method and path in the one slot
the method's first byte and length and the path's length and last byte choose: GET,
POST, PUT, PATCH and DELETE on one path each have their own."""


def _same(a: Int, an: Int, b: Int, bn: Int) -> Bool:
    if an != bn:
        return False
    for i in range(an):
        if _byte(a, i) != _byte(b, i):
            return False
    return True


struct Router(App):
    var _arena: List[UInt8]
    """Every string the router keeps: methods, patterns, parameter names,
    `Allow` values. Requests get views of it (parameter names), which stay
    valid because a worker's copy no longer changes once it serves."""
    var _routes: List[_Route]
    var _segs: List[Int]
    var _fallback: Endpoint
    var _not_allowed: Handler
    var last_match: Int
    """The index of the route `endpoint` last matched, or -1 (for
    mojo_http.api, which keeps per-route data by it)."""
    var _hit: List[UInt8]
    """A recent request's method, a space and path in each slot (up to _HIT_MAX bytes),
    whose answer is in `_hit_k`: requests repeat their paths, and a repeat skips the scan
    (the routes don't change once a worker serves)."""
    var _hit_len: List[Int]
    """How many of each slot's bytes are in use."""
    var _hit_k: List[Int]
    """The route each slot's matched, -1 for the fallback, -2 for nothing remembered."""
    var _hit_par: List[Int]
    """The parameters each slot's route takes from its path, _HIT_PAR Ints a slot: how
    many (-1: more than it keeps, so the pattern is walked again), then for each its
    name (offset in the arena, length) and its value (offset in the path, length). The
    same path again has the same values in the same places."""

    def __init__(out self):
        self._arena = List[UInt8](capacity=1024)
        self._routes = List[_Route]()
        self._segs = List[Int]()
        self._fallback = Endpoint.call(_not_found)
        self._not_allowed = _method_not_allowed
        self.last_match = -1
        self._hit = List[UInt8](length=_HIT_SLOTS * _HIT_MAX, fill=0)
        self._hit_len = List[Int](length=_HIT_SLOTS, fill=0)
        self._hit_k = List[Int](length=_HIT_SLOTS, fill=-2)
        self._hit_par = List[Int](length=_HIT_SLOTS * _HIT_PAR, fill=0)

    # ---------------------------------------------------------- building

    def route(mut self, method: StringSpan, pattern: StringSpan, h: Handler):
        """A synchronous handler for `method` ("" for any) and `pattern`."""
        self._add(method, pattern, Endpoint.call(h))

    def route[h: AsyncHandler](mut self, method: StringSpan, pattern: StringSpan):
        """An async handler for `method` ("" for any) and `pattern`."""
        self._add(method, pattern, Endpoint.task[h]())

    def get(mut self, pattern: StringSpan, h: Handler):
        self._add("GET", pattern, Endpoint.call(h))

    def get[h: AsyncHandler](mut self, pattern: StringSpan):
        self._add("GET", pattern, Endpoint.task[h]())

    def post(mut self, pattern: StringSpan, h: Handler):
        self._add("POST", pattern, Endpoint.call(h))

    def post[h: AsyncHandler](mut self, pattern: StringSpan):
        self._add("POST", pattern, Endpoint.task[h]())

    def put(mut self, pattern: StringSpan, h: Handler):
        self._add("PUT", pattern, Endpoint.call(h))

    def put[h: AsyncHandler](mut self, pattern: StringSpan):
        self._add("PUT", pattern, Endpoint.task[h]())

    def patch(mut self, pattern: StringSpan, h: Handler):
        self._add("PATCH", pattern, Endpoint.call(h))

    def patch[h: AsyncHandler](mut self, pattern: StringSpan):
        self._add("PATCH", pattern, Endpoint.task[h]())

    def delete(mut self, pattern: StringSpan, h: Handler):
        self._add("DELETE", pattern, Endpoint.call(h))

    def delete[h: AsyncHandler](mut self, pattern: StringSpan):
        self._add("DELETE", pattern, Endpoint.task[h]())

    def fallback(mut self, h: Handler):
        """Requests no route matches (instead of 404)."""
        self._fallback = Endpoint.call(h)
        self._forget_hits()

    def fallback[h: AsyncHandler](mut self):
        self._fallback = Endpoint.task[h]()
        self._forget_hits()

    def method_not_allowed(mut self, h: Handler):
        """Requests for a path that only other methods have (instead of the
        plain 405). `req.param("*allow")` lists those methods."""
        self._not_allowed = h

    def _keep(mut self, s: StringSpan) -> Int:
        """Copy `s` into the arena; its offset."""
        var off = len(self._arena)
        for b in s.as_bytes():
            self._arena.append(b)
        return off

    def _add(mut self, method: StringSpan, pattern: StringSpan, ep: Endpoint):
        self._forget_hits()
        var m = self._keep(method)
        var p = self._keep(pattern)
        var n = pattern.byte_length()
        var first = len(self._segs) // 3
        var count = 0
        var i = 1 if n > 0 and self._arena[p] == byte["/"]() else 0
        while i < n:
            var j = i
            while j < n and self._arena[p + j] != byte["/"]():
                j += 1
            var lead = self._arena[p + i] if j > i else UInt8(0)
            if lead == byte[":"]():
                self._segs.append(_PARAM)
                self._segs.append(p + i + 1)
                self._segs.append(j - i - 1)
            elif lead == byte["*"]():
                self._segs.append(_REST)
                self._segs.append(p + i + 1)
                self._segs.append(j - i - 1)
                count += 1
                break  # the rest of the pattern is ignored
            else:
                self._segs.append(_LIT)
                self._segs.append(p + i)
                self._segs.append(j - i)
            count += 1
            i = j + 1
            if j == n - 1 and j > 0:
                # A pattern ending in "/": its last segment is empty.
                self._segs.append(_LIT)
                self._segs.append(p + n)
                self._segs.append(0)
                count += 1
        self._routes.append(_Route(m, method.byte_length(), p, n, first, count, 0, 0, ep))
        self._update_allow(p, n)

    def route_count(self) -> Int:
        """How many routes there are: the next one's index."""
        return len(self._routes)

    def set_endpoint(mut self, k: Int, ep: Endpoint):
        """What route `k` runs (mojo_http.api's overrides: a route served
        async once an override in it waits)."""
        self._routes[k].endpoint = ep

    def _update_allow(mut self, p: Int, n: Int):
        """Recompute the `Allow` value of every route with this pattern:
        its methods, each once, with HEAD after GET, since a GET route
        answers it (RFC 9110, 10.2.1 and 9.3.2)."""
        var methods = List[String]()
        var base = Int(self._arena.unsafe_ptr())
        for k in range(len(self._routes)):
            var r = self._routes[k]
            if _same(base + r.pattern_off, r.pattern_len, base + p, n) and r.method_len > 0:
                var m = String(_span(base + r.method_off, r.method_len))
                if m not in methods:
                    methods.append(m)
                if m == "GET" and "HEAD" not in methods:
                    methods.append("HEAD")
        var allow = String(", ").join(methods)
        var off = self._keep(allow)
        base = Int(self._arena.unsafe_ptr())
        for k in range(len(self._routes)):
            if _same(base + self._routes[k].pattern_off, self._routes[k].pattern_len, base + p, n):
                self._routes[k].allow_off = off
                self._routes[k].allow_len = allow.byte_length()

    # ---------------------------------------------------------- matching

    def _match(self, k: Int, path: Int, n: Int, req: Request, record: Bool) -> Bool:
        """Whether route `k`'s pattern matches the path; with `record`, also
        add its parameters to `req`."""
        ref r = self._routes[k]
        var base = Int(self._arena.unsafe_ptr())
        var pos = 1 if n > 0 and _byte(path, 0) == byte["/"]() else 0
        if r.seg_count == 0:
            return pos >= n
        for s in range(r.seg_count):
            var kind = self._segs[3 * (r.seg_first + s)]
            var off = self._segs[3 * (r.seg_first + s) + 1]
            var sl = self._segs[3 * (r.seg_first + s) + 2]
            if kind == _REST:
                if record and sl > 0:
                    var rest = min(pos, n)
                    req.add_param(_span(base + off, sl), _span(path + rest, n - rest))
                return True
            if pos > n:
                return False
            var j = pos
            while j < n and _byte(path, j) != byte["/"]():
                j += 1
            if kind == _LIT:
                if not _same(path + pos, j - pos, base + off, sl):
                    return False
            else:
                if j == pos:
                    return False
                if record:
                    req.add_param(_span(base + off, sl), _span(path + pos, j - pos))
            pos = j + 1
        return pos == n + 1

    def _method_ok(self, k: Int, method: Int, mn: Int, head: Bool) -> Bool:
        ref r = self._routes[k]
        if r.method_len == 0:
            return True
        var m = Int(self._arena.unsafe_ptr()) + r.method_off
        if _same(m, r.method_len, method, mn):
            return True
        return head and _same(m, r.method_len, Int("GET".ptr()), 3)

    @no_inline
    def endpoint(mut self, req: Request) -> Endpoint:
        # Not inlined: inlined into a wrapper's `endpoint` (Static's), every field
        # here was copied out and back around it, for each request.
        var path = req.path()
        var p = Int(path.unsafe_ptr())
        var n = path.byte_length()
        var method = req.method()
        var mp = Int(method.unsafe_ptr())
        var mn = method.byte_length()
        var slot = 3 * mn + n
        if mn > 0:
            slot += Int(_byte(mp, 0))
        if n > 0:
            slot += Int(_byte(p, n - 1))
        slot &= _HIT_SLOTS - 1
        var hk = self._hit_k.unsafe_ptr()[unsafe_offset=slot]
        if hk != -2 and self._hit_len.unsafe_ptr()[unsafe_offset=slot] == mn + 1 + n and self._hit_same(slot, mp, mn, p, n):
            self.last_match = hk
            if hk < 0:
                return self._fallback
            var par = self._hit_par.unsafe_ptr().unsafe_offset(slot * _HIT_PAR)
            var count = par[unsafe_offset=0]
            if count < 0:
                _ = self._match(hk, p, n, req, True)
            elif count > 0:
                var base = Int(self._arena.unsafe_ptr())
                for j in range(count):
                    req.add_param(
                        _span(base + par[unsafe_offset=4 * j + 1], par[unsafe_offset=4 * j + 2]),
                        _span(p + par[unsafe_offset=4 * j + 3], par[unsafe_offset=4 * j + 4]),
                    )
            return self._routes[hk].endpoint
        var head = _same(mp, mn, Int("HEAD".ptr()), 4)
        # The path's first segment's length, found once: a route whose
        # pattern starts with a literal of another length can't match, and
        # most are passed over on that alone.
        var first = 1 if n > 0 and _byte(p, 0) == byte["/"]() else 0
        var first_end = first
        while first_end < n and _byte(p, first_end) != byte["/"]():
            first_end += 1
        var first_len = first_end - first
        var other = -1
        for k in range(len(self._routes)):
            ref r = self._routes[k]
            if r.seg_count > 0 and self._segs[3 * r.seg_first] == _LIT and self._segs[3 * r.seg_first + 2] != first_len:
                continue
            if not self._match(k, p, n, req, False):
                continue
            if self._method_ok(k, mp, mn, head):
                _ = self._match(k, p, n, req, True)
                self.last_match = k
                self._remember(slot, mp, mn, p, n, k)
                return self._routes[k].endpoint
            if other < 0:
                other = k
        self.last_match = -1
        if other >= 0:
            var r = self._routes[other]
            req.add_param("*allow", _span(Int(self._arena.unsafe_ptr()) + r.allow_off, r.allow_len))
            return Endpoint.call(self._not_allowed)
        self._remember(slot, mp, mn, p, n, -1)
        return self._fallback

    def _forget_hits(mut self):
        for s in range(_HIT_SLOTS):
            self._hit_k[s] = -2

    @always_inline
    def _hit_same(self, slot: Int, mp: Int, mn: Int, p: Int, n: Int) -> Bool:
        """The slot holds this method and path (its length is theirs and the space's)."""
        var h = Int(self._hit.unsafe_ptr()) + slot * _HIT_MAX
        return (
            _byte(h, mn) == byte[" "]()
            and external_call["memcmp", c_int](h, mp, mn) == 0
            and external_call["memcmp", c_int](h + mn + 1, p, n) == 0
        )

    def _remember(mut self, slot: Int, mp: Int, mn: Int, p: Int, n: Int, k: Int):
        """Slot `slot` := this request's method and path, answered by route `k`
        (-1: the fallback); a long one isn't kept."""
        if mn + 1 + n > _HIT_MAX:
            self._hit_k[slot] = -2
            return
        var h = Int(self._hit.unsafe_ptr()) + slot * _HIT_MAX
        for i in range(mn):
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=h + i)[] = _byte(mp, i)
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=h + mn)[] = byte[" "]()
        for i in range(n):
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=h + mn + 1 + i)[] = _byte(p, i)
        self._hit_len[slot] = mn + 1 + n
        self._hit_k[slot] = k
        self._slot_params(slot, k, p, n)

    def _slot_params(mut self, slot: Int, k: Int, path: Int, n: Int):
        """Slot `slot`'s `_hit_par`: what `_match` records for route `k` and this path
        (which it matched)."""
        var at = slot * _HIT_PAR
        self._hit_par[at] = 0
        if k < 0:
            return
        var first = self._routes[k].seg_first
        var pos = 1 if n > 0 and _byte(path, 0) == byte["/"]() else 0
        for s in range(self._routes[k].seg_count):
            var kind = self._segs[3 * (first + s)]
            var off = self._segs[3 * (first + s) + 1]
            var sl = self._segs[3 * (first + s) + 2]
            var j = pos
            if kind == _REST:
                if sl == 0:
                    return
                pos = min(pos, n)
                j = n
            else:
                while j < n and _byte(path, j) != byte["/"]():
                    j += 1
            if kind != _LIT:
                var count = self._hit_par[at]
                if count == _HIT_PARAMS:
                    self._hit_par[at] = -1
                    return
                self._hit_par[at + 4 * count + 1] = off
                self._hit_par[at + 4 * count + 2] = sl
                self._hit_par[at + 4 * count + 3] = pos
                self._hit_par[at + 4 * count + 4] = j - pos
                self._hit_par[at] = count + 1
            if kind == _REST:
                return
            pos = j + 1


@always_inline
def _span(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
            length=n,
        )
    )
