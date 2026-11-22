# Application contract, v1.1

What an application may rely on, whichever server core runs it: mojo-http
or mojo-native-http (formerly http-mojo, "the lab" below; both are built
with the patched Mojo 1.2). Each core
implements it its own way; the user-visible behaviour, and the behaviour
cases at the end, are shared.

Status: **agreed v1**, 2026-10-26. mojo-http proposed it after the lab
reviewed a first application spec; the lab accepted it, and this text
includes the wording settled in that exchange. Both cores implement all
of it, and `examples/portable_app.mojo` is the same file in both; child
work (section 7) is out of v1.

**v1.1** (2026-10-26): `Response.content_length` (section 5) and
`App.on_response` with `ResponseInfo` (section 5a), cases A20, A21 and H6.
The definitions are taken from the lab's reply. mojo-native-http adopted
it on 2026-11-01, so both cores implement it. Its review asked for two
corrections, both made: the bodyless Content-Length wording (section 5),
and, in mojo-http's static files (outside the contract), a date-form
If-Range treated as false, since a file's modification time isn't a strong
validator. Section 5a is the shared wording, mojo-native-http's
(2026-11-01).

**Field values as bytes** (2026-11-01): proposed in handoff 41, accepted
by mojo-native-http (its CONTRACT-NOTES). The cases are
`tests/compat/header-values.json`.

**Request targets** (2026-11-01): the project's decision to require
percent-encoding, as uvicorn and Node do (Go takes raw UTF-8). The wording
in section 4 and case A15 is mojo-native-http's. Both cores enforce it over
HTTP/1.1 and HTTP/2, against the shared cases in
`tests/compat/request-targets.json`.

## 1. Portable surface

An application imports the shared names from one facade package,
**`http_app`**. It provides:
- the handler types, `Handler` and `AsyncHandler`;
- `App`, `Endpoint` and the `Async[h]()` wrapper;
- `Request`, `Response` and `Context`;
- `ResponseInfo` (v1.1);
- `Router` and `serve`;
- `Status` (`Status.OK`, `Status.CANCELLED`);
- the result names `ERR_CLOSED`, `ERR_TIMED_OUT`, `ERR_CANCELLED`,
  `ERR_MALFORMED`, `ERR_TOO_LARGE` and `ERR_BUSY`.

Names and meanings are shared; numeric values are each core's own.
Portable code compares the imported constants, never literals. The value
classes are shared:
- `read` returns a positive byte count, 0 at the clean end, or a negative
  error;
- `read_body` and sends return 0 or a negative error;
- an async handler returns 0, or nonzero to abort.

Anything imported from elsewhere is specific to one core and needs an
adapter. That covers runtime modules, sockets, channels, task spawning and
server configuration.

Handlers return status values: `Handler` returns nothing; `AsyncHandler`
returns 0 for success, or nonzero to abort. Raising handlers and owned
requests are allowed as extensions of one core. They must keep the same
wire behaviour, and they don't change the shared signatures.

## 2. Applications and their state

- An application is a value whose type implements `App`. The server owns it
  from `serve(app^, ...)` on.
- **Where `serve` listens:** `host` is an IPv4 address, an IPv6 literal
  (`::1`, brackets optional; `::` takes IPv4 clients too), or
  `unix:/absolute/path` for a Unix-domain socket, `port` then ignored
  (agreed in handoff 41). A Unix-domain socket's file is mode 0666, a stale
  one is replaced, and it is removed when the server stops; its peers have
  no address. The path is held by an `flock` on `PATH.lock` for as long as
  the server has it: two servers starting at once on one path can't both
  take it, and a stop removes the socket file only if it is still its own.
- **Each worker serves its own copy.** Each copy is used and destroyed on
  its own worker, after its last connection. An instance is therefore only
  ever touched by one thread: it may keep worker-local state, and
  `endpoint` may change it.
  - mojo-http makes the copies one after another on the starting thread,
    before the workers start. The original is destroyed with the server.
