"""Serve the generated docs and the playground on one Mojo HTTP worker.

    pixi run mojo build -I . examples/docs_playground.mojo -o build/docs_playground
    ./build/docs_playground site/.output/public 8080

Only the compiled handlers below run. The browser supplies no source code.
"""

from std.collections import Dict
from std.os import getenv
from std.os.path import isfile
from std.sys import argv

from mojo_http.api import Map, to_json
from mojo_http.http import Request, Response, Router, Static, serve
from mojo_http.platform.clock import monotonic_ns


def timing(req: Request, res: Response, start: Int):
    # The executor clock is cached per turn. Sample the system clock
    # directly to measure work within one turn, before sending headers.
    var ns = monotonic_ns() - start
    var protocol = "HTTP/1.1" if req.version_minor() == 1 else "HTTP/1.0"
    if req.is_http3():
        protocol = "HTTP/3"
    elif req.is_http2():
        protocol = "HTTP/2"
    res.header("X-Mojo-Protocol", protocol)
    res.header("Server-Timing", String("prepare;dur=", Float64(ns) / 1_000_000))
    res.header("Cache-Control", "no-store, no-transform")


def hello(req: Request, res: Response):
    var start = monotonic_ns()
    var name = req.param("name")
    res.header("Content-Type", "text/plain")
    res.text(String("Hello, ", name, "!"))
    timing(req, res, start)


@fieldwise_init
struct Board(Copyable):
    var scores: Map[Int]


def scores(req: Request, res: Response):
    var start = monotonic_ns()
    var points: Dict[String, Int] = {"Ada": 42}
    points["Lin"] = 17
    res.header("Content-Type", "application/json")
    res.text(to_json(Board(points^)))
    timing(req, res, start)


async def ticks(req: Request, res: Response) -> Int:
    var start = monotonic_ns()
    res.header("Content-Type", "text/plain")
    res.header("X-Accel-Buffering", "no")
    timing(req, res, start)
    for i in range(5):
        if i > 0:
            var wait = await req.context().sleep_ms(200)
            if not wait.ok():
                return 1
        if await res.send(String("tick ", i, "\n")) != 0:
            return 1
    return 0


def main() raises:
    var args = argv()
    if len(args) < 2 or len(args) > 3:
        raise Error("usage: docs_playground PUBLIC_DIR [PORT]")
    var root = String(args[1])
    if not isfile(root + "/index.html"):
        raise Error(String("Expected generated docs in ", root))
    var port = Int(args[2]) if len(args) == 3 else 8080
    var host = getenv("PREVIEW_HOST")
    var routes = Router()
    routes.get("/_demo/hello/:name", hello)
    routes.get("/_demo/scores", scores)
    routes.get[ticks]("/_demo/ticks")
    serve(Static(routes^, root), host if host else "127.0.0.1", port, workers=1)
