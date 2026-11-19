# A gateway for scripts/grpc-proxy-check.sh: everything it is asked goes
# on to an upstream that speaks HTTP/2, as gRPC servers do.
#
#   gateway PORT UPSTREAM_URL [CERT.pem KEY.pem]     (prints "listening"; one worker)
#
# With a certificate it listens over TLS, and HTTP/3 too on the same port
# over UDP (scripts/h3-grpc-ws-check.sh). An `https://` upstream is
# reached unverified: the test servers' certificates are their own.

from std.ffi import _Global
from std.os import abort, getenv, setenv
from std.sys import argv

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.http.upstream import Upstream, UpstreamConfig
from mojo_http.tls.client import VERIFY_NONE


def _make_upstream() -> Upstream:
    try:
        var config = UpstreamConfig(getenv("GRPC_PROXY_UPSTREAM"), max_conns=4, http2=True)
        config.stream_idle_ms = 5000
        config.verify = VERIFY_NONE
        return Upstream(config^)
    except e:
        abort(String("gateway: ", e))


@no_inline
def upstream() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["grpc_proxy_gateway.upstream", _make_upstream].get_or_create_ptr()
    except:
        abort("gateway: no upstream")


__async def forward(req: Request, res: Response) -> Int:
    return __await upstream()[].forward(req, res)


def read_file(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    if len(args) < 3:
        raise Error("usage: gateway PORT UPSTREAM_URL")
    _ = setenv("GRPC_PROXY_UPSTREAM", String(args[2]))
    var r = Router()
    r.fallback[forward]()
    var config = ServerConfig.default()
    config.max_body = 16 * 1024 * 1024
    var server: HttpServer
    if len(args) > 4:
        config.h3 = True
        server = HttpServer.start_tls(r^, "127.0.0.1", Int(String(args[1])), read_file(String(args[3])), read_file(String(args[4])), 1, config)
    else:
        server = HttpServer.start(r^, "127.0.0.1", Int(String(args[1])), workers=1, config=config)
    print("listening on", server.port(), flush=True)
    _ = server.join()
