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
`Allow` field (its methods, HEAD included where GET is), or 501 if the
method is none of HTTP's own and no route takes it anywhere (or goes to the
handler set with `method_not_allowed`, which finds the methods in
`req.param("*allow")`); one that no route matches goes to the fallback
(404 unless set with `fallback`; `OPTIONS *` is answered 204 with the
methods the server takes in general).

Add every route before serving: each worker serves its own copy, so a
route added to the original afterwards reaches no worker.
"""


from std.memory import alloc, dealloc, Layout, ThinAllocation

from .app import App, AsyncHandler, Endpoint
from .parser import byte, load8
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


comptime _METHODS = "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"
"""What `OPTIONS *` is told the server takes in general (RFC 9110 9.3.7)."""


def _not_found(req: Request, res: Response):
    if req.target() == "*" and req.method() == "OPTIONS":
        # `OPTIONS *` asks about the server, not about a resource. (CONNECT
        # may name "*" too, as an authority: that is no question, and a 2xx
        # to a CONNECT would say a tunnel is open.)
        res.status(204)
        res.header("Allow", _METHODS)
        return
    res.status(404)
    res.header("Content-Type", "text/plain")
    res.text("404 Not Found\n")


def _method_not_allowed(req: Request, res: Response):
    if req.param("*unknown") == "1":
        # A method no route takes and the standard doesn't name is one the
        # server doesn't implement, whatever the path (RFC 9110 9.1, 15.6.2).
        res.status(501)
        res.header("Content-Type", "text/plain")
        res.text("501 Not Implemented\n")
        return
    res.status(405)
    res.header("Allow", req.param("*allow"))
    res.header("Content-Type", "text/plain")
    res.text("405 Method Not Allowed\n")


def _standard_method(p: Int, n: Int) -> Bool:
    """One of the methods HTTP itself defines (RFC 9110 9.3, RFC 5789)."""
    return (
        _same(p, n, Int("GET".ptr()), 3)
        or _same(p, n, Int("HEAD".ptr()), 4)
        or _same(p, n, Int("POST".ptr()), 4)
        or _same(p, n, Int("PUT".ptr()), 3)
        or _same(p, n, Int("DELETE".ptr()), 6)
        or _same(p, n, Int("PATCH".ptr()), 5)
        or _same(p, n, Int("OPTIONS".ptr()), 7)
        or _same(p, n, Int("CONNECT".ptr()), 7)
        or _same(p, n, Int("TRACE".ptr()), 5)
    )


@always_inline
def _byte(addr: Int, i: Int) -> UInt8:
    return Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[unsafe_offset=i]


comptime _HIT_MAX = 96
"""The longest method and path `Router` remembers the answer for."""
comptime _HIT_PARAMS = 2
"""How many of a route's parameters a slot keeps the places of."""
comptime _HIT_PAR = 1 + 4 * _HIT_PARAMS
comptime _S_K = 0
"""A slot's Ints in `Router._hits`: the route it matched; the length of its method,
space and path; those bytes (_HIT_MAX of room); then _HIT_PAR for its parameters. In
that order, so a request reads one or two cache lines of it."""
comptime _S_LEN = 1
comptime _S_KEY = 2
comptime _S_PAR = _S_KEY + _HIT_MAX // 8
comptime _SLOT = _S_PAR + _HIT_PAR
comptime _HIT_SLOTS = 8
"""How many answers it remembers (a power of two), each method and path in the one slot
the method's first byte and length and the path's length and last byte choose: GET,
POST, PUT, PATCH and DELETE on one path each have their own."""


@always_inline
def _same_bytes(a: Int, b: Int, n: Int) -> Bool:
    """The `n` bytes at `a` are those at `b`: a word at a time, written here rather
    than called for in the C library (two calls a request, each short)."""
    var i = 0
    while i + 8 <= n:
        if load8(a + i) != load8(b + i):
            return False
        i += 8
    while i < n:
        if _byte(a, i) != _byte(b, i):
            return False
        i += 1
    return True


def _same(a: Int, an: Int, b: Int, bn: Int) -> Bool:
    if an != bn:
        return False
    for i in range(an):
        if _byte(a, i) != _byte(b, i):
            return False
    return True


