"""Cross-origin resource sharing: `Cors`, with the arguments and the
answers of Starlette's CORSMiddleware (FastAPI's; compared with Starlette
1.10 by `pixi run api-check`, the cors and corsany suites).

    api.add_middleware(Cors(allow_origins=["https://app.example"], allow_credentials=True))

- **A preflight** (OPTIONS with an Origin and Access-Control-Request-Method)
  is answered here: 200 "OK" with the Access-Control-Allow fields, or 400
  "Disallowed CORS origin, method, headers" naming what was refused. The
  handler does not run.
- **Any other request** runs as usual. With an Origin, its response gets
  Access-Control-Allow-Origin if the origin is allowed: `*` when every
  origin is and credentials are not, else the origin itself; and
  Access-Control-Allow-Credentials and Access-Control-Expose-Headers as
  configured. A response sent in pieces gets them too.
- **Every response gets `Vary: Origin`,** with an Origin or without: what
  is answered depends on it.
- `"*"` in `allow_origins`, `allow_methods` or `allow_headers` allows all
  (all methods: DELETE, GET, HEAD, OPTIONS, PATCH, POST, PUT, QUERY).
  Accept, Accept-Language, Content-Language and Content-Type are always
  allowed request fields.
- `allow_private_network` answers a preflight's
  Access-Control-Request-Private-Network with leave; without it such a
  preflight is refused.
- Not here: `allow_origin_regex`.

Add it before the middleware whose answers browsers should be able to
read (an authentication check's 401, say): the first one added is the
outermost.
"""

from mojo_http.http import Middleware, Request, Response

comptime _PREFLIGHT_VARY = "Origin, Access-Control-Request-Method, Access-Control-Request-Headers, Access-Control-Request-Private-Network"


def _sorted(var items: List[String]) -> List[String]:
    """By bytes, as Python sorts strings; each once."""
    var out = List[String]()
    for item in items:
        var at = 0
        var known = False
        while at < len(out):
            if out[at] == item:
                known = True
                break
            if _less(item, out[at]):
                break
            at += 1
        if not known:
            out.insert(at, item.copy())
    return out^


def _less(a: String, b: String) -> Bool:
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _joined(items: List[String]) -> String:
    var out = String()
    for item in items:
        if out.byte_length() > 0:
            out += ", "
        out += item
    return out^


struct Cors(Copyable, Middleware):
    """See the module docs."""

    var _origins: List[String]
    var _all_origins: Bool
    var _methods: List[String]
    var _allow_methods: String
    """Access-Control-Allow-Methods' value."""
    var _headers: List[String]
    """The request fields allowed, in lower case."""
    var _all_headers: Bool
    var _allow_headers: String
    """Access-Control-Allow-Headers' value when not every field is allowed."""
    var _credentials: Bool
    var _private_network: Bool
    var _expose: String
    var _max_age: String

    def __init__(
        out self,
        *,
        allow_origins: List[String] = List[String](),
        allow_methods: List[String] = ["GET"],
        allow_headers: List[String] = List[String](),
        allow_credentials: Bool = False,
        allow_private_network: Bool = False,
        expose_headers: List[String] = List[String](),
        max_age: Int = 600,
    ):
        self._origins = allow_origins.copy()
        self._all_origins = "*" in allow_origins
        if "*" in allow_methods:
            self._methods = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT", "QUERY"]
        else:
            self._methods = allow_methods.copy()
        self._allow_methods = _joined(self._methods)
        self._all_headers = "*" in allow_headers
        var fields: List[String] = ["Accept", "Accept-Language", "Content-Language", "Content-Type"]
        for h in allow_headers:
            fields.append(h.copy())
        var ordered = _sorted(fields^)
        self._allow_headers = _joined(ordered)
        self._headers = List[String]()
        for h in ordered:
            self._headers.append(h.lower())
        self._credentials = allow_credentials
        self._private_network = allow_private_network
        self._expose = _joined(expose_headers)
        self._max_age = String(max_age)

    def _allowed(self, origin: StringSpan) -> Bool:
        if self._all_origins:
            return True
        for o in self._origins:
            if origin == StringSpan(o):
                return True
        return False

    def before(mut self, req: Request, res: Response) -> Bool:
        var origin = req.header("origin")
        if not req.has_header("origin") or not (req.method() == "OPTIONS") or not req.has_header("access-control-request-method"):
            return True
        # A preflight: answered here.
        var explicit = not self._all_origins or self._credentials
        res.header("Vary", _PREFLIGHT_VARY)
        if not explicit:
            res.header("Access-Control-Allow-Origin", "*")
        res.header("Access-Control-Allow-Methods", self._allow_methods)
        res.header("Access-Control-Max-Age", self._max_age)
        var asked = req.header("access-control-request-headers")
        var asked_any = req.has_header("access-control-request-headers")
        if self._all_headers and asked_any:
            res.header("Access-Control-Allow-Headers", asked)  # every field is allowed: those asked for
        elif not self._all_headers:
            res.header("Access-Control-Allow-Headers", self._allow_headers)
        if self._credentials:
            res.header("Access-Control-Allow-Credentials", "true")
        var failures = String()
        if self._allowed(origin):
            if explicit:
                res.header("Access-Control-Allow-Origin", origin)
        else:
            failures = "origin"
        var method = req.header("access-control-request-method")
        var method_ok = False
        for m in self._methods:
            if method == StringSpan(m):
                method_ok = True
                break
        if not method_ok:
            failures += ", method" if failures.byte_length() > 0 else "method"
        if not self._all_headers and asked_any:
            for part in String(asked).split(","):
                var field = String(String(part).lower().strip())
                if field not in self._headers:
                    failures += ", headers" if failures.byte_length() > 0 else "headers"
                    break
        if req.has_header("access-control-request-private-network"):
            if self._private_network:
                res.header("Access-Control-Allow-Private-Network", "true")
            else:
                failures += ", private-network" if failures.byte_length() > 0 else "private-network"
        res.header("Content-Type", "text/plain; charset=utf-8")
        if failures.byte_length() > 0:
            res.status(400)
            res.text(String("Disallowed CORS ", failures))
        else:
            res.text("OK")
        return False

    def on_head(mut self, req: Request, res: Response):
        if req.has_header("origin"):
            var origin = req.header("origin")
            if self._all_origins and not self._credentials:
                res.header("Access-Control-Allow-Origin", "*")
            elif self._allowed(origin):
                # A list of origins, or credentials: the origin itself.
                res.header("Access-Control-Allow-Origin", origin)
            if self._credentials:
                res.header("Access-Control-Allow-Credentials", "true")
            if self._expose.byte_length() > 0:
                res.header("Access-Control-Expose-Headers", self._expose)
        res.header("Vary", "Origin")
