"""A Mojo API calling one configured upstream through its worker-local pool.

Usage: outbound_app UPSTREAM_URL [PORT=8080] [CA_FILE=system defaults]
GET /upstream returns the upstream status, body size and connection reuse flag.
The upstream is configured at startup; request input does not choose a target.
"""
from std.collections import Optional
from std.sys import argv
from http_app import Request, serve
from http_app.api import Api, AsyncRoute, State, HTTPException
from http_app.outbound import Client
from http_client import ClientTlsConfig, Request as OutboundRequest


struct Services(Copyable):
    var upstream: String
    var ca_file: String
    var client: Optional[Client]

    def __init__(out self, var upstream: String, var ca_file: String):
        self.upstream = upstream^
        self.ca_file = ca_file^
        self.client = None

    def __init__(out self, *, copy: Self):
        self.upstream = copy.upstream
        self.ca_file = copy.ca_file
        # Each worker constructs its own trust store, resolver and pool.
        self.client = None


@fieldwise_init
struct UpstreamResult(Copyable):
    var status: Int
    var bytes: Int
    var reused: Bool


struct FetchUpstream(AsyncRoute):
    comptime Out = UpstreamResult
    var req: Request
    var state: State[Services]

    __async def handle(self) raises -> UpstreamResult:
        if not self.state[].client:
            var trust = ClientTlsConfig(self.state[].ca_file)
            self.state[].client = Client(self.req.context(), trust)
        # Retain the client before awaiting; never borrow the whole App across I/O.
        var client = self.state[].client.value()
        var request = OutboundRequest(self.state[].upstream)
        var result = __await client.request(self.req.context(), request)
        if not result.is_success():
            raise HTTPException(502, "upstream request failed")
        var response = result.take_value()
        return UpstreamResult(
            response.status, len(response.body), response.reused
        )


def main() raises:
    var args = argv()
    if len(args) < 2:
        raise Error("usage: outbound_app UPSTREAM_URL [PORT] [CA_FILE]")
    var port = Int(args[2]) if len(args) > 2 else 8080
    var ca = String(args[3]) if len(args) > 3 else String()
    var app = Api(
        Services(String(args[1]), ca^), title="Native outbound example"
    )
    app.get[FetchUpstream]("/upstream")
    serve(app^, "127.0.0.1", port, 1)