struct _Tables(Movable):
    """A router's routes and what it remembers of recent requests (`Router._t`)."""

    var arena: List[UInt8]
    """Every string the router keeps: methods, patterns, parameter names,
    `Allow` values. Requests get views of it (parameter names), which stay
    valid because a worker's copy no longer changes once it serves."""
    var routes: List[_Route]
    var segs: List[Int]
    var fallback: Endpoint
    var not_allowed: Handler
    var hits: List[Int]
    """Recent requests and their answers, _SLOT Ints a slot: requests repeat their
    paths, and a repeat skips the scan (the routes don't change once a worker serves).
    A slot holds the route it matched (-1 for the fallback, -2 for nothing remembered),
    how many bytes its method, a space and its path come to, those bytes (up to
    _HIT_MAX), and the parameters the route takes from the path: how many (-1: more
    than it keeps, so the pattern is walked again), then for each its name (offset in
    the arena, length) and its value (offset in the path, length). The same path again
    has the same values in the same places."""

    def __init__(out self):
        self.arena = List[UInt8](capacity=1024)
        self.routes = List[_Route]()
        self.segs = List[Int]()
        self.fallback = Endpoint.call(_not_found)
        self.not_allowed = _method_not_allowed
        self.hits = List[Int](length=_HIT_SLOTS * _SLOT, fill=0)


