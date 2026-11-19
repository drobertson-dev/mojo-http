# A reverse proxy in front of tests/ws/ws_server.mojo, for running the
# WebSocket checks through `Upstream.forward` (scripts/ws-proxy-check.sh):
# everything is forwarded to the upstream given.
#
#   ws_proxy [--deflate] [--h3] PORT UPSTREAM_URL [CERT.pem KEY.pem]
#
# `--h3` (with a certificate): HTTP/3 too, on the same port over UDP.
#
# Its message limit is 64 MiB each way, so the upstream's own limit is the
# one the checks meet.

from std.ffi import _Global
from std.os import abort, getenv, setenv
from std.sys import argv

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.http.upstream import Upstream, UpstreamConfig


def _make_up() -> Upstream:
    try:
        var cfg = UpstreamConfig(getenv("WS_PROXY_UPSTREAM"), max_conns=16)
        cfg.ws_max_message = 64 * 1024 * 1024
        return Upstream(cfg^)
    except e:
        abort(String(e))


@no_inline
def _up() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["ws_proxy.up", _make_up].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward(req: Request, res: Response) -> Int:
    return __await _up()[].forward(req, res)


def read_file(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var config = ServerConfig.default()
    config.ws_max_message = 64 * 1024 * 1024
    config.ws_message_timeout_ms = 60_000
    var pos = List[String]()
    for i in range(1, len(args)):
        var a = String(args[i])
        if a == "--deflate":
            config.ws_deflate = True
        elif a == "--h3":
            config.h3 = True
        else:
            pos.append(a)
    if len(pos) < 2:
        abort("usage: ws_proxy [--deflate] [--h3] PORT UPSTREAM_URL [CERT.pem KEY.pem]")
    _ = setenv("WS_PROXY_UPSTREAM", pos[1])
    var r = Router()
    r.fallback[forward]()
    var server: HttpServer
    if len(pos) > 3:
        server = HttpServer.start_tls(r^, "127.0.0.1", Int(pos[0]), read_file(pos[2]), read_file(pos[3]), 2, config)
    else:
        server = HttpServer.start(r^, "127.0.0.1", Int(pos[0]), 2, config)
    print("READY", server.port(), flush=True)
    _ = server.join()
