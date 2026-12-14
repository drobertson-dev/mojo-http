"""One HTTPS origin for the docs protocol comparison. See site/README.md."""

from std.os import getenv
from std.os.path import isfile
from std.sys import argv

from mojo_http.http import (
    Middleware,
    Request,
    Response,
    Router,
    ServerConfig,
    Static,
    WithMiddleware,
    serve_tls,
)


struct TileHeaders(Copyable, Middleware):
    def __init__(out self):
        pass

    def before(mut self, req: Request, res: Response) -> Bool:
        return True

    def on_head(mut self, req: Request, res: Response):
        # The browser checks both ends of the connection for every tile.
        var proto = "http/1.1" if req.version_minor() == 1 else "http/1.0"
        if req.is_http3():
            proto = "h3"
        elif req.is_http2():
            proto = "h2"
        res.header("X-Mojo-Protocol", proto)
        res.header("Access-Control-Allow-Origin", "*")
        res.header("Access-Control-Expose-Headers", "X-Mojo-Protocol")
        res.header("Timing-Allow-Origin", "*")


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    if len(args) != 6:
        raise Error("usage: docs_race h1|h2|h3 PORT TILE_DIR CERT.pem KEY.pem")
    var mode = String(args[1])
    if mode != "h1" and mode != "h2" and mode != "h3":
        raise Error("expected h1, h2 or h3")
    var root = String(args[3])
    if not isfile(root + "/0.svg"):
        raise Error("generate the tile directory first")
    var config = ServerConfig.default()
    config.h2 = mode != "h1"
    config.h3 = mode == "h3"
    config.h3_retry = config.h3
    config.max_connections = 128
    config.max_body = 1024
    config.max_head = 16384
    var tiles = WithMiddleware(
        Static(Router(), root, prefix="/tiles/", cache_control="no-store", cache_bytes=2 * 1024 * 1024)
    )
    tiles.add(TileHeaders())
    var host = getenv("PREVIEW_HOST")
    serve_tls(
        tiles^,
        host if host else "127.0.0.1",
        Int(String(args[2])),
        read_file(args[4]),
        read_file(args[5]),
        workers=1,
        config=config,
    )
