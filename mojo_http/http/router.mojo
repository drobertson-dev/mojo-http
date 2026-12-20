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
from .buffer import bytes_equal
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
    var literal: Int
    """Where the path begins in the arena, past the leading slash.
    -1 for patterns that take parameters."""
    var following: Int
    """The next pattern in the same bucket, or -1."""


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


comptime _WILDCARD = 256
"""Bucket for patterns beginning with a parameter or a rest segment."""


@always_inline
def _bucket(p: Int, n: Int) -> Int:
    """A first literal segment chooses a bucket by its first two bytes.
    A single byte stands alone even when a slash follows it."""
    if n == 0 or _byte(p, 0) == UInt8(ord("/")):
        return 0
    var h = Int(_byte(p, 0))
    if n > 1 and _byte(p, 1) != UInt8(ord("/")):
        h = (h * 31 + Int(_byte(p, 1))) & 255
    return h


@always_inline
def _same(a: Int, an: Int, b: Int, bn: Int) -> Bool:
    return an == bn and bytes_equal(a, b, an)


struct _Tables(Movable):
    """A router's routes, indexed when they are registered."""

    var arena: List[UInt8]
    """Every string the router keeps: methods, patterns, parameter names,
    `Allow` values. Requests get views of it (parameter names), which stay
    valid because a worker's copy no longer changes once it serves."""
    var routes: List[_Route]
    var segs: List[Int]
    var fallback: Endpoint
    var not_allowed: Handler
    var first: List[Int]
    """The first route in each bucket. Each chain is in registration
    order, as is the merge of the two chains a path can match."""

    def __init__(out self):
        self.arena = List[UInt8](capacity=1024)
        self.routes = List[_Route]()
        self.segs = List[Int]()
        self.fallback = Endpoint.call(_not_found)
        self.not_allowed = _method_not_allowed
        self.first = List[Int](length=_WILDCARD + 1, fill=-1)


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
        to[].first = from_[].first.copy()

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

    def fallback[h: AsyncHandler](mut self):
        self._tb()[].fallback = Endpoint.task[h]()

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
        var m = self._keep(method)
        var p = self._keep(pattern)
        var n = pattern.byte_length()
        var first = len(self._tb()[].segs) // 3
        var count = 0
        var i = 1 if n > 0 and self._tb()[].arena[p] == UInt8(ord("/")) else 0
        var literal = p + i
        var bucket = _bucket(Int(self._tb()[].arena.unsafe_ptr()) + literal, n - i)
        while i < n:
            var j = i
            while j < n and self._tb()[].arena[p + j] != UInt8(ord("/")):
                j += 1
            var lead = self._tb()[].arena[p + i] if j > i else UInt8(0)
            if lead == UInt8(ord(":")) or lead == UInt8(ord("*")):
                literal = -1
                if count == 0:
                    bucket = _WILDCARD
            if lead == UInt8(ord(":")):
                self._tb()[].segs.append(_PARAM)
                self._tb()[].segs.append(p + i + 1)
                self._tb()[].segs.append(j - i - 1)
                count += 1
            elif lead == UInt8(ord("*")):
                self._tb()[].segs.append(_REST)
                self._tb()[].segs.append(p + i + 1)
                self._tb()[].segs.append(j - i - 1)
                count += 1
                break  # the rest of the pattern is ignored
            elif count > 0 and self._tb()[].segs[3 * (first + count - 1)] == _LIT:
                # Adjacent literals, including their intervening slash,
                # form one contiguous run in the pattern and in the path.
                var k = 3 * (first + count - 1)
                self._tb()[].segs[k + 2] = p + j - self._tb()[].segs[k + 1]
            else:
                self._tb()[].segs.append(_LIT)
                self._tb()[].segs.append(p + i)
                self._tb()[].segs.append(j - i)
                count += 1
            i = j + 1
            if j == n - 1 and j > 0:
                var last = 3 * (first + count - 1)
                if self._tb()[].segs[last] == _LIT:
                    self._tb()[].segs[last + 2] += 1
                else:
                    self._tb()[].segs.append(_LIT)
                    self._tb()[].segs.append(p + n)
                    self._tb()[].segs.append(0)
                    count += 1
        var t = self._tb()
        var index = len(t[].routes)
        var tail = t[].first[bucket]
        if tail < 0:
            t[].first[bucket] = index
        else:
            while t[].routes[tail].following >= 0:
                tail = t[].routes[tail].following
            t[].routes[tail].following = index
        t[].routes.append(_Route(m, method.byte_length(), p, n, first, count, 0, 0, ep, literal, -1))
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
        var pos = 0
        if r.seg_count == 0:
            return pos >= n
        var seg = self._tb()[].segs.unsafe_ptr().unsafe_offset(3 * r.seg_first)
        for s in range(r.seg_count):
            var kind = seg[unsafe_offset=3 * s]
            var off = seg[unsafe_offset=3 * s + 1]
            var sl = seg[unsafe_offset=3 * s + 2]
            if kind == _REST:
                if record and sl > 0:
                    var rest = min(pos, n)
                    req.add_param(_span(base + off, sl), _span(path + rest, n - rest))
                return True
            if pos > n:
                return False
            if kind == _LIT:
                # The segment's length and boundary are known.
                if sl > n - pos or (pos + sl < n and _byte(path, pos + sl) != UInt8(ord("/"))):
                    return False
                if not bytes_equal(path + pos, base + off, sl):
                    return False
                pos += sl + 1
                continue
            var j = pos
            while j < n and _byte(path, j) != UInt8(ord("/")):
                j += 1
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
        if n == 1 and _byte(p, 0) == UInt8(ord("*")):
            # `OPTIONS *` names no path: a pattern such as "/:name" is not
            # asked about it. The fallback answers.
            self.last_match = -1
            return self._tb()[].fallback
        var t = self._tb()
        var base = Int(t[].arena.unsafe_ptr())
        var start = 1 if n > 0 and _byte(p, 0) == UInt8(ord("/")) else 0
        var fixed = t[].first[_bucket(p + start, n - start)]
        var wild = t[].first[_WILDCARD]
        var head = _same(mp, mn, Int("HEAD".ptr()), 4)
        var other = -1
        while fixed >= 0 or wild >= 0:
            var k: Int
            # Each chain ends at -1, which sorts after every index as an unsigned value.
            if UInt64(fixed) < UInt64(wild):
                k = fixed
                fixed = t[].routes[k].following
            else:
                k = wild
                wild = t[].routes[k].following
            ref r = t[].routes[k]
            if r.literal >= 0:
                if not _same(base + r.literal, r.pattern_off + r.pattern_len - r.literal, p + start, n - start):
                    continue
            var take = self._method_ok(k, mp, mn, head)
            if r.literal < 0:
                var mark = req._param_mark() if take else 0
                if not self._match(k, p + start, n - start, req, take):
                    if take:
                        req._undo_params(mark)
                    continue
            if take:
                self.last_match = k
                return r.endpoint
            if other < 0:
                other = k
        self.last_match = -1
        if other >= 0:
            var r = self._tb()[].routes[other]
            req.add_param("*allow", _span(Int(self._tb()[].arena.unsafe_ptr()) + r.allow_off, r.allow_len))
            if not _standard_method(mp, mn) and not self._takes(mp, mn):
                req.add_param("*unknown", "1")
            return Endpoint.call(self._tb()[].not_allowed)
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


@always_inline
def _span(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
            length=n,
        )
    )