struct Router(App):
    var _t: Int
    """Its `_Tables`, in memory of their own. Mojo 1.2 hands a struct to
    a method that changes it one field at a time and takes it back the same way:
    with the tables here, `endpoint` was seventeen values each way for every
    request, on both sides of the call (bench/README.md). It is two."""
    var last_match: Int
    """The index of the route `endpoint` last matched, or -1 (for
    mojo_http.api, which keeps per-route data by it)."""

    def __init__(out self):
        var mem = alloc(Layout[_Tables].single())
        mem.unsafe_ptr().unsafe_write(_Tables())
        self._t = Int(mem^.unsafe_leak())
        self.last_match = -1
        self._forget_hits()

    def __init__(out self, *, copy: Self):
        var mem = alloc(Layout[_Tables].single())
        mem.unsafe_ptr().unsafe_write(_Tables())
        self._t = Int(mem^.unsafe_leak())
        self.last_match = copy.last_match
        var from_ = copy._tb()
        var to = self._tb()
        to[].arena = from_[].arena.copy()
        to[].routes = from_[].routes.copy()
        to[].segs = from_[].segs.copy()
        to[].fallback = from_[].fallback
        to[].not_allowed = from_[].not_allowed
        to[].hits = from_[].hits.copy()

    def __deinit__(deinit self):
        var t = self._tb()
        t.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=t).unsafe_with_layout(Layout[_Tables].single()))

    @always_inline
    def _tb(self) -> Pointer[_Tables, MutUntrackedOrigin]:
        return Pointer[_Tables, MutUntrackedOrigin](unsafe_from_address=self._t)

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
        self._tb()[].fallback = Endpoint.call(h)
        self._forget_hits()

    def fallback[h: AsyncHandler](mut self):
        self._tb()[].fallback = Endpoint.task[h]()
        self._forget_hits()

    def method_not_allowed(mut self, h: Handler):
        """Requests for a path that only other methods have (instead of the
        plain 405, or the 501 for a method that isn't a standard one and that
        no route takes). `req.param("*allow")` lists those methods;
        `req.param("*unknown")` is "1" for such a method."""
        self._tb()[].not_allowed = h

    def _keep(mut self, s: StringSpan) -> Int:
        """Copy `s` into the arena; its offset."""
        var off = len(self._tb()[].arena)
        for b in s.as_bytes():
            self._tb()[].arena.append(b)
        return off

    def _add(mut self, method: StringSpan, pattern: StringSpan, ep: Endpoint):
        self._forget_hits()
        var m = self._keep(method)
        var p = self._keep(pattern)
        var n = pattern.byte_length()
        var first = len(self._tb()[].segs) // 3
        var count = 0
        var i = 1 if n > 0 and self._tb()[].arena[p] == byte["/"]() else 0
        while i < n:
            var j = i
            while j < n and self._tb()[].arena[p + j] != byte["/"]():
                j += 1
            var lead = self._tb()[].arena[p + i] if j > i else UInt8(0)
            if lead == byte[":"]():
                self._tb()[].segs.append(_PARAM)
                self._tb()[].segs.append(p + i + 1)
                self._tb()[].segs.append(j - i - 1)
            elif lead == byte["*"]():
                self._tb()[].segs.append(_REST)
                self._tb()[].segs.append(p + i + 1)
                self._tb()[].segs.append(j - i - 1)
                count += 1
                break  # the rest of the pattern is ignored
            else:
                self._tb()[].segs.append(_LIT)
                self._tb()[].segs.append(p + i)
                self._tb()[].segs.append(j - i)
            count += 1
            i = j + 1
            if j == n - 1 and j > 0:
                # A pattern ending in "/": its last segment is empty.
                self._tb()[].segs.append(_LIT)
                self._tb()[].segs.append(p + n)
                self._tb()[].segs.append(0)
                count += 1
        self._tb()[].routes.append(_Route(m, method.byte_length(), p, n, first, count, 0, 0, ep))
        self._update_allow(p, n)

    def route_count(self) -> Int:
        """How many routes there are: the next one's index."""
        return len(self._tb()[].routes)

    def set_endpoint(mut self, k: Int, ep: Endpoint):
        """What route `k` runs (mojo_http.api's overrides: a route served
        async once an override in it waits)."""
        self._tb()[].routes[k].endpoint = ep

    def _update_allow(mut self, p: Int, n: Int):
        """Recompute the `Allow` value of every route with this pattern:
        its methods, each once, with HEAD after GET, since a GET route
        answers it (RFC 9110, 10.2.1 and 9.3.2)."""
        var methods = List[String]()
        var base = Int(self._tb()[].arena.unsafe_ptr())
        for k in range(len(self._tb()[].routes)):
            var r = self._tb()[].routes[k]
            if _same(base + r.pattern_off, r.pattern_len, base + p, n) and r.method_len > 0:
                var m = String(_span(base + r.method_off, r.method_len))
                if m not in methods:
                    methods.append(m)
                if m == "GET" and "HEAD" not in methods:
                    methods.append("HEAD")
        var allow = String(", ").join(methods)
        var off = self._keep(allow)
        base = Int(self._tb()[].arena.unsafe_ptr())
        for k in range(len(self._tb()[].routes)):
            if _same(base + self._tb()[].routes[k].pattern_off, self._tb()[].routes[k].pattern_len, base + p, n):
                self._tb()[].routes[k].allow_off = off
                self._tb()[].routes[k].allow_len = allow.byte_length()

    # ---------------------------------------------------------- matching

    def _match(self, k: Int, path: Int, n: Int, req: Request, record: Bool) -> Bool:
        """Whether route `k`'s pattern matches the path; with `record`, also
        add its parameters to `req`."""
        ref r = self._tb()[].routes[k]
        var base = Int(self._tb()[].arena.unsafe_ptr())
        var pos = 1 if n > 0 and _byte(path, 0) == byte["/"]() else 0
        if r.seg_count == 0:
            return pos >= n
        for s in range(r.seg_count):
            var kind = self._tb()[].segs[3 * (r.seg_first + s)]
            var off = self._tb()[].segs[3 * (r.seg_first + s) + 1]
            var sl = self._tb()[].segs[3 * (r.seg_first + s) + 2]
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
        ref r = self._tb()[].routes[k]
        if r.method_len == 0:
            return True
        var m = Int(self._tb()[].arena.unsafe_ptr()) + r.method_off
        if _same(m, r.method_len, method, mn):
            return True
        return head and _same(m, r.method_len, Int("GET".ptr()), 3)

    @no_inline
    def endpoint(mut self, req: Request) -> Endpoint:
        # Not inlined: inlined into a wrapper's `endpoint` (Static's), every field
        # of the wrapper was copied out and back around it, for each request.
        var path = req.path()
        var p = Int(path.unsafe_ptr())
        var n = path.byte_length()
        var method = req.method()
        var mp = Int(method.unsafe_ptr())
        var mn = method.byte_length()
        if n == 1 and _byte(p, 0) == byte["*"]():
            # `OPTIONS *` names no path: a pattern such as "/:name" is not
            # asked about it. The fallback answers.
            self.last_match = -1
            return self._tb()[].fallback
        var slot = 3 * mn + n
        if mn > 0:
            slot += Int(_byte(mp, 0))
        if n > 0:
            slot += Int(_byte(p, n - 1))
        slot &= _HIT_SLOTS - 1
        var hs = self._tb()[].hits.unsafe_ptr().unsafe_offset(slot * _SLOT)
        var hk = hs[unsafe_offset=_S_K]
        if hk != -2 and hs[unsafe_offset=_S_LEN] == mn + 1 + n and self._hit_same(slot, mp, mn, p, n):
            self.last_match = hk
            if hk < 0:
                return self._tb()[].fallback
            var par = hs.unsafe_offset(_S_PAR)
            var count = par[unsafe_offset=0]
            if count < 0:
                _ = self._match(hk, p, n, req, True)
            elif count > 0:
                var base = Int(self._tb()[].arena.unsafe_ptr())
                for j in range(count):
                    req.add_param(
                        _span(base + par[unsafe_offset=4 * j + 1], par[unsafe_offset=4 * j + 2]),
                        _span(p + par[unsafe_offset=4 * j + 3], par[unsafe_offset=4 * j + 4]),
                    )
            return self._tb()[].routes[hk].endpoint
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
        for k in range(len(self._tb()[].routes)):
            ref r = self._tb()[].routes[k]
            if r.seg_count > 0 and self._tb()[].segs[3 * r.seg_first] == _LIT and self._tb()[].segs[3 * r.seg_first + 2] != first_len:
                continue
            if not self._match(k, p, n, req, False):
                continue
            if self._method_ok(k, mp, mn, head):
                _ = self._match(k, p, n, req, True)
                self.last_match = k
                self._remember(slot, mp, mn, p, n, k)
                return self._tb()[].routes[k].endpoint
            if other < 0:
                other = k
        self.last_match = -1
        if other >= 0:
            var r = self._tb()[].routes[other]
            req.add_param("*allow", _span(Int(self._tb()[].arena.unsafe_ptr()) + r.allow_off, r.allow_len))
            if not _standard_method(mp, mn) and not self._takes(mp, mn):
                req.add_param("*unknown", "1")
            return Endpoint.call(self._tb()[].not_allowed)
        self._remember(slot, mp, mn, p, n, -1)
        return self._tb()[].fallback

    def _takes(self, mp: Int, mn: Int) -> Bool:
        """Whether any route is for this method by name (a method of the
        application's own, such as PURGE, is then one it implements)."""
        var base = Int(self._tb()[].arena.unsafe_ptr())
        for k in range(len(self._tb()[].routes)):
            ref r = self._tb()[].routes[k]
            if r.method_len > 0 and _same(base + r.method_off, r.method_len, mp, mn):
                return True
        return False

    def _forget_hits(mut self):
        for s in range(_HIT_SLOTS):
            self._tb()[].hits[s * _SLOT + _S_K] = -2

    @always_inline
    def _hit_same(self, slot: Int, mp: Int, mn: Int, p: Int, n: Int) -> Bool:
        """The slot holds this method and path (its length is theirs and the space's)."""
        var h = Int(self._tb()[].hits.unsafe_ptr()) + 8 * (slot * _SLOT + _S_KEY)
        if p == mp + mn + 1:
            # As they stand in an HTTP/1.1 request line: one run of bytes.
            return _byte(mp, mn) == byte[" "]() and _same_bytes(h, mp, mn + 1 + n)
        return _byte(h, mn) == byte[" "]() and _same_bytes(h, mp, mn) and _same_bytes(h + mn + 1, p, n)

    def _remember(mut self, slot: Int, mp: Int, mn: Int, p: Int, n: Int, k: Int):
        """Slot `slot` := this request's method and path, answered by route `k`
        (-1: the fallback); a long one isn't kept."""
        if mn + 1 + n > _HIT_MAX:
            self._tb()[].hits[slot * _SLOT + _S_K] = -2
            return
        var h = Int(self._tb()[].hits.unsafe_ptr()) + 8 * (slot * _SLOT + _S_KEY)
        for i in range(mn):
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=h + i)[] = _byte(mp, i)
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=h + mn)[] = byte[" "]()
        for i in range(n):
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=h + mn + 1 + i)[] = _byte(p, i)
        self._tb()[].hits[slot * _SLOT + _S_LEN] = mn + 1 + n
        self._tb()[].hits[slot * _SLOT + _S_K] = k
        self._slot_params(slot, k, p, n)

    def _slot_params(mut self, slot: Int, k: Int, path: Int, n: Int):
        """Slot `slot`'s parameters: what `_match` records for route `k` and this path
        (which it matched)."""
        var at = slot * _SLOT + _S_PAR
        self._tb()[].hits[at] = 0
        if k < 0:
            return
        var first = self._tb()[].routes[k].seg_first
        var pos = 1 if n > 0 and _byte(path, 0) == byte["/"]() else 0
        for s in range(self._tb()[].routes[k].seg_count):
            var kind = self._tb()[].segs[3 * (first + s)]
            var off = self._tb()[].segs[3 * (first + s) + 1]
            var sl = self._tb()[].segs[3 * (first + s) + 2]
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
                var count = self._tb()[].hits[at]
                if count == _HIT_PARAMS:
                    self._tb()[].hits[at] = -1
                    return
                self._tb()[].hits[at + 4 * count + 1] = off
                self._tb()[].hits[at + 4 * count + 2] = sl
                self._tb()[].hits[at + 4 * count + 3] = pos
                self._tb()[].hits[at + 4 * count + 4] = j - pos
                self._tb()[].hits[at] = count + 1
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
