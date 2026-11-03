"""Outbound HTTP from a request's handler (mojo-native-http's
`http_app.outbound`, with handoff 55's arguments):

    var client = Client(self.req.context(), ClientTlsConfig())
    var request = OutboundRequest("http://127.0.0.1:9000/items")
    var result = __await client.request(self.req.context(), request)

A client is worker-local: make one per worker (in the application state's
copy, as examples/outbound_app.mojo does) and keep it; another worker's
call fails with ERR_WRONG_WORKER. A request whose context is cancelled (its
client left) comes back cancelled. So does one through a cleanup call's
context (`CleanupContext.context()`) once its phase deadline has passed:
that deadline caps the call's own, which still ends it first if earlier
(ERR_TIMED_OUT)."""

from mojo_http.client.client import DEFAULT_DEADLINE_NS, Client as _Native, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutboundRequest, Response as OutboundResponse
from mojo_http.http import Context
from mojo_http.runtime import now_ns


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
        from now), capped by a cleanup call's phase deadline. Cancelled when
        the context is: the request's client left, or the phase deadline
        passed; a context cancelled already doesn't wait at all."""
        var result = __await self.native.request(request, _capped(context, deadline_ns))
        return _settled(context, result^)


@no_inline
def _capped(context: Context, deadline_ns: Int) -> Int:
    """The call's deadline: the earlier of its own and the context's phase
    deadline (a cleanup call's; 0 for none). 0, past already, for a context
    that is cancelled: the call fails at once, reported as cancelled."""
    if context.cancelled():
        return 0
    var cap = context.deadline_ns()
    if cap == 0:
        return deadline_ns
    var own = now_ns() + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    return min(own, cap)


@no_inline
def _settled(context: Context, var result: TaskOutcome[OutboundResponse]) -> TaskOutcome[OutboundResponse]:
    if context.cancelled():
        return TaskOutcome[OutboundResponse].cancelled()
    return result^