- **Copies must be independent.** Each copy needs its own mutable state.
  Copying and destroying the copies must also be safe across workers:
  immutable shared payloads alone don't make shared ownership metadata
  (non-atomic reference counts, say) safe.
  - `Copyable` doesn't prove any of this; it is the application's own
    obligation.
  - A safe pattern: copy immutable configuration, and build worker-local
    state in `start`.
- `start(worker)` runs on the worker after the copy; `stop()` runs there at
  the end. Both are optional.
- Data shared between workers instead (a large immutable table, say) must
  be immutable, and must outlive the server. That is the application's own
  responsibility: the server doesn't check it, and `self` can't enforce it.
  A core may share frozen route data internally as an optimisation, if the
  result is indistinguishable.

## 3. Endpoints

`endpoint(req)` is called once per request, after its head and before its
body. It returns one of two endpoints:
- `Endpoint.call(h)`: the core buffers the whole body (up to `max_body`,
  413 beyond), then calls `h(req, res)`. When `h` returns, the response is
  sent with a Content-Length.
- `Endpoint.task[h]()`: `h` starts at once, concurrently with the body
  still arriving. It reads the body itself (section 4) and may send in
  pieces (section 5).

A synchronous endpoint's buffering counts as demanding the body, so
`100 Continue` is sent when buffering starts. For an async endpoint it is
sent on the handler's first read. An application that routes may record
path parameters with `req.add_param(name, value)`; handlers read them with
`req.param(name)`.

## 4. Requests

- **The head is text, but field values are bytes.** Method, target, path,
  query, field names and parameters are valid UTF-8. Path and query bytes on
  the wire must also follow the ASCII URI grammar, with valid percent
  triplets for escaped bytes. Non-ASCII path/query bytes must be
  percent-encoded. A malformed target is rejected: 400 on HTTP/1.1, a
  malformed-request RST_STREAM(PROTOCOL_ERROR) on HTTP/2. Facade targets
  preserve the original escapes; validation does not decode them or
  reinterpret escaped delimiters.
- **A value and no more.** `query_param(name)` is a query parameter's last value as it
  came. `query_int(name, default)`, `param_int(name, default)` and `body_int(default)`
  read a decimal integer from the query, a path parameter and the body, with no String
  between, and give the default for anything else. The API layer's typed inputs are for
  when a bad value should be answered with a 422.
- **Field values are bytes.** Visible ASCII, SP, HTAB and obs-text
  (0x80-0xFF, RFC 9110 5.5), over HTTP/1.1 and HTTP/2 alike. A value with
  any other control byte, or DEL, is rejected in the same way; HTTP/1.1
  strips outer SP and HTAB, and HTTP/2 rejects them. `header_bytes(name)`
  and `header_value_bytes(i)` are the canonical views, valid as long as the
  text views; `header(name)` and `header_value(i)` return the same bytes as
  text, but only if they are valid UTF-8, and are empty otherwise
  (`has_header` still finds the field).
- **Request-target components.** `target()` preserves the original request
  target. `path()` and `query()` expose its undecoded URI components, excluding
  the query's `?`. An HTTP/1.1 absolute-form target exposes only the path;
  an absent path becomes `/`. The authority remains in `target()`. Origin-form
  paths behave identically. `OPTIONS *` exposes `*`; other methods cannot use
  the asterisk form. Authority-form CONNECT has no URI path or query and does
  not imply tunnel support. HTTP/2 `:path` allows origin-form and `OPTIONS *`,
  not an absolute URI. Percent escapes remain unchanged in native views.
- **Head views stay valid until the request is over**, across body reads
  included.
- **The body is bytes.** `body_bytes()` and `chunk_bytes()` are the
  canonical views. `body()` and `chunk()` return the same bytes as text,
  but only if they are valid UTF-8; otherwise they are empty. A chunk can
  end inside a character.
