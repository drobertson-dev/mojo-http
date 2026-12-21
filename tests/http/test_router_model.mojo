# The router against a plain matcher, on random routes and paths: the route that is
# chosen, what its parameters hold, 404, and 405 with the methods allowed. The router
# finds candidates through an index, compares literal runs whole and records parameters
# as it goes; the matcher here splits both sides at `/` and tries every route in turn.
#
# Few different segments, so that patterns share prefixes, are given twice with other
# methods, and fail late, after a parameter has been taken.

from std.testing import assert_equal, TestSuite

from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns

comptime ROUTES = 12
comptime ROUNDS = 150
comptime PATHS = 60


struct _Random:
    var x: UInt64

    def __init__(out self, seed: UInt64):
        self.x = seed

    def below(mut self, n: Int) -> Int:
        self.x = self.x * 6364136223846793005 + 1442695040888963407
        return Int((self.x >> 33) % UInt64(n))


def _nth[k: Int](req: Request, res: Response):
    res.text(String(k, " a=", req.param("a"), " b=", req.param("b"), " c=", req.param("c"), " rest=", req.param("rest"), "."))


def _none(req: Request, res: Response):
    res.text("none.")


def _others(req: Request, res: Response):
    res.text(String("not allowed: ", req.param("*allow"), "."))


def _pattern(mut r: _Random) -> String:
    """`/` and up to five segments: a literal, an empty one, a parameter or, last, a rest."""
    var s = String()
    var names: List[String] = ["a", "b", "c"]
    var used = 0
    for _ in range(r.below(6)):
        s += "/"
        var what = r.below(10)
        if what < 5:
            s += ["x", "y", "xy", "x", "y"][what]
        elif what < 8 and used < 3:
            s += ":" + names[used]
            used += 1
        elif what == 8:
            s += "*rest"
            return s
    return s if s.byte_length() > 0 else String("/")


def _path(mut r: _Random) -> String:
    var s = String()
    for _ in range(r.below(7)):
        s += "/"
        var what = r.below(9)
        if what < 8:
            s += ["x", "y", "xy", "x", "y", "z", "yx", "x"][what]
    return s if s.byte_length() > 0 else String("/")


def _segments(s: String) -> List[String]:
    var out = List[String]()
    for part in String(s[byte=1:]).split("/"):
        out.append(String(part))
    return out^


def _matches(pattern: String, path: String, mut values: List[String]) -> Bool:
    """`values` gets a, b, c and rest."""
    values = List[String](length=4, fill="")
    if pattern == "/":
        return path == "/"
    var want = _segments(pattern)
    var have = _segments(path)
    for i in range(len(want)):
        if want[i].startswith("*"):
            for k in range(i, len(have)):
                values[3] += ("/" if k > i else "") + have[k]
            return True
        if i >= len(have):
            return False
        if want[i].startswith(":"):
            if have[i] == "":
                return False
            values[0 if want[i] == ":a" else (1 if want[i] == ":b" else 2)] = have[i]
        elif want[i] != have[i]:
            return False
    return len(want) == len(have)


def _expected(patterns: List[String], methods: List[String], method: String, path: String) -> String:
    var values = List[String]()
    var other = -1
    for k in range(len(patterns)):
        if not _matches(patterns[k], path, values):
            continue
        if methods[k] == method:
            return String(k, " a=", values[0], " b=", values[1], " c=", values[2], " rest=", values[3], ".")
        if other < 0:
            other = k
    if other < 0:
        return "none."
    var allowed = List[String]()
    for k in range(len(patterns)):
        if patterns[k] == patterns[other]:
            if methods[k] not in allowed:
                allowed.append(methods[k])
            if methods[k] == "GET" and "HEAD" not in allowed:
                allowed.append("HEAD")
    return String("not allowed: ", String(", ").join(allowed), ".")


__async def _exchange(port: Int, addr: Int, n: Int) -> String:
    """Everything the server sends for the `n` bytes at `addr`, to the end."""
    var c = __await connect("127.0.0.1", port, attempts=20)
    if not c.ok():
        return "no connection"
    _ = __await c.stream.write_all(addr, n)
    var got = String()
    var buf = List[UInt8](length=16384, fill=0)
    var until = now_ns() + 10_000_000_000
    while True:
        var r = __await c.stream.read_until(Int(buf.unsafe_ptr()), 16384, until)
        if not r.ok() or r.n == 0:
            break
        got += String(StringSpan(unsafe_from_utf8=Span(buf)[0 : r.n]))
    c.stream.close()
    return got


def _add_all[k: Int = 0](mut router: Router, patterns: List[String], methods: List[String]):
    comptime if k < ROUTES:
        if k < len(patterns):
            router.route(methods[k], patterns[k], _nth[k])
        _add_all[k + 1](router, patterns, methods)


def test_random_routes_and_paths() raises:
    var r = _Random(20261221)
    var verbs: List[String] = ["GET", "POST", "PUT"]
    var rt = Runtime()
    for _ in range(ROUNDS):
        var patterns = List[String]()
        var methods = List[String]()
        for _ in range(1 + r.below(ROUTES)):
            # One in four has the pattern of an earlier route.
            if len(patterns) > 0 and r.below(4) == 0:
                patterns.append(patterns[r.below(len(patterns))].copy())
            else:
                patterns.append(_pattern(r))
            methods.append(verbs[r.below(3)].copy())
        var router = Router()
        _add_all(router, patterns, methods)
        router.fallback(_none)
        router.method_not_allowed(_others)
        var server = HttpServer.start(router^, "127.0.0.1", 0, workers=1)
        var asked = List[String]()
        var want = List[String]()
        var text = String()
        for i in range(PATHS):
            var method = verbs[r.below(3)].copy()
            var path = _path(r)
            text += String(method, " ", path, " HTTP/1.1\r\nHost: t\r\nContent-Length: 0\r\n")
            text += "Connection: close\r\n\r\n" if i == PATHS - 1 else "\r\n"
            want.append(_expected(patterns, methods, method, path))
            asked.append(String(method, " ", path))
        var got = rt.block_on(_exchange(server.port(), Int(text.unsafe_ptr()), text.byte_length()))
        _ = text
        server.stop()
        _ = server.join()
        var at = 0
        for i in range(PATHS):
            at = got.find("\r\n\r\n", at).or_else(-1)
            if at < 0:
                raise Error("an answer is missing for ", asked[i])
            var end = got.find(".", at).or_else(got.byte_length())
            var answer = String(got[byte = at + 4 : end + 1])
            if answer != want[i]:
                var routes = String()
                for k in range(len(patterns)):
                    routes += String("\n  ", k, " ", methods[k], " ", patterns[k])
                raise Error(asked[i], ": got '", answer, "', not '", want[i], "', from", routes)
            at = end


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
