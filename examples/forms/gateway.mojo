# Forms' gateway (examples/forms/README.md): the reverse proxy in front of
# the API. Everything it is asked goes on to the API: requests and their
# answers whole or as they come, the summary's event stream, uploads of
# any size, the live feed's WebSocket, and the gRPC service's calls, which
# go over HTTP/2 with their trailers.
#
#   forms_gateway PORT API_URL [WORKERS=2]

from std.ffi import _Global
from std.os import abort, getenv, setenv
from std.sys import argv

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig, serve
from mojo_http.http.upstream import Upstream, UpstreamConfig


def _make_api() -> Upstream:
    try:
        var config = UpstreamConfig(getenv("FORMS_API_URL"), max_conns=32)
        config.forwarded_proto = "http"
        return Upstream(config^)
    except e:
        abort(String("forms gateway: ", e))


@no_inline
def api() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["forms_gateway.api", _make_api].get_or_create_ptr()
    except:
        abort("forms gateway: no upstream")


def _make_grpc() -> Upstream:
    try:
        return Upstream(UpstreamConfig(getenv("FORMS_API_URL"), max_conns=4, http2=True))
    except e:
        abort(String("forms gateway: ", e))


@no_inline
def grpc_api() -> Pointer[Upstream, MutUntrackedOrigin]:
    """The same API, spoken to over HTTP/2: what gRPC needs of a proxy."""
    try:
        return _Global["forms_gateway.grpc", _make_grpc].get_or_create_ptr()
    except:
        abort("forms gateway: no upstream")


__async def forward(req: Request, res: Response) -> Int:
    return __await api()[].forward(req, res)


__async def forward_grpc(req: Request, res: Response) -> Int:
    return __await grpc_api()[].forward(req, res)


def main() raises:
    var args = argv()
    if len(args) < 3:
        raise Error("usage: forms_gateway PORT API_URL [WORKERS]")
    _ = setenv("FORMS_API_URL", String(args[2]))
    var r = Router()
    r.post[forward_grpc]("/forms.v1.Forms/:method")
    r.fallback[forward]()
    var config = ServerConfig.default()
    config.h2 = True
    serve(r^, "127.0.0.1", Int(String(args[1])), Int(String(args[3])) if len(args) > 3 else 2, config)