- **`read()`** returns n > 0 when `chunk_bytes()` holds the next n bytes,
  0 at the end of the body, or an error:

  | Result | Meaning |
  |---|---|
  | `ERR_CLOSED` | the client closed or reset before the body ended (premature end included) |
  | `ERR_TIMED_OUT` | section 8 |
  | `ERR_CANCELLED` | the handler's task was cancelled |
  | `ERR_MALFORMED` | bad chunked framing |
  | `ERR_BUSY` | another task is reading this request |

  Every error is distinct from the clean end. Each `read` replaces the
  previous chunk.
- **`read_body()`** collects the rest of the body: whatever `read` hasn't
  handed out. It goes into `body_bytes()`. It returns 0, `ERR_TOO_LARGE` if
  that rest is longer than `max_body` (only the rest counts), or an error
  as for `read`. On a buffered body it returns 0 at once.
- **Invalidation:**
  - a chunk lasts until the next `read` or `read_body`, or the end of the
    request;
  - `body_bytes()` lasts until the end of the request;
  - a `Request` kept past the end has no views (section 6).
- **An unread body:**
  - On HTTP/1.1 it is skipped if it is already buffered, and the
    connection goes on to the next request. Otherwise the response closes
    the connection, with a lingering close. Discarded bytes are never
    parsed as another request.
  - On HTTP/2 the stream is reset with RST_STREAM(NO_ERROR) once the
    response is complete.

### Client certificates (proposed)

