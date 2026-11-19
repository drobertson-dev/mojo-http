"""The outbound client under the portable name, as mojo-native-http's
`http_client` (handoff 55): `Client`, `ClientTlsConfig`, `Request`,
`Response`, `Header`, `URL`, `TaskOutcome` and the error codes (the agreed
names: ERR_HTTP_CLIENT, ERR_HTTP_LIMIT, ERR_POOL_BUSY, ERR_WRONG_WORKER,
ERR_CLOSED, ERR_TIMED_OUT, ERR_CANCELLED; their values are this core's). An
application inside a server uses `http_app.outbound.Client`, which takes
the request's context.

This core's own additions: `ResponseStream` (`Client.open`: a body read
piece by piece), `ServerEvents` and `SseParser` (server-sent events),
`Upload` (`Client.send`: a body written piece by piece), and
`Client.fetch`, which follows redirects. The WebSocket client is
`mojo_http.client.websocket` (it brings the server's WebSocket code with
it, so it isn't named here)."""

from mojo_http.client.client import Client, ClientTlsConfig, ResponseStream, ServerEvents, Upload
from mojo_http.client.sse import SseParser
from mojo_http.client.outcome import RuntimeError, TaskOutcome
from mojo_http.client.protocol import (
    ERR_HTTP_CLIENT,
    ERR_HTTP_LIMIT,
    ERR_POOL_BUSY,
    ERR_WRONG_WORKER,
    Header,
    Request,
    Response,
    URL,
)
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT
