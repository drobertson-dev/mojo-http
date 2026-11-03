"""Outbound HTTP from a request's handler (mojo-native-http's
`http_app.outbound`, with handoff 55's arguments):

    var client = Client(self.req.context(), ClientTlsConfig())
    var request = OutboundRequest("http://127.0.0.1:9000/items")
    var result = __await client.request(self.req.context(), request)

A client is worker-local: make one per worker (in the application state's
copy, as examples/outbound_app.mojo does) and keep it; another worker's
call fails with ERR_WRONG_WORKER. A request whose context is cancelled (its
client left) comes back cancelled."""

from mojo_http.client.client import Client as _Native, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutboundRequest, Response as OutboundResponse
from mojo_http.http import Context


struct Client(ImplicitlyCopyable):
    var native: _Native

    def __init__(
        out self,
        context: Context,
        trust: ClientTlsConfig,
        capacity: Int = 16,
        per_origin: Int = 2,
        idle_ms: Int = 30000,
        max_body: Int = 16777216,
    ) raises:
        if context.cancelled():
            raise Error("outbound client requires a live request context")
        self.native = _Native(trust, capacity, per_origin, idle_ms, max_body)

    def close(self):
        self.native.close()

    @always_inline
    __async def request(self, context: Context, request: OutboundRequest, deadline_ns: Int = -1) -> TaskOutcome[OutboundResponse]:
        """Send `request` by `deadline_ns` (the context's clock; -1: 30 s
        from now). Cancelled when the context is: the request's client
        left."""
        var result = __await self.native.request(request, deadline_ns)
        return _settled(context, result^)


@no_inline
def _settled(context: Context, var result: TaskOutcome[OutboundResponse]) -> TaskOutcome[OutboundResponse]:
    if context.cancelled():
        return TaskOutcome[OutboundResponse].cancelled()
    return result^
