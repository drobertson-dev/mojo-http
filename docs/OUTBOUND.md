# Outbound HTTP

Use `http_app.outbound.Client` to make HTTP/1.1 requests from an
application worker. Each worker can keep its own connection pool and
reuse connections to the same upstream.

## The portable example

From a [configured checkout](BUILDING.md#building), run the following
commands in three terminals. Keep both servers running while you test.

**1. Start a local upstream.** It returns `Hello, World!` at `/`.

```sh
pixi run build-examples
./build/hello_server 8080 1
```

**2. Point the example at that upstream.** The application takes the URL
at startup. Requests to `/upstream` cannot change the destination.

```sh
./build/outbound_app http://127.0.0.1:8080/ 8090
```

**3. Send two requests.**

```sh
curl -s http://127.0.0.1:8090/upstream
curl -s http://127.0.0.1:8090/upstream
```

The first response reports 13 bytes and `"reused":false`. Once the
worker reads the entire response, it can return the connection to its
idle pool. Run the second command while that connection is available
and you should see `"reused":true`. The client opens a new connection
if the server has closed the old one or its idle lifetime has expired.

## Make a request

The [example application](../examples/outbound_app.mojo) keeps its
upstream URL, CA file and optional client in `Services`. Each worker gets
a copy with an empty client slot. On its first call, the route creates a
client and stores it for later requests.

```mojo
struct FetchUpstream(AsyncRoute):
    comptime Out = UpstreamResult
    var req: Request
    var state: State[Services]

    async def handle(self) raises -> UpstreamResult:
        if not self.state[].client:
            var trust = ClientTlsConfig(self.state[].ca_file)
            self.state[].client = Client(self.req.context(), trust)
        var client = self.state[].client.value()
        var request = OutboundRequest(self.state[].upstream)
        var result = await client.request(self.req.context(), request)
        if not result.is_success():
            raise HTTPException(502, "upstream request failed")
        var response = result.take_value()
        return UpstreamResult(
            response.status, len(response.body), response.reused
        )
```

- **A client is worker-local.** Make one per worker, in the application
  state's per-worker copy, and keep it. A call from another worker fails
  with `ERR_WRONG_WORKER`.
- **`Request(url, method="GET", body="")`** takes an absolute `http://`
  or `https://` URL; `request.header(name, value)` adds a field. The URL rules:
  - **Accepted hosts:** ASCII DNS names (IDNA A-labels for others), IPv4
    as four decimal numbers (`a.b.c.d`), and bracketed IPv6.
  - **The rest:** a port, and a percent-encoded path and query.
  - **Refused:** userinfo, fragments, raw non-ASCII, scoped IPv6, and a
    host that ends in a number without being an IPv4 address written
    that way (`127.1`, `2130706433`, `0x7f.0.0.1`, `010.0.0.1`,
    `example.123`): see [Fetching a URL someone else
    chose](#fetching-a-url-someone-else-chose).
- **`request.host`** sends another Host than the URL's (a server
  reached by its address; a proxy passing its client's on).
- **The client writes Host and the framing fields itself.** A request
  that sets them, a connection-control field (Connection, Keep-Alive,
  Proxy-Connection, TE, Trailer, Upgrade) or Expect fails. So do CONNECT
  and TRACE.
- **The result is a `TaskOutcome[Response]`:** `is_success()`, then
  `take_value()`. Otherwise `error.code` and `error.message` say why, or
  `kind` is `CANCELLED`. HTTP error statuses are ordinary responses.
- **A `Response`** has `status`, `headers` (names in lower case, values as
  bytes, duplicates kept in order), `body` and `reused`, the portable
  fields; and `reusable`, `length` and `chunked`, outside the portable
  interface. `text()` decodes the body as UTF-8.
- **`ClientTlsConfig(ca_file="")`** loads the roots HTTPS is verified
  against when it is made, and raises if it can't (see HTTPS below).
- **A program using the client links AWS-LC's libcrypto,** as one serving
  TLS does: `-Xlinker -lcrypto-awslc` with its directory and an rpath
  (tests/run.sh and the pixi tasks pass them).

## Bodies in pieces

`request` holds a response whole, up to the client's `max_body`. A body
that is large, or that comes over time, is read as a stream instead:

```mojo
var o = await client.open(self.req.context(), request)     # back once the head is in
if not o.is_success():
    raise HTTPException(502, "upstream request failed")
var stream = o.take_value()                                 # .status(), .header("content-type"), .length()
var code = await stream.next()
while code == 1:                                            # 1: a piece; 0: the end; else what stopped it
    use(stream.piece())                                     # bytes (or `stream.text()`), until the next `next`
    code = await stream.next()
```

- **Backpressure is the reader's pace.** `next` reads the socket only
  when it has nothing left to give, a read's worth at a time (32 KiB at
  most; over TLS, the records one read brought). A reader that stops
  stops the sender, through TCP's own window: nothing is buffered here on
  its behalf, and `max_body` doesn't apply.
- **`next(deadline_ns)`** waits for one piece until then: `ERR_TIMED_OUT`
  leaves the stream as it was, and `next` may be called again.
  `ERR_CANCELLED` when the task is cancelled. Any other code is the
  stream's failure (`stream.error()` says why): a malformed chunk, or the
  connection closing before the body was complete.
- **Letting go is cancelling.** A stream dropped before its end closes
  its connection, which is how the upstream learns to stop. One read to
  its end gives the connection back to the pool. Inside a server, the
  handler's task is cancelled when its own client goes away, so a handler
  that relays a stream stops its upstream too
  (tests/client/test_stream.mojo's relay).
- **Server-sent events** are read from a stream:

  ```mojo
  var events = ServerEvents(o.take_value())               # max_event=1 MiB unless said
  var code = await events.next()
  while code == 1:
      use(events.event(), events.data(), events.id())     # and events.retry_ms()
      code = await events.next()
  ```

  It reads as a browser's `EventSource` does (the HTML standard's event
  stream interpretation): CRLF, LF or CR line ends, comments, `data`
  lines joined by a line feed, `event` (`message` if none), an `id` that
  stays until another replaces it, `retry`, a byte order mark at the
  start skipped, an event without `data` not given. It doesn't reconnect:
  that is the caller's to do, with `id()` as `Last-Event-ID`. `SseParser`
  (mojo_http/client/sse.mojo) is the same reader over bytes from anywhere.
- **A request body in pieces:**

  ```mojo
  var o = await client.send(self.req.context(), request)  # the head; `request.body` stays empty
  var upload = o.take_value()
  if await upload.write(piece) != 0: ...                     # waits while the connection can't take it
  var result = await upload.finish()                         # the last chunk, then the response
  ```

  The body goes with chunked transfer coding, or, if `send` is given
  its `length`, with a Content-Length that the pieces must add up to.
  `write` returns 0 or the failure's code; an upload dropped before
  `finish` closes its connection. `upload.respond()` is `finish` with the
  response as a stream. For a piece made before a loop and written inside it, `write_bytes(addr, n)` takes its address and length.
- **Reading at your own pace.** Call `next` when you are ready to
  consume the next piece. Finish reading to return a reusable connection
  to the pool.

## WebSockets

```mojo
from mojo_http.client.websocket import connect_websocket

var request = OutboundRequest("wss://feeds.example.test/prices")   # ws://, wss://, http://, https://
request.header("Sec-WebSocket-Protocol", "v2, v1")                # to offer subprotocols
var o = await connect_websocket(client, request)
if not o.is_success(): ...                                         # error.message says why
var ws = o.take_value()                                            # ws.protocol(): the one chosen
_ = await ws.send_text("subscribe")
var kind = await ws.receive()                                      # WS_TEXT, WS_BINARY, or a negative status
while kind > 0:
    use(ws.message())                                              # or ws.message_bytes(); until the next receive
    kind = await ws.receive()
```

- **It runs on the client's transport:** its pool's limits, its lookups,
  its TLS and its trust. A WebSocket's connection is its own, and closes
  when the `ClientWebSocket` is dropped.
- **Opening** checks the answer as RFC 6455 4.1 says: a 101, the key's
  `Sec-WebSocket-Accept`, no extension (none is offered: no
  permessage-deflate), a subprotocol only from those offered. Any other
  answer fails, and the message names the status.
- **`receive(deadline_ns)`** gives a whole message (fragments joined,
  text checked as UTF-8), up to `max_message` (16 MiB unless
  `connect_websocket` is told). Pings are answered. A negative status
  otherwise: `ERR_CLOSED` (`close_code()`, `close_reason()`; 1006 when
  the connection ended without a close frame), `ERR_MALFORMED` or
  `ERR_TOO_LARGE` when the server broke the protocol or the limit (a
  close went back: `end_code()`), `ERR_TIMED_OUT` at the deadline (the
  socket is as it was) or `ERR_CANCELLED`.
- **`send_text`, `send_binary`, `ping`, `close(code, reason)`:** one
  masked frame each. One task may send while another receives.
  `wait_closed(deadline_ns)` waits for the server to close the connection
  after the closing handshake, the order the RFC asks for.
- **Inside a server,** make it with the handler's client's native one
  (`client.native`), and give `receive` a deadline or let the handler's
  cancellation end it.

## HTTP/2

`mojo_http.client.h2` speaks HTTP/2 to one origin: the transport under
the reverse proxy's HTTP/2 upstreams ([PROTOCOLS.md](PROTOCOLS.md),
"Reverse proxy"), which is how gRPC passes through it, and under the
gRPC client (`mojo_http.grpc`'s `GrpcChannel`). It is a lower
layer than `Client`: a pool of connections, and on each a stream per
request, whose two halves are used apart.

```mojo
var pool = h2_pool_new(H2Origin("127.0.0.1", 50051))   # on a worker
var fields = H2Fields()
fields.add(":method", "POST")
fields.add(":scheme", "http")
fields.add(":authority", "127.0.0.1:50051")
fields.add(":path", "/echo")
var s = h2_request(pool, fields, body_addr, body_len, True)   # (in a helper: see the async envelope)
var code = await H2Wait(s, H2_HEAD, deadline)     # 0: h2_status(s), h2_head(s)
var n = await H2Wait(s, H2_NEXT, deadline)        # > 0: h2_piece(s), n bytes; 0: the end, h2_trailers(s)
h2_release(s)
```

- **Connections:** prior knowledge in cleartext (RFC 9113 3.3); over
  TLS, `h2` by ALPN, and a server that doesn't choose it isn't spoken to.
  One connection carries the requests until it has as many streams as
  its peer allows (SETTINGS_MAX_CONCURRENT_STREAMS); then another is
  opened, `H2Origin.max_conns` at most, and past that requests wait
  their turn, in order.
- **A request's body** goes with the call, or in pieces after it
  (`h2_send`, then `H2_SENT` to wait until the piece is in frames, within
  the peer's windows: a slow peer holds the sender back).
  `h2_request_take` hands over a whole body in a list rather than
  copying it. `h2_sent_at` says when some of the body last went into
  frames.
- **Deadlines** are each wait's own. `H2_OWN` in place of one is the
  stream's (`h2_set_due`: none until it is set), which another task may
  set or move while the wait is under way: the proxy's response isn't
  due until its request's body has gone.
- **A response** is taken as it comes: `H2_HEAD` (interim 1xx responses
  are passed over), then `H2_NEXT` for each piece, then its trailers. A
  stream holds at most `H2Origin.window` bytes untaken (256 KiB) and
  tells the peer of room as they are taken; the connection's window is
  given back as data arrives, so one slow stream doesn't stop the rest.
- **A malformed response fails its stream** (`ERR_H2`, and the peer is
  sent RST_STREAM PROTOCOL_ERROR; RFC 9113 8.1.1, 8.2.1, 8.2.2): a field
  in its head or its trailers whose name isn't a token in lower case, or
  whose value has a NUL, CR, LF or other control byte or space at either
  end; `connection`, `keep-alive`, `proxy-connection`,
  `transfer-encoding` or `upgrade`; a `content-length` that isn't a
  number, or two that differ; and a body longer or shorter than the
  length given (a response to HEAD, a 204 and a 304 have none to
  compare). What `h2_head`, `h2_trailers` and `h2_length` give has
  passed those checks. Fields after a response has ended, on a stream
  kept open by its request's body, fail the stream too (STREAM_CLOSED).
- **Two tasks** may use a stream at once, one writing the request's body
  and one reading the response (`h2_hold`, `h2_release`).
- **Ends:** `h2_release` on an unfinished stream resets it (RST_STREAM
  CANCEL). A peer's reset fails the stream (`ERR_H2_RESET`), except
  NO_ERROR after a whole response, which only stops the request's body.
  GOAWAY: the streams past the one it names weren't processed
  (`ERR_H2_REFUSED`), the rest finish, and new requests go to another
  connection. A connection that fails takes its streams with it
  (`ERR_H2`); requests it hadn't started go to another. An origin that
  can't be reached, or answers as something other than HTTP/2, is
  `ERR_H2_CONNECT`.
- **The pool's own end:** `h2_pool_close` ends its connections now, and
  a request made on it afterwards fails with `ERR_CLOSED`;
  `h2_pool_release` lets go of the pool (once for each `h2_pool_new`),
  gracefully if it wasn't closed, and its address isn't used again.
- **Not done:** server push (refused in SETTINGS), priorities, the
  extended CONNECT. `Client` itself still speaks HTTP/1.1 to every
  origin: it doesn't choose HTTP/2 by ALPN.

Checked by `tests/client/test_h2.mojo` against this server (requests,
bodies, trailers, a header block over a frame's size, 300 requests at
once on one connection and over several, 4 MiB sent while its echo is
read, a reader that stops and goes on, deadlines, a reset, an origin that
isn't there and one that speaks HTTP/1.1 only, a server that goes away,
TLS; and against a peer of the test's own that sends fields after its
response has ended and responses that are malformed), and against
grpcio's HTTP/2 by `pixi run grpc-proxy-check`. Clean under ASAN.

## Redirects

`request`, `open` and `send` follow nothing: a 3xx is their answer.
`fetch` follows them when asked to:

```mojo
var result = await client.fetch(self.req.context(), request, max_redirects=5)
```

- **Followed:** 301, 302, 303, 307 and 308 with a `Location`, which may
  be absolute, `//host/path`, `/path`, `?query` or relative (RFC 3986
  5.2, dot segments removed, a fragment dropped).
- **The method,** as browsers (Fetch): a 303, and a POST's 301 or 302, go
  on as a GET with no body and without `Content-Type`, `-Encoding`,
  `-Language` or `-Location`; a 307 or 308 repeats the request, body and
  all.
- **Another origin isn't given the credentials:** `Authorization`,
  `Cookie` and `Proxy-Authorization` are left off once the scheme, host
  or port differs, in whatever case their names were given (a field put
  in `headers` as a `Header(String, List)` keeps its name's).
- **`https` is never left for `http`.** That redirect, one whose
  `Location` isn't an `http(s)` URL this client takes (bytes that
  aren't UTF-8 among what it doesn't), one with no
  `Location`, and the one past `max_redirects` are returned as they are:
  the last response is the answer, never an error.
- **The caller's say:** `fetch(request, follow=f)` asks
  `f(from: URL, to: URL) -> Bool` before each hop, with the URL the
  redirect came from and the one it names; a redirect it says no to is
  the answer, like the others not followed. Without one, every redirect
  above is followed, to whatever host.
- **One deadline** covers every hop.

## Fetching a URL someone else chose

An application that fetches URLs its users give it (a webhook, a
preview, an import) decides where they may lead; the client has no list
of addresses it won't connect to, as curl and Go's `net/http` have none.
What it does, and doesn't:

- **`URL.host` is what is connected to.** An IPv4 address is four
  decimal numbers, `a.b.c.d`, with no leading zeros, and is used as it
  is; any other host that ends in a number (`127.1`, `2130706433`,
  `0x7f.0.0.1`, `0177.0.0.1`: all 127.0.0.1 to `getaddrinfo`) is
  refused, in a request's URL and in a `Location`, and connected nowhere
  as an `H2Origin`'s host (its requests fail with `ERR_H2_CONNECT`): the
  one check, wherever a host comes in. So a host that isn't an address
  literal is a name, and only names go to the resolver (`localhost` is
  127.0.0.1 without asking it).
- **No address is refused,** and one address has more than one
  well-formed spelling: `[::ffff:127.0.0.1]` and `[::ffff:7f00:1]` are
  127.0.0.1, `[0:0:0:0:0:0:0:1]` is `[::1]`, and `0.0.0.0` and `[::]`
  reach this machine on Linux. An application that filters addresses
  parses the host and compares addresses, IPv4-mapped IPv6 ones as the
  IPv4 addresses they are, and never compares the host's text.
- **A name may resolve to any address,** loopback, private and
  link-local ones among them, and may resolve differently the next time
  it is asked: checking a name's addresses and then fetching it is not a
  check of what the fetch connects to. The client doesn't filter what a
  name resolves to and has no hook that sees the address; an application
  that needs that guarantee resolves the name itself, checks the address,
  and asks for the address (`Request.host` carries the name for the Host
  field; over HTTPS the certificate is then checked against the address,
  so this is for plain HTTP or a network rule).
- **Redirects** go wherever `Location` says unless `follow` says
  otherwise, and each hop is a new URL to decide about: `follow` sees
  it before anything is sent there (its host, port and scheme; not what
  a name will resolve to). `request`, `open` and `send` follow nothing.
- **Other schemes** aren't spoken: `http` and `https` (and `ws`, `wss`
  for a WebSocket) are all a URL may be.

## How a call goes

1. **The host:** an IP literal is used as it is. A name is looked up with
   the platform's `getaddrinfo`, on a thread of its own, so a slow
   resolver blocks no worker.
2. **A connection:** an idle pooled one to the same origin, checked first
   for having closed or sent anything unasked; or a new one, each address
   in turn. Over HTTPS, a new one does the TLS 1.3 handshake first, and
   nothing of the request is sent until the server has been verified.
3. **The request is written,** and the response read:
   - **Framing:** by its length, chunked, or until the connection closes.
     HEAD, 204 and 304 have no body.
   - **Trailers:** chunked bodies use the server's decoder. Trailers are
     checked as field lines and dropped, and a framing, routing, control,
     auth or content field among them is refused (RFC 9110 6.5.1). A
     folded trailer line continues the field before it, so
     `X-Test: yes` folded onto ` Content-Length: 500` is one field, not a
     length (the server refuses folds in a request's trailers).
   - **Interim responses** (1xx) are skipped, up to 16; a 101 is refused.
   - **Refused** (RFC 9110 allows either):
     - a repeated Content-Length, even of one value;
     - a length or chunked framing on a 1xx or a 204.
   - **Line endings:** CRLF only; a bare LF in a head is refused (RFC
     9112 2.2 allows taking one).
   - **An obsolete line fold** is unfolded into one space, as RFC 9112
     5.2 asks of a user agent, before framing is worked out
     (`Content-Length:` folded onto ` 5` is a length of 5). The 8 KiB
     line limit is the unfolded field's. A fold with no field before it
     is refused.
4. **The connection goes back to the pool** when the response was read
   to its end, its framing allows reuse, and no bytes followed it. A
   request that fails on a reused connection isn't sent again.

The deadline (`deadline_ns`, the executor's clock; 30 s by default)
bounds the whole call, lookup and handshake included. A lookup the call stops waiting
for runs on in its thread, and frees itself when it returns.

Through `http_app.outbound`, the call is also bound to its `Context`:
- **Cancellation:** a call whose context is cancelled comes back
  `CANCELLED`. If the context is cancelled already, the call fails at once.
- **Cleanup contexts:** a dependency cleanup's context
  (`CleanupContext.context()`) caps the deadline at its phase's. When that
  deadline passes, the call comes back `CANCELLED`. An earlier deadline of
  the call's own still ends it with `ERR_TIMED_OUT`.

## HTTPS

The TLS 1.3 client ([mojo_http/tls/client.mojo](../mojo_http/tls/client.mojo))
is Mojo: the handshake, key schedule and records, the server's code shares
those last two. AWS-LC supplies the primitives and the X.509 checks. The
profile:

- **Versions and algorithms:** TLS 1.3 only, X25519, and AES-128-GCM or
  ChaCha20-Poly1305 (SHA-256).
- **The server's signature:** ECDSA P-256 or P-384, or RSA-PSS with
  SHA-256 or SHA-384 (RSA keys of 2048 bits or more), fit for its
  certificate's key.
- **Its certificate,** always checked ([mojo_http/tls/x509.mojo](../mojo_http/tls/x509.mojo)):
  - the chain to a trusted root, the validity dates, the
    server-authentication purpose;
  - a DNS SAN for a name (`localhost` included), an IP SAN for an address.
    The subject's common name is not a name: a certificate without a
    DNS name in its subjectAltName is for no name, whether it has no
    subjectAltName or one that holds only addresses, and whatever its
    common name says (RFC 9110 4.3.4, RFC 9525). It is what Go's
    `crypto/x509` does. An address is never matched as text against a
    DNS SAN. An empty host, or one that begins with a dot, matches
    nothing; nor does a host whose last label is a number and which
    isn't an address written `a.b.c.d` (`127.1`, `192.2.1`): the
    resolver reads it as an address, so it is not checked as a name. A
    URL can't have such a host; a PostgreSQL, Redis or upstream host is
    the configuration's;
  - SNI is sent for names only;
  - there is no way to turn the check off.
- **The roots:** `ClientTlsConfig(ca_file)` replaces the defaults with a
  PEM file. Without one: `/etc/ssl/cert.pem` on macOS (not the Keychain);
  on Linux the first readable of `/etc/ssl/certs/ca-certificates.crt`,
  `/etc/pki/tls/certs/ca-bundle.crt` and `/etc/ssl/cert.pem`, else AWS-LC's
  default paths. No AIA fetching, no revocation checks.
- **ALPN** offers `http/1.1`. A server may leave it out, but not choose
  another protocol.
- **A client certificate** (mutual TLS):
  `ClientTlsConfig(ca_file, cert_file=, key_file=)` loads a PEM chain (leaf
  first) and its unencrypted key (ECDSA P-256 or P-384, RSA of 2048 bits or
  more) once; a server's CertificateRequest is answered with it and a
  CertificateVerify signed with a scheme the server listed. With none
  configured, or no scheme in common, the client sends an empty
  Certificate and the server decides. A server that then refuses is
  `ERR_TLS_CLIENT`, "the server requires a client certificate (TLS alert
  116)" or "the server refused our client certificate". The same goes for
  PostgreSQL (`sslcert`, `sslkey`, as libpq's), Redis
  (`rediss://...?cert_file=&key_file=`) and an `https://` upstream
  (`UpstreamConfig.cert_file`, `key_file`).
- **Records:** a record's legacy version is ignored, as RFC 8446 5.1 asks
  (its header is still authenticated). Dummy ChangeCipherSpec records
  (one byte, 01) are dropped, however many, from the ClientHello to the
  server's Finished, even inside a fragmented handshake message (RFC 8446
  5). One goes out before our Finished (compatibility mode, D.4).
- **After the handshake:** KeyUpdate both ways (ours before 2^24
  records). A server's request for new keys is answered before the next
  application data, behind whatever is being written at the time (a
  WebSocket's other task may be in the middle of a message). One answer
  waits at a time: a server that asks again before it has read the answer
  is answered by that one, since what follows it is under a key newer
  than every request. KeyUpdates and empty records in a row, with no
  application data between them, are taken up to 32 and the 33rd
  refused, the server's own bound ([PROTOCOLS.md](PROTOCOLS.md)).
  Session tickets are checked for form and dropped, 32 at most.
- **Refused, so the call fails:** TLS 1.2 and older, a HelloRetryRequest,
  another group or suite, a CertificateRequest after the handshake, PSK
  and 0-RTT, any alert but close_notify.
- **The end of the data is close_notify.** A body read until the
  connection closes needs it; a TCP close without it is truncation.
- **Pooling:** a connection goes back to the pool with its session, open
  and with nothing left unread. Retiring one closes the socket without a
  close_notify.

Failures are `ERR_TLS_CLIENT` (7200: the handshake or a record),
`ERR_TLS_CERTIFICATE` (7201: the certificate) and `ERR_TLS_TRUNCATED`
(7202), with the reason in the message. They are outside the portable
error list.

## Bounds

| Setting | Default | Range |
|---|---:|---:|
| Connections, active and idle | 16 | 1-1024 |
| Idle connections per origin | 2 | 0-capacity |
| Idle lifetime | 30 s | 0-1 h |
| Request or response body | 16 MiB | 0-64 MiB |
| Response head | 32 KiB, lines up to 8 KiB, 100 fields | |
| Interim responses | 16 | |
| Trailers | 32, 8 KiB | |
| TLS handshake message | 64 KiB | |
| Certificates in a chain | 16 | |
| Session tickets per connection | 32 | |

## Client limits

- The resolver has no DNS cache or Happy Eyeballs connection racing.
- Uploads must finish before the client reads the response.
  `Expect: 100-continue` is unsupported.
- `Client` uses HTTP/1.1. Use the [HTTP/2 pool](#http2) when you need
  multiplexing. The client leaves decompression, cookies and retries to
  the application. It has no proxy support or HTTPS session resumption.
- The WebSocket client has no automatic reconnection or compression.

## Checks

- **`pixi run outbound-check`** runs the wire harness
  ([tests/client/outbound_check.py](../tests/client/outbound_check.py))
  against
  [tests/client/client_driver.mojo](../tests/client/client_driver.mojo)
  and
  [tests/client/borrow_driver.mojo](../tests/client/borrow_driver.mojo).
  Its fixtures are independent: Python's `ssl` (OpenSSL) servers with
  certificates generated per run, and an OpenSSL server in C
  ([tests/client/openssl_server.c](../tests/client/openssl_server.c)).
  All 193 local cases pass, and with `--external` two public sites:
  - **each of the HTTP cases twice,** in the clear and over TLS: reuse,
    fragmented chunked bodies, binary bodies, POST, HEAD, 204, 304,
    interim responses, EOF- and close-delimited bodies, stale
    connections, extra bytes, every malformed response, the body bound,
    both deadlines, cancellation with recovery, closing an active client,
    pool capacity, idle expiry, no pooling, origin isolation, numeric
    hosts;
  - **folds:** in ordinary fields, in Content-Length, Transfer-Encoding
    and Connection, in an interim response and in a trailer, sent a byte
    at a time; refused when orphaned, malformed or past the line limit;
  - **certificates:** wrong host, expired, untrusted, client-only, a
    missing intermediate (refused); RSA and P-384 (taken);
  - **TLS itself:** a TLS 1.2 server, a tampered record, a changed record
    header and a bare TCP EOF (refused); another legacy record version,
    a ChangeCipherSpec before the ServerHello, three after it; OpenSSL
    asking for a KeyUpdate, and ChaCha20 only;
  - **addresses:** IPv6 both ways, and `localhost` reaching the IPv4
    server when another listens on the IPv6 port;
  - **the portable example** over HTTPS, its connection pooled;
  - **a borrowed request** (the borrow driver, both ways): sent twice on
    one connection, its body grown between, and still the caller's; a
    temporary request; deadlines 0, -2 and the least Int failing at once;
    another worker's call and a closed client refused;
  - **the same wire read as a stream** (the driver's `stream` mode:
    `open`, then `next` to the end), in the clear and over
    TLS: the same bodies, the same connections kept and not, the same
    refusals, each deadline, a body past `max_body` read all the same, and
    a bare TCP EOF over TLS refused mid-stream;
  - **`--external`:** www.google.com and aws.amazon.com, with the system's
    roots.

  It passes with the drivers built under ASAN too.

- **Unit tests:** `tests/client/` covers the messages, lookups, and calls
  against this server. Those include pooling, chunked bodies, HEAD, a
  deadline, a refused connection, a name and the refusals, and HTTPS
  against this server's TLS (by name and address, pooled, bodies of
  several records, an untrusted root). One test is an API route calling
  an upstream through `http_app.outbound`, its handler raising right after
  the await, as the example's does. `tests/tls/test_client.mojo` reads the
  ClientHello back with the server's parser, and feeds the session
  ServerHellos varied one way at a time, corrupted byte by byte, and cut
  short. `tests/client/test_stream.mojo` has the streams: chunked, with
  a length, with no body and cut short, each over TLS too; a sender of
  256 MiB that stops while the reader does and goes on when it does; a
  deadline on one piece; a task cancelled mid-stream; server-sent events,
  from a server and byte by byte; a body sent in pieces; each redirect
  rule; and a handler relaying an upstream's stream, whose upstream stops
  when the relay's own client leaves. All pass under ASAN.
- **`pixi run ws-client-autobahn`** runs the Autobahn testsuite's fuzzing
  server (Docker) against the WebSocket client, through
  [tests/ws/ws_client.mojo](../tests/ws/ws_client.mojo): sections 1 to 10,
  301 cases. 294 OK; 4 NON-STRICT (6.4.1-4: invalid UTF-8 is found once
  the message is whole, not fragment by fragment); 3 INFORMATIONAL (close
  codes a peer may choose); none FAILED, and every close OK. The same
  with the client built under ASAN. `tests/client/test_websocket.mojo`
  has it against this server's WebSockets, in the clear and over TLS,
  with one task sending while another receives, and against a TLS server
  that stops reading and asks for new keys while a message is being
  written (`tests/tls/test_rekey.mojo` has the sessions' side of that, in
  memory).
- **`pixi run fuzz --target response`** reads generated responses as this
  client does, whole and in pieces, and compares with h11. Each is read a
  second time as a stream, which must give the same status, body and
  verdict on the connection (`pixi run proto-fuzz ... client-response`
  does the same under ASAN, in buffers of exactly the bytes held: 300,000
  inputs).

The comparison with h11 covered 40,000 responses (seeds 12 and 13).
The table shows where the two clients differed.

| Response | h11 | Mojo HTTP client |
|---|---|---|
| DEL byte in a reason phrase or field value | Accepts | Rejects (RFC 9110) |
| Both Transfer-Encoding and Content-Length | Uses Transfer-Encoding | Rejects (RFC 9112 section 6.1) |
| Version outside HTTP/1.0 and 1.1 | Accepts any HTTP/x.y | Rejects |
| Extra bytes after a complete response | Keeps the connection | Closes the connection |
| Repeated Content-Length with identical values | Accepts | Rejects |
| Content-Length or Transfer-Encoding on a 1xx or 204 response | Ignores the fields | Rejects the response |
| Transfer-Encoding value | Converts to lowercase | Preserves the original case |
| Header line ending with a bare LF | Accepts | Rejects (RFC 9112 section 2.2 permits either) |
| Framing, routing, control, authentication or content field in trailers | Accepts | Rejects (RFC 9110 section 6.5.1) |
| Folded line | Keeps trailing whitespace on the first line | Joins with one space |