Proposed by mojo-http on 2026-11-05 for both cores; mojo-http implements
it, mojo-native-http hasn't taken it up yet, so it isn't in `http_app` (it
is in `mojo_http.http`). How a server asks for certificates is each core's
own server configuration (mojo-http: `start_tls`'s `client_auth`, see
[PROTOCOLS.md](PROTOCOLS.md#tls-13-rfc-8446-server-side)); what a handler
sees is the shared part.

- **`req.client_certificate()`** returns a `ClientCertificate`: the
  certificate the client authenticated with over TLS, already verified by
  the core against its client roots. `present()` (and the value as a
  `Bool`) is False when there is none: no TLS, a client that sent none
  where they are optional, or a request that is over. Every field is then
  empty.
- **Its fields:**

  | Field | What |
  |---|---|
  | `subject`, `issuer` | distinguished names in RFC 4514 form, as OpenSSL prints them with `-nameopt RFC2253`: `CN=alice,O=Example`, most specific first, bytes outside ASCII escaped as `\XX` |
  | `dns_names`, `emails`, `uris` | the subjectAltName entries of those kinds (`List[String]`), in the certificate's order; entries that aren't printable ASCII are left out |
  | `fingerprint` | SHA-256 of the certificate's DER, 64 lowercase hex digits |
  | `der` | the certificate's DER (`List[UInt8]`), for anything else |

- **Only the leaf.** The chain was checked; the application gets the
  client's own certificate.
- **The same over HTTP/1.1, HTTP/2 and HTTP/3.** Every request on a
  connection sees the same certificate.
- **Resumption keeps it.** A session resumed from a ticket has the
  certificate of the handshake that issued the ticket; a core that can't
  carry it must not resume such a session.
- **A value.** It is a copy, valid after the request too.

## 5. Responses

- **Open.** Until the response is committed, the handler may change it:
  status 200 by default, fields, and a buffered body (`text` replaces it,
  `write` and `write_bytes` append).
  - The buffered body and the fields are bounded. mojo-http allows 64 MiB
    and 64 KiB; the numbers are each core's own. Exceeding a bound turns
    the response into a 500.
  - Content-Length, Trailer, TE and the connection-specific fields are
    the core's: a handler's are refused. So is a field whose name isn't a
    token, or whose value has a control byte other than HTAB, DEL, or SP or
    HTAB at either end, on both protocols; the first two would allow
    response splitting. `header_bytes(name, value)` takes the value as bytes,
    obs-text sent as given; `header(name, value)` is its text form. An ASGI
    adapter's `send()` raises `ValueError` for a field with such bytes.
- **Committed.** The first `send` commits the response: the head goes out,
  then the buffered body, then the sent bytes.
  - `send("")` commits without adding anything; the buffered body still
    goes out.
  - After commitment, `status`, `header`, `text` and `write` have no
    effect. `committed()` reports the state.
  - Later sends are awaited and go out in order. Each send copies its
    bytes before it can wait, so the source needn't outlive the call.
  - A second task sending while one is waiting gets `ERR_BUSY`.
  - Send errors: `ERR_CLOSED`, `ERR_TIMED_OUT` (the output stall limit),
    `ERR_CANCELLED`, `ERR_BUSY`.
- **Framing.**
  - HTTP/1.1 uses chunked coding; HTTP/1.0 delimits the body by closing the
    connection; HTTP/2 sends HEADERS without a content-length. A declared
    length (below) replaces all three.
  - HEAD, 204 and 304 responses send the head only; anything sent after it
    is dropped.
  - When the handler returns 0 the core ends the body exactly once. If it
    never sent, the buffered response goes out with a Content-Length.
- **Declared length (v1.1).** `content_length(n)` before commitment
  declares a body's length:
  - HTTP/1.1 frames it with Content-Length instead of chunked coding, and
    keep-alive goes on; HTTP/2 sends the content-length field.
  - The first send is checked whole: the buffered body plus the new bytes
    must fit in `n`, or the send is refused (`ERR_TOO_LARGE`). A refused
    send accepts nothing, commits nothing, and leaves the response as it
    was.
  - Later sends past `n` are refused the same way.
  - Returning after fewer than `n` bytes went out aborts the response:
    the HTTP/1.1 connection closes, or the HTTP/2 stream is reset
    (INTERNAL_ERROR), and the response is not complete (section 5a).
  - A response never sent (buffered) whose body length isn't `n` becomes
    a 500.
  - A HEAD response carries the declared length without a body. 204 and
    304 responses send no Content-Length at all (RFC 9110, 8.6 and 15.4.5),
    whatever was declared.
  - `n` = 0 is a valid empty body.
  - Called after commitment, it has no effect.
- **Failure.**
  - A nonzero return before commitment is a 500.
  - After commitment, it closes the HTTP/1.1 connection or resets the
    HTTP/2 stream (INTERNAL_ERROR). DATA still queued may be dropped
    with the reset.
  - A failure caused by cancellation, or by the client leaving, sends
    nothing at all: no 500. The connection closes, or the stream is
    already gone.

### Client departure (v1.2, agreed 2026-11-01)

The wording is mojo-native-http's (handoff 36), refining mojo-http's
proposal (handoff 35). mojo-http adopted it with case A22 (handoff 37), and
mojo-native-http's "Departure follow-through" (its CONTRACT-NOTES) marks it
agreed, with its native handlers observing departure.

- **Client departure.** Once an HTTP/1.1 request body has been consumed,
  observing peer input EOF or a connection failure requests cooperative
  cancellation of its still-running async handler.
  `context().cancelled()` becomes true, and a context wait returns
  `Status.CANCELLED`. An ASGI adapter reports `http.disconnect` to a
  pending or subsequent `receive()`. An orderly write-side close counts as
  departure under this application policy even if the client keeps its
  read side open. TLS input EOF includes an authenticated `close_notify`;
  it does not require a later TCP FIN.
- **HTTP/1.1 pipelining.** If input for a later request is already
  buffered or pending when the current request finishes consuming its
  body, preserve that input and allow the current response to finish in
  order before observing orderly EOF for the next request. Do not consume
  or discard subsequent request bytes merely to detect departure. This
  does not guarantee a response to the final request when EOF is observed
  during its handler. A reset, transport error, malformed input or an
  applicable deadline can still abort the connection. Responses produced
  after cancellation are not guaranteed.
- **HTTP/2.** RST_STREAM cancels the affected handler without cancelling
  unrelated streams. Loss of the connection cancels all its still-running
  handlers. A graceful GOAWAY(NO_ERROR) alone does not cancel already
  admitted streams: they may finish while the connection remains usable,
  subject to protocol and shutdown deadlines. GOAWAY reporting an error is
  not a promise to drain successfully.
- **Cooperative.** Cancellation does not preempt CPU work that never
  reaches a runtime checkpoint. Normal request, body, write and shutdown
  limits, and the existing incomplete-body error rules, continue to apply.

## 5a. The response hook (v1.1)

`App.on_response(req, info)` is optional; its default does nothing. It runs
synchronously, without raising, on the request's worker exactly once when
dispatch finishes or aborts. Request views remain valid through the callback.
H1 error responses generated before the application handler (including 400,
408, 413 and 431 when produced by that core) also invoke it. Request views
are populated when the head was accepted and empty when it could not be
accepted. Rejected H2
headers and connection-level protocol errors do not create an App request.

`ResponseInfo` contains:

| Field | Meaning |
|---|---|
| `status` | Response head produced, or 0 when none was produced |
| `body_bytes` | Body bytes accepted by the connection, excluding framing and suppressed HEAD/204/304 bytes |
| `duration_ns` | Nonnegative monotonic elapsed time in nanosecond units, from accepted-head admission before endpoint/body handling to completion or abort; an incomplete H1 head starts at its first observed bytes. Clock resolution and sampling frequency are each core's own; a fast request may report zero. |
| `complete` | Response produced and framed, without a known output failure or cancellation |

Native samples the monotonic clock at complete-head parsing for H1 and facade
admission for H2, then again at completion. The companion samples its worker
clock once per scheduling tick; identical durations are not a portability rule.

The hook can precede a socket write. It does not prove client receipt, and
later disconnects cannot change an already reported result. Handled input
errors can produce a complete error response. A failed handler after commitment,
short declared length, departure or cancellation reports incomplete. An
escaped request handle becomes inactive immediately after the hook returns.

## 6. Handles

`Request`, `Response` and `Context` are small copyable handles.
- A handle stays valid until its request is over: until the handler (or a
  synchronous handler's producer) has returned and the response is done.
- Used after that, it fails safely:
  - views are empty;
  - changes have no effect;
  - `read` and `send` return `ERR_CLOSED`;
  - `is_live()` is False, `committed()` is True, `context().cancelled()`
    is True.
- That holds even while the same connection, or a reused stream context,
  serves another request. Each core keeps its control state alive long
  enough to check, so the check never reads freed memory. mojo-http's
  records live until the server is destroyed.
- Handles are bound to their worker. Using one on another thread, or after
  the server is destroyed, is not supported.

## 7. Context

`req.context()` provides runtime services on the request's own worker,
without exposing a worker, executor or task ID:
- `now_ns()`;
- `__await sleep_ms(ms)` and `__await sleep_until(ns)`, which return
  `Status.OK`, or `Status.CANCELLED` if the task was cancelled or the
  request is (or gets) over;
- `cancelled()`.

A stale context's sleep returns `Status.CANCELLED` at once. It never
registers a wait, so it can't attach to a request running later.

**Child work (v2):** structured child tasks scoped to the request,
cancelled and joined when it ends. It will be specified once both cores
have child scopes; until then, spawning is core-specific.

## 8. Time limits

| Name | Meaning |
|---|---|
| `request_timeout_ms` | admission: the head (and a synchronous endpoint's whole body) must arrive within this, once the first byte arrived; 408 beyond |
| `body_idle_timeout_ms` | an async body read fails with `ERR_TIMED_OUT` after waiting this long with no body bytes arriving |
| `body_deadline_ms` | optional (0: none): the whole body must arrive within this, counted from the head; reads fail with `ERR_TIMED_OUT` after it |
| `write_timeout_ms` | output: a send, or the response, stalled this long fails (`ERR_TIMED_OUT`; the connection closes, or the stream is reset) |
| `idle_timeout_ms` | a keep-alive connection with no request in progress |
| shutdown `grace_ms` | section 10 |

More on the body idle timer:
- The idle limit runs while a read waits. It is renewed by body data
  arriving, not by framing alone and not by calling `read` again.
- Time the handler spends between reads doesn't count: the client can't
  send while it isn't read (flow control).
- `read_body` after `read` counts only the unread remainder against its
  bound.
- A handler deadline (cancel after a time) is not in v1.

## 9. Flow control and bounds

- **HTTP/2 credit follows consumption.** A stream's window reopens as its
  handler takes bytes. Unread bytes plus the open window stay within the
  stream's window size; for `read_body`, within `max_body`. Tests use the
  windows the server advertised, never a fixed size.
- **Every queue is bounded:**
  - concurrent streams (MAX_STREAMS, refused beyond);
  - request fields (`max_head`), and response fields and buffered bodies
    (section 5);
  - unsent response data per stream (a send waits);
  - path parameters (32 per request);
  - one chunk per read, and one connection-wide body budget for buffered
    bodies.

## 10. Shutdown

- **`shutdown(grace_ms)` drains the server:**
  - It stops admission, and the listening socket closes once every worker
    has stopped accepting.
  - Connections with no request in progress close.
  - Admitted requests finish: their responses close the connection, and
    HTTP/2 connections get GOAWAY(NO_ERROR) and finish their streams.
  - At the deadline, the remaining work is cancelled cooperatively, and the
    core joins its cleanup.
  - A handler that never reaches a wait can't be stopped by either core.
- **The deadline:**
  - It is `grace_ms` after the call, computed once then, not when each
    worker notices.
  - A later call can bring it forward, never push it back.
  - `stop()` cancels everything at once.
- **HTTP/1.1 admission:**
  - A request already in progress (head partly or fully read, handler
    running, response going out) finishes, and its response closes the
    connection.
  - A connection waiting for its next request decides once, when it
    notices the drain. It looks at its buffered input and does at most one
    nonblocking read. If there is input, it admits only the first pending
    request; a partial head may finish within the head and grace limits.
    If there is none, it closes.
  - Requests pipelined behind the admitted one are discarded, not
    admitted. Bytes that arrive afterwards never reopen admission.
- **HTTP/2 admission:** streams up to GOAWAY's last-stream-id are admitted;
  later ones are ignored.
- **The drain signal is not cancellation.** Admitted requests aren't
  cancelled until the deadline.

## 11. Shared behaviour cases

Each core runs these with its own tests, under the same names. mojo-http's
are in `tests/http/test_app.mojo` (HTTP/1.1) and `tests/h2/h2_check.py`
(HTTP/2, raw frames; `async_*`, `header_values`).

| Case | Behaviour |
|---|---|
| A1 response-after-await | an async handler awaits, then answers with a Content-Length; keep-alive continues |
| A2 streamed-response | first send commits with the buffered prefix; pieces in order; then the next request on the connection |
| A3 large-body-streamed | a body many times `max_body`, read piece by piece, length and hash exact |
| A4 chunked-body-streamed | chunked with extensions and trailers, read piece by piece; the pipelined request after it is answered |
| A5 read-body-limits | `read_body` within `max_body` echoes; past it `ERR_TOO_LARGE` (413) for Content-Length and chunked |
| A6 unread-body | buffered remainder skipped (keep-alive goes on); remainder in flight closes (HTTP/1.1) / resets with NO_ERROR (HTTP/2) |
| A7 handler-failure | nonzero before commit: 500; after: the connection closes or the stream is reset |
| A8 continue-on-first-read | `100 Continue` precedes the response, sent at the handler's first read |
| A9 head-of-streamed | HEAD of a streamed resource: the head only, then keep-alive |
| A10 worker-not-blocked | an async handler waiting doesn't delay other connections on its worker |
| A11 commitment | after `send("")`, status/field/body changes have no effect; `committed()` False then True |
| A12 response-bounds | a buffered body past the bound becomes a 500 |
| A13 concurrent-ops | a second reader while one waits gets `ERR_BUSY` |
| A14 stale-handles | a handle used after its request (while the connection serves the next) sees nothing and gets `ERR_CLOSED`; its context's sleep returns `Status.CANCELLED` at once |
| A15 bytes-and-text | binary bodies remain intact; field values with obs-text are accepted, whole in the byte views and in the text views only if UTF-8; control bytes and DEL in them are rejected; response values are sent as given or refused (`tests/compat/header-values.json`); targets require ASCII URI syntax and valid percent triplets; encoded Unicode and escaped delimiters are preserved; raw UTF-8 paths/queries and malformed escapes are rejected |
| A16 context | `context().sleep_ms` waits, `cancelled()` is False during the request |
| A17 body-idle-and-deadline | a stalled body read fails with `ERR_TIMED_OUT` after the idle limit; a trickling body is fine; `body_deadline_ms` cuts a slow one |
| A18 worker-local-apps | each worker serves its own started copy; `stop` runs once per worker |
| A19 cancel-blocked-send | a send blocked by a client that doesn't read returns `ERR_CANCELLED` when the shutdown deadline cancels the handler |
| A20 declared-length (v1.1) | exact (Content-Length framing, keep-alive goes on); a send past it refused, the response complete; short (aborted, connection closed); a first send whose buffered prefix already exceeds it refused with nothing committed; zero length; HEAD carries it; a change after commitment has no effect; a buffered body contradicting it is a 500 |
| A21 response-hook (v1.1) | once per request, with these status, bytes and completion: a 200, a 404, a streamed 200, a 500, a failure after commitment (incomplete), a malformed request (400), a head timeout (408, complete), a stalled body the handler answers, a client that leaves mid-stream (incomplete), a cancellation before any head (status 0, incomplete); the core's own 413 with the accepted head's views; HEAD, 204 and 304 bodies not counted; a handle kept from the hook inactive once it returns, on the same connection too; a rejected head timed from its first byte |
| A22 client-leaves (v1.2) | Over HTTP/1.1, in cleartext and TLS, native handlers and ASGI reported apart: once the handler has consumed the body and waits (an entry marker first, so an early close can't pass), a close, a half-close and a reset are each seen within a second (cancellation, `http.disconnect`); over TLS, a close_notify alone, the TCP connection kept. Two requests sent together then a FIN, and the second sent while the first handler waits then a FIN: the first answer arrives whole and in order (the last is optional). Without a FIN, a persistent connection's next requests aren't disturbed. Over HTTP/2: a connection closed cancels its handlers; a reset leaves the other streams usable; GOAWAY(NO_ERROR) with the connection kept lets admitted work finish. The one-second window is for these local tests, not a public guarantee |
| R1 router | literal, `:param`, `*rest`; 404; 405 with `Allow`, which lists the path's methods once each, HEAD included where GET is (compared as a set: order and spacing are free); GET answers HEAD |
| S1 graceful-shutdown | an idle connection closes at once; a request in progress completes with `Connection: close`; new connections are refused |
| S2 shutdown-grace | past the grace period the handler is cancelled and the connection closes without a 500 |
| S3 admission-boundary | a head partly read at the drain is admitted and completes; only the first of several pipelined requests is answered; a request sent on an idle connection after the drain gets nothing |
| S4 repeated-shutdown | a second `shutdown` with a shorter grace brings the deadline forward; one with a longer grace doesn't push it back |
| H1 async-responses (HTTP/2) | A1, A2 and A7 over streams; the connection stays up |
| H2 window-follows-consumption | a handler that doesn't read keeps the client within the advertised initial stream window |
| H3 duplex | each piece of the body comes back before the next is sent |
| H4 reset-while-reading | RST_STREAM while the handler reads; the connection stays healthy |
| H5 graceful-shutdown (HTTP/2) | GOAWAY(NO_ERROR); the stream in progress completes |
| H6 declared-length (HTTP/2, v1.1) | A20's cases over streams; short is RST_STREAM(INTERNAL_ERROR) |

## 12. Not in v1

These are left for later:
- child work (section 7);
- response trailers;
- a handler deadline;
- middleware;
- an event-style adapter (ASGI-like messages);
- WebSockets and extended CONNECT.
