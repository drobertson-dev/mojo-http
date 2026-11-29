"""Outbound HTTP from a request's handler:

    var client = Client(self.req.context(), ClientTlsConfig())
    var request = OutboundRequest("http://127.0.0.1:9000/items")
    var result = __await client.request(self.req.context(), request)

A client is worker-local: make one per worker (in the application state's
copy, as examples/outbound_app.mojo does) and keep it; another worker's
call fails with ERR_WRONG_WORKER. A request whose context is cancelled (its
client left) comes back cancelled. So does one through a cleanup call's
context (`CleanupContext.context()`) once its phase deadline has passed:
that deadline caps the call's own, which still ends it first if earlier
(ERR_TIMED_OUT).

`open` (a response read piece by piece, server-sent events from it),
`send` (a request body written piece by piece) and `fetch` (redirects
followed) are the native client's (mojo_http/client/client.mojo), with the
same context. A stream's `next` and an upload's `write` take their own
deadlines; the handler's task being cancelled (its client left) ends
them with ERR_CANCELLED, and the stream dropped then closes the upstream
connection: a handler that relays a stream stops its upstream when its
own client goes away."""

from mojo_http.client.client import DEFAULT_DEADLINE_NS, Client as _Native, ClientTlsConfig, ResponseStream, ServerEvents, Upload, follow_any
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutboundRequest, Response as OutboundResponse, URL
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

    @always_inline
    __async def open(self, context: Context, request: OutboundRequest, deadline_ns: Int = -1) -> TaskOutcome[ResponseStream]:
        """Send `request` and read its response's head, as `request` does;
        the body is the stream's to read."""
        var result = __await self.native.open(request, _capped(context, deadline_ns))
        return _settled(context, result^)

    @always_inline
    __async def send(
        self, context: Context, request: OutboundRequest, deadline_ns: Int = -1, length: Int = -1
    ) -> TaskOutcome[Upload]:
        """Send `request`'s head, its body to follow in pieces (of
        `length` bytes in all, if that is given)."""
        var result = __await self.native.send(request, _capped(context, deadline_ns), length)
        return _settled(context, result^)

    @always_inline
    __async def fetch(
        self,
        context: Context,
        request: OutboundRequest,
        max_redirects: Int = 5,
        deadline_ns: Int = -1,
        follow: def(URL, URL) thin -> Bool = follow_any,
    ) -> TaskOutcome[OutboundResponse]:
        """`request`, following up to `max_redirects` redirects, all of it
        by the one deadline; `follow` may refuse one (the native client's
        `fetch`)."""
        var result = __await self.native.fetch(request, max_redirects, _capped(context, deadline_ns), follow)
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
def _settled[T: Movable & Deinitable](context: Context, var result: TaskOutcome[T]) -> TaskOutcome[T]:
    if context.cancelled():
        return TaskOutcome[T].cancelled()  # (a stream that did open is dropped: its connection closes)
    return result^
