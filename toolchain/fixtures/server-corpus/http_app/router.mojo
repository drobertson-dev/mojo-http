"""Insertion-ordered portable routing; each worker owns its route strings."""
from std.collections import List
from .core import App, Handler, AsyncHandler, Request, Response, Endpoint


def _not_found(req: Request, res: Response):
    res.status(404)
    res.text("404 Not Found\n")


def _method_not_allowed(req: Request, res: Response):
    res.status(405)
    res.header("Allow", req.param("*allow"))
    res.text("405 Method Not Allowed\n")


struct Route(ImplicitlyCopyable):
    var method: String
    var pattern: String
    var endpoint: Endpoint
    var literal: Bool

    def __init__(
        out self, method: StringSpan, pattern: StringSpan, endpoint: Endpoint
    ):
        self.method = String(method)
        self.pattern = String(pattern)
        self.endpoint = endpoint
        self.literal = not (
            pattern.startswith(":") or pattern.startswith("*")
            or "/:" in pattern or "/*" in pattern
        )


def route_matches(
    pattern: StringSpan, path: StringSpan, req: Request, record: Bool
) -> Bool:
    # Scan borrowed segments in place. Empty and trailing segments retain
    # split("/") semantics; only recorded parameter values become owned.
    var pattern_at = 0
    var path_at = 0
    var pattern_size = pattern.byte_length()
    var path_size = path.byte_length()
    while True:
        var pattern_end = pattern.find("/", pattern_at).or_else(-1)
        if pattern_end < 0:
            pattern_end = pattern_size
        var part = pattern[byte = pattern_at : pattern_end]
        if part.startswith("*"):
            if pattern_end != pattern_size:
                return False
            if record:
                req.add_param(part[byte=1:], path[byte = min(path_at, path_size) :])
            return True
        if path_at > path_size:
            return False
        var path_end = path.find("/", path_at).or_else(-1)
        if path_end < 0:
            path_end = path_size
        var value = path[byte = path_at : path_end]
        if part.startswith(":"):
            if value.byte_length() == 0:
                return False
            if record:
                req.add_param(part[byte=1:], value)
        elif part != value:
            return False
        if pattern_end == pattern_size:
            return path_end == path_size
        pattern_at = pattern_end + 1
        path_at = path_end + 1


struct Router(App):
    var _routes: List[Route]
    var _method_fallback: Endpoint
    var _fallback: Endpoint

    def __init__(out self):
        self._routes = List[Route]()
        self._fallback = Endpoint.call(_not_found)
        self._method_fallback = Endpoint.call(_method_not_allowed)

    def route(mut self, method: StringSpan, pattern: StringSpan, h: Handler):
        self._routes.append(
            Route(method, pattern, Endpoint.call(h))
        )

    def route[
        h: AsyncHandler
    ](mut self, method: StringSpan, pattern: StringSpan):
        self._routes.append(
            Route(method, pattern, Endpoint.task[h]())
        )

    def get(mut self, pattern: StringSpan, h: Handler):
        self.route("GET", pattern, h)

    def get[h: AsyncHandler](mut self, pattern: StringSpan):
        self.route[h]("GET", pattern)

    def post(mut self, pattern: StringSpan, h: Handler):
        self.route("POST", pattern, h)

    def post[h: AsyncHandler](mut self, pattern: StringSpan):
        self.route[h]("POST", pattern)

    def put(mut self, pattern: StringSpan, h: Handler):
        self.route("PUT", pattern, h)

    def put[h: AsyncHandler](mut self, pattern: StringSpan):
        self.route[h]("PUT", pattern)

    def patch(mut self, pattern: StringSpan, h: Handler):
        self.route("PATCH", pattern, h)

    def patch[h: AsyncHandler](mut self, pattern: StringSpan):
        self.route[h]("PATCH", pattern)

    def delete(mut self, pattern: StringSpan, h: Handler):
        self.route("DELETE", pattern, h)

    def delete[h: AsyncHandler](mut self, pattern: StringSpan):
        self.route[h]("DELETE", pattern)

    def fallback(mut self, h: Handler):
        self._fallback = Endpoint.call(h)

    def fallback[h: AsyncHandler](mut self):
        self._fallback = Endpoint.task[h]()

    def method_not_allowed(mut self, h: Handler):
        self._method_fallback = Endpoint.call(h)

    def _select(mut self, req: Request) -> Tuple[Endpoint, Int]:
        var path = req.path()
        var method = req.method()
        var allow = String()
        for index in range(len(self._routes)):
            ref route = self._routes[index]
            if route.literal:
                if route.pattern != path:
                    continue
            elif not route_matches(route.pattern, path, req, False):
                continue
            if (
                route.method.byte_length() == 0
                or route.method == method
                or (method == "HEAD" and route.method == "GET")
            ):
                if not route.literal:
                    _ = route_matches(route.pattern, path, req, True)
                return (route.endpoint, index)
            if allow.byte_length():
                allow += ", "
            allow += route.method
            if route.method == "GET":
                allow += ", HEAD"
        if allow.byte_length():
            req.add_param("*allow", allow)
            return (self._method_fallback, -1)
        return (self._fallback, -1)

    def endpoint(mut self, req: Request) -> Endpoint:
        return self._select(req)[0]
