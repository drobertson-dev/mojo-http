# Outbound HTTP

An application can call other services over HTTP/1.1. The surface is
mojo-native-http's (`http_client`, `http_app.outbound`), with the two
argument changes of handoff 55, so the same application source builds on
either core: the request is borrowed, and the deadline is an `Int`.

```mojo
from http_app.outbound import Client
from http_client import ClientTlsConfig, Request as OutboundRequest

struct FetchUpstream(AsyncRoute):
    comptime Out = UpstreamResult
    var req: Request
    var state: State[Services]

    __async def handle(self) raises -> UpstreamResult:
        if not self.state[].client:
            self.state[].client = Client(self.req.context(), ClientTlsConfig())
        var client = self.state[].client.value()
        var request = OutboundRequest(self.state[].upstream)
        var result = __await client.request(self.req.context(), request)
        if not result.is_success():
            raise HTTPException(502, "upstream request failed")
        var response = result.take_value()
        ...
```

- **A client is worker-local.** Make one per worker, in the application
  state's per-worker copy, and keep it. A call from another worker fails
  with `ERR_WRONG_WORKER`.
- **`Request(url, method="GET", body="")`** takes an absolute `http://`
  URL; `request.header(name, value)` adds a field. The URL rules:
  - **Accepted hosts:** ASCII DNS names (IDNA A-labels for others), IPv4,
    and bracketed IPv6.
  - **The rest:** a port, and a percent-encoded path and query.
  - **Refused:** userinfo, fragments, raw non-ASCII, and scoped IPv6.
- **The client writes Host and the framing fields itself.** A request
  that sets them, a connection-control field (Connection, Keep-Alive,
  Proxy-Connection, TE, Trailer, Upgrade) or Expect fails. So do CONNECT
  and TRACE.
- **The result is a `TaskOutcome[Response]`:** `is_success()`, then
  `take_value()`. Otherwise `error.code` and `error.message` say why, or
  `is_cancelled()`. HTTP error statuses are ordinary responses.
- **A `Response`** has `status`, `headers` (names in lower case, values as
  bytes, duplicates kept in order), `body`, `reused`, `reusable`, `length`
  and `chunked`; `text()` decodes the body as UTF-8.

## How a call goes

1. **The host:** an IP literal is used as it is. A name is looked up with
   the platform's `getaddrinfo`, on a thread of its own, so a slow
   resolver blocks no worker.
2. **A connection:** an idle pooled one to the same origin, checked first
   for having closed or sent anything unasked; or a new one, each address
   in turn.
3. **The request is written,** and the response read:
   - **Framing:** by its length, chunked (the server's decoder, its
     trailers checked as field lines and dropped), or until the
     connection closes. HEAD, 204 and 304 have no body.
   - **Interim responses** (1xx) are skipped; a 101 is refused.
   - **Leniency:** as RFC 9112 asks of a client, a bare LF ends a line, and
     an obsolete line fold is unfolded into one space.
4. **The connection goes back to the pool** when the response was read
   to its end, its framing allows reuse, and no bytes followed it. A
   request that fails on a reused connection isn't sent again.

The deadline (`deadline_ns`, the executor's clock; 30 s by default)
bounds the whole call, lookup included. A lookup the call stops waiting
for runs on in its thread, and frees itself when it returns.

## Bounds

| Setting | Default | Range |
|---|---:|---:|
| Connections, active and idle | 16 | 1-1024 |
| Idle connections per origin | 2 | 0-capacity |
| Idle lifetime | 30 s | 0-1 h |
| Request or response body | 16 MiB | 0-64 MiB |
| Response head | 64 KiB, 100 fields | |

## Not yet

- **HTTPS:** the TLS 1.3 client is next. An `https://` URL fails as not
  supported.
- **Streaming bodies,** either way: a body is held whole.
- **Happy Eyeballs** and a DNS cache.
- **On purpose, as in mojo-native-http:** no redirects, decompression,
  cookie jar, proxies or retries.

## The portable example

[examples/outbound_app.mojo](../examples/outbound_app.mojo) is
mojo-native-http's, with handoff 55's one edit (the request borrowed). It
serves `GET /upstream`, calling an upstream fixed at startup and reporting
its status, body size and whether the connection was reused:

```sh
pixi run build-examples
./build/outbound_app http://127.0.0.1:8080/ 8090
curl http://127.0.0.1:8090/upstream
```

## Checks

- **Unit tests:** `tests/client/` covers the messages, lookups, and calls
  against this server. Those include pooling, chunked bodies, HEAD, a
  deadline, a refused connection, a name and the refusals. One test is an
  API route calling an upstream through `http_app.outbound`, its handler
  raising right after the await, as the example's does. All pass under
  ASAN.
- **`pixi run fuzz --target response`** reads generated responses as this
  client does, whole and in pieces, and compares with h11. The responses
  span each framing, interim responses, folds, bare LFs, early EOF,
  trailing data and mutated heads. On 40,000 they agree, apart from these
  differences:

| Response | h11 | This client |
|---|---|---|
| a DEL byte in a reason phrase or field value | takes it | refuses it (RFC 9110 excludes it) |
| both Transfer-Encoding and Content-Length | Transfer-Encoding wins | refused (RFC 9112 6.1: "ought to be handled as an error") |
| a version other than HTTP/1.0 or 1.1 | takes any HTTP/x.y | refused |
| bytes after a complete response | keeps the connection | closes it |
| a repeated Content-Length, or Transfer-Encoding's case | rewrites the field | keeps fields as sent |
| a folded line | keeps the first line's trailing white space | joins with one space (both allowed) |
