# Protocols

This reference covers the protocols Mojo HTTP supports, their defaults,
limits and known omissions. Review the [deployment settings](DEPLOYING.md#settings)
and [security guidance](../SECURITY.md) before running a public service.

## HttpArena checks

The project ran HttpArena’s suites locally on development builds.
The published throughput charts for v0.0.5 cover an earlier build.

### Protocol conformance

All **645 scored cases passed** across the four suites on `7c82359`.

| Protocol | Suite | Passed |
|---|---|---:|
| HTTP/1.1 | Http11Probe | 170 / 170 |
| HTTP/2 | h2spec | 146 / 146 |
| HTTP/3 | h3spec | 85 / 85 |
| WebSocket | Autobahn | 244 / 244 |

Http11Probe reported seven advisory warnings. Autobahn counted four
cases as non-strict passes because the server rejected invalid text
later in the message than the strict check expects.

The HTTP/2 result uses a [dedicated cleartext listener](DEPLOYING.md#http2-only-listeners)
on port 8082. A shared port can interpret an invalid HTTP/2 preface
as HTTP/1.1, which explains the different h2spec result below.

### Resilience

Mojo HTTP stayed responsive in **37 of 37 workloads run** with the
[automatic memory budget](DEPLOYING.md#memory). Each test used a fresh
container with two CPUs and 4 GiB of memory. The local run used 20,000
connections where the public runner uses 32,768.

Five workloads previously exhausted the container’s memory. All five
passed in the full run and on two repeat runs. **Six additional workloads
remain untested** because the entry does not implement `/parse`.

## HTTP/1.1 (RFC 9112)

- **Parsing:** a strict head parser over the connection's buffer (offsets,
  no copies).
  - It rejects request-smuggling vectors: Content-Length together with
    Transfer-Encoding, repeated or HTTP/1.0 Transfer-Encoding, conflicting
    or non-decimal Content-Length, whitespace before a colon, folded lines,
    bare CR or LF, and a missing or repeated Host.
  - A Host is a host and perhaps a port (RFC 9110 7.2): a name, an IPv4
    address or an IP literal in brackets, then perhaps a colon and digits.
    One with userinfo, a path, a list or a space in it, or with nothing in
    it, is a 400 (RFC 9112 3.2). HTTP/2 and HTTP/3 hold `:authority` and
    `host` to the same rule: a request that breaks it is malformed.
  - Field values are bytes: visible ASCII, SP, HTAB and obs-text
    (0x80-0xFF); other control bytes and DEL are a 400. The views of a
    value that isn't UTF-8 are bytes (`header_bytes`); its text views are
    empty. HTTP/2 applies the same rule, and rejects outer whitespace.
  - Methods are case-sensitive (RFC 9110 9.1): `HEAD` is the method whose
    response has no body, and `head` is some other method.
  - Targets follow RFC 9112 3.2: origin-form, absolute-form (http or
    https), `*` for OPTIONS, authority-form for CONNECT. Paths and queries
    are ASCII (RFC 3986), with anything else percent-encoded in valid
    triplets: raw UTF-8, a fragment, a backslash or a malformed escape is
    a 400, as in uvicorn and Node. The shared cases are
    `tests/compat/request-targets.json`; HTTP/2's `:path` follows the same
    rules.
  - For an absolute URI, `target()` keeps the original URI and `path()`
    returns its path, defaulting to `/`. Both `Request.host()` and
    `header("host")` use the URI’s authority, including an explicit port.
    See [request views](APP-CONTRACT.md#4-requests). An authority-form
    CONNECT target has no path or query.
  - One empty line before a request line is skipped (RFC 9112 2.2: some
    clients send a CR LF after a body), once the line after it has begun
    to arrive; a second is a 400. Left alone after a body it starts no
    request: the connection waits out its idle timeout and closes without
    a 408.
  - `Router` answers `OPTIONS *` with 204 and a server-wide `Allow` header.
    For a known path it returns 405 with `Allow` if the method is known
    but unavailable there, or 501 if the method is nonstandard and no
    route registers it. An unknown path defaults to 404. See
    [custom routing responses](APP-CONTRACT.md#routing-in-mojo-http).
  - Errors are answered with 400, 408, 413, 431, 501 or 505.
- **Bodies:** Content-Length and chunked coding (an incremental, in-place
  decoder with size limits: 15 hex digits of chunk size, 8192 bytes of
  extension to a chunk, 32 trailer lines in 8192 bytes), and
  `Expect: 100-continue`. A request's chunk extensions are held to their
  grammar (RFC 9112 7.1.1: `;name`, `;name=token`, `;name="quoted"`, white
  space around the semicolon and the equals sign): a bare semicolon, a
  character no token has or white space with no extension after it is a
  400, since another server reading the same bytes may not read them the
  same way. A response's, read by the client and the proxy, are dropped
  whatever they hold but a control character. A `Transfer-Encoding` list
  with an empty element is a 400. A synchronous
  handler gets the body buffered up to `max_body`. An async handler reads
  it as it arrives, with no size limit.
- **Connections:**
  - Keep-alive and pipelining. Responses to pipelined requests are
    coalesced into one write, of up to 64 KiB.
  - When input may be left unread, closing is lingering: a half close, then
    a bounded read.
  - While an async handler works on a request that has arrived whole, the
    connection watches its socket. A client that closes its side (a FIN, a
    reset) has left: the handler is cancelled (`Context.cancelled()`), and
    the connection closes once it returns. An earlier pipelined request is
    answered first. Over TLS the transport reads the records, so a
    close_notify alone counts too (a further request's plaintext is kept
    for its turn). HTTP/2 does the same for a connection that closes: its
    streams' handlers are cancelled, as for a reset (a client says it's
    done with GOAWAY, which drains instead). The rule is the shared
    contract's "Client departure" ([APP-CONTRACT.md](APP-CONTRACT.md)).
  - HTTP/1.0 keeps a connection alive only when asked, and a streamed body
    there ends when the connection closes.
- **Responses:**
  - Buffered responses go out with a Content-Length.
  - Streamed responses are chunked, or use Content-Length when the handler
    declares one (`Response.content_length`).
  - Handlers can't set framing or connection fields, nor fields that would
    split the response.
  - A Date field comes from a per-second cache.

| Setting (`ServerConfig`) | Default | Beyond it |
|---|---|---|
| `max_head` | 16 KiB | 431 |
| `max_body` | 1 MiB | 413 |
| `idle_timeout_ms` (between requests) | 5 s | close |
| `request_timeout_ms` (head; synchronous handler's body) | 10 s | 408 |
| `write_timeout_ms` (a stalled reader) | 10 s | close |
| `body_idle_timeout_ms` (async read waiting with no bytes) | 10 s | `ERR_TIMED_OUT` |
| `body_deadline_ms` (whole async body) | off | `ERR_TIMED_OUT` |
| `max_requests_per_conn` | unlimited | close after the response |
| `max_connections` (whole server, at least one per worker) | unlimited | wait in the listen backlog |
| Buffered response body / fields | 64 MiB / 64 KiB | 500 |

**Compression** (`Compress`, [mojo_http/http/compress.mojo](../mojo_http/http/compress.mojo)):
- gzip for buffered and streamed responses, on HTTP/1.1 and HTTP/2,
  negotiated with `Accept-Encoding` (q-values, `*`, refusal with `q=0`);
- a stream's sends are each coded as they come and flushed, so a client
  reads everything sent so far; each is coded on its own (no state per
  stream but a CRC and a length), which costs little from a few KB a send;
- for compressible types only (text, JSON, JavaScript, XML, SVG,
  WebAssembly), from `min_size` bytes, never over a `Content-Encoding` of
  the handler's or `no-transform`;
- `Vary: Accept-Encoding` on every response it considered, and strong
  ETags weakened;
- the coder is `mojo_http.compress`, in Mojo, checked against zlib
  (`pixi run compress-check`).

**Not implemented:**
- the `Upgrade: h2c` upgrade (prior knowledge works; see HTTP/2);
- response trailers;
- brotli coding (a file's pre-compressed `.br` twin is sent: `Static`);
  decoding coded request bodies; compressing files on the fly and streams
  with a declared length;
- CONNECT tunnels.

**Checked by:** `tests/http/` (in `pixi run check`) and the soak.

## HTTP/2 (RFC 9113)

- **Negotiation.** The default TCP listener accepts both HTTP/1.1 and
  HTTP/2. It offers `h2` first over TLS or recognises the HTTP/2 preface
  in cleartext. Set [`h1 = false`](DEPLOYING.md#http2-only-listeners)
  to accept only HTTP/2.
- **HPACK** (RFC 7541): decoding into one buffer without allocating per
  field. Responses are indexed in the dynamic table, except cookie and
  authorization values. Huffman coding is used when it's shorter.
- **Flow control:**
  - Connection and stream windows. Windows reopen as the handler consumes
    the body, not as it arrives.
  - A per-connection body budget, so concurrent uploads queue instead of
    deadlocking.
  - DATA is scheduled round robin, and frames are batched into writes of up
    to 64 KiB.
- **Limits:**
  - 100 concurrent streams (REFUSED_STREAM beyond).
  - Header lists up to `max_head` (431, and a hard cap that fails the
    connection); bodies up to `max_body` (413, then RST_STREAM(NO_ERROR)).
  - No reading while 256 KiB of output is waiting.
  - Rate limits (token buckets) on resets (Rapid Reset: 256 at once, then
    128 a second, counting the streams a client resets and the ones its
    frames make the server reset alike) and on PING, SETTINGS, empty DATA
    and PRIORITY frames.
    - Counted against the reset allowance: a client's RST_STREAM, and
      every stream error its frames cause (a WINDOW_UPDATE of 0 or past
      the maximum, DATA or HEADERS after END_STREAM, DATA past the window
      or the content-length, a body short of its content-length, trailers
      that don't end the stream or carry a pseudo-header, a stream that
      depends on itself, a PRIORITY of the wrong size, a malformed
      request), whether or not a handler had started.
    - Not counted: a request that ends in any other way. A call whose
      client set a deadline (`grpc-timeout`) and whose handler is
      stopped when it passes is answered, not reset: it costs what a
      call that returns at once costs (it cannot be told from one on the
      wire), and gRPC's own server does not count it either. Nor are
      the resets the server decides on itself (a handler that fails,
      a response the client does not take, REFUSED_STREAM past the
      stream limit).
    - What bounds requests that start and end quickly, however they
      end, is the stream limit (`SETTINGS_MAX_CONCURRENT_STREAMS`, 100 at
      once) and, where a connection's total is to be capped,
      `max_requests_per_conn` (unlimited by default).
  - Caps on CONTINUATION size and count (at most 64).
  - Request, write-stall and idle deadlines.
  - A response that flow control has stopped is held to a rate: 16 KiB
    (a frame's worth) in each `write_timeout_ms` for each response so
    held, or all that is queued of it. At the default 10 s that is
    1.64 kB/s a response.
    - Stopped by its stream's own window, the stream answers for itself:
      it sends that much within `write_timeout_ms` of being stopped or is
      reset (CANCEL). A window opened a byte at a time buys nothing. A
      stream whose client took all that was queued owes nothing, however
      little it was: a streamed response (an event stream, a gRPC
      stream, a WebSocket) whose message was larger than the window may
      be quiet afterwards for as long as it likes.
    - Stopped only by the connection's window, a stream is waiting its
      turn behind the others and is not timed itself. The connection is:
      in each `write_timeout_ms` it sends 16 KiB, on whatever streams,
      for each response that waited through it. When it sends less, the
      responses it did send enough for stay, the oldest first, and the
      newest are reset (CANCEL): a slow connection keeps as many
      responses as it takes (150 kB in the period keeps nine of twenty),
      and a client that asks again for the others gets them.
    - So a response held in memory costs its client 16 KiB a timeout,
      by either window. Stopped by its own window, it is the response's
      own bytes that count: a megabyte is held for about 61 timeouts.
      Stopped by the connection's, 100 responses of a megabyte are held
      only while the connection takes 1.6 MB a timeout; those bytes may
      be any stream's, so a client that goes on taking them can go on
      holding: the price of asking for the responses again each time
      they end. (nginx restarts a stream's `send_timeout` on every
      write, which keeps a slow connection's streams and lets a byte a
      timeout hold one; it has a file to send, not a response in
      memory.)
- **Requests:** `:method` is a token, as in an HTTP/1.1 request line; a
  Host field names the same host as `:authority` (compared without regard
  to case), and there is at most one. Anything else is malformed
  (RST_STREAM(PROTOCOL_ERROR); a stream reset with H3_MESSAGE_ERROR over
  HTTP/3).
- **Shutdown:** a GOAWAY, then the streams in progress finish. DATA for
  streams above our GOAWAY's last stream ID is dropped (RFC 9113, 6.8).
- **Extended CONNECT (RFC 8441):** SETTINGS_ENABLE_CONNECT_PROTOCOL = 1 is
  always sent, and `:protocol websocket` carries a WebSocket on its stream
  ([WebSockets](#websockets-rfc-6455)). `:protocol` is refused (a stream
  error) on a method other than CONNECT, or without `:scheme` and `:path`;
  another protocol gets a 501 (RFC 9220, 3). A CONNECT without `:protocol`
  goes to the application as before.

**Not implemented:**
- server push;
- priorities (RFC 9218);
- CONNECT tunnels;
- the h2c upgrade.

**Checked by:**
- `pixi run h2-check` passes 146 of 146 h2spec cases over TLS and 145
  of 146 on a cleartext port shared with HTTP/1.1. The
  [HttpArena checks](#httparena-checks) use a dedicated port.
- About 50 raw-frame behaviour checks (`tests/h2/h2_check.py`), in both
  modes and under ASAN.
- WebSockets over HTTP/2: `pixi run ws-check` (below).

## HTTP/3 (RFC 9114) and QPACK (RFC 9204)

- **Getting there:** `ServerConfig.h3` with `start_tls`: QUIC on the TCP
  port's number over UDP, ALPN `h3`. Each worker binds its own UDP socket
  (SO_REUSEPORT) and runs its own endpoint (`mojo_http/quic/server.mojo`).
  Off by default. The first response on each TCP connection
  (HTTP/1.1 or HTTP/2) says where it is, `Alt-Svc: h3=":<port>";
  ma=86400`, which is how browsers find it; an application that sets its
  own Alt-Svc (behind a port mapping, which only it knows) replaces it.
- **The same applications:** a request stream becomes a request context as
  an HTTP/2 stream does, checked by the same rules (pseudo-headers,
  connection-specific fields, `te`, one content-length), for the same
  `App`. Synchronous handlers run once the body is in; async handlers start
  at once, read the body as it arrives and stream their responses, files
  and `Static`'s cached copies included. A handler's send waits while 256
  KiB of its stream is unsent. `Compress` codes HTTP/3 responses too.
- **Files without copies:** a cached file's bytes (`Static`) aren't
  copied into the stream: its send buffer holds a reference to the cache's
  block until they're acknowledged, and sends (and resends) frame them from
  there. An uncached file is read straight into the stream's buffer, behind
  a DATA header of fixed width (a varint needn't be minimal).
- **Concurrency.** A connection allows 256 simultaneous request streams.
  A stream still awaiting acknowledgement of its response counts towards
  this limit.
- **QPACK.** The dynamic table has zero capacity. The server uses static
  references and literals, and checks instructions on both critical
  streams. The static table comes from RFC 9204 (`pixi run qpack-table`).
- **Streams and frames:** the control streams with SETTINGS first; HTTP/2's
  frame types and settings refused; a request's DATA before HEADERS, or a
  frame cut off by the stream's end, closes the connection; a request with
  fields over `max_head` gets a 431 (larger than a HEADERS frame may be:
  H3_EXCESSIVE_LOAD).
  - A malformed request (RFC 9114 4.1.2: a pseudo-header missing, repeated
    or after a field, an upper-case name, a connection-specific field, no
    authority for an `http` or `https` target, a body that disagrees with
    its `content-length`) is reset with H3_MESSAGE_ERROR, and the
    connection goes on. Trailers are one field section after the body,
    checked the same way and then dropped; DATA after them, or HEADERS on
    an accepted WebSocket's stream, is H3_FRAME_UNEXPECTED.
  - The control stream and QPACK's two are critical: a second of a kind is
    H3_STREAM_CREATION_ERROR, one that ends or is reset (or ours refused
    with STOP_SENDING) H3_CLOSED_CRITICAL_STREAM. On the control stream an
    unknown frame is read past as it comes, whatever its length; SETTINGS
    or a frame with a push ID declared longer than 16 KiB is
    H3_EXCESSIVE_LOAD; CANCEL_PUSH, a MAX_PUSH_ID that goes down and a
    GOAWAY that goes up are H3_ID_ERROR (there are no pushes to name). With
    a table capacity of 0, the only encoder instruction there can be is
    setting that capacity and the only decoder one a stream's
    cancellation: another is QPACK's own error.
- **Extended CONNECT (RFC 9220):** SETTINGS_ENABLE_CONNECT_PROTOCOL = 1,
  and WebSockets on request streams, as over HTTP/2
  ([WebSockets](#websockets-rfc-6455)).
- **Requests given up:** a client's RESET_STREAM or STOP_SENDING, or
  its connection closing, stops the request's handler; the request's
  buffers stay as they were until the handler has returned, as its views
  of them do. A client may give up 256 requests the server was working
  on at once and 128 a second after, as over HTTP/2; past that the
  connection closes with H3_EXCESSIVE_LOAD. A request the server resets
  because of what the client sent (a malformed head or trailers, a body
  shorter or longer than its `content-length`: H3_MESSAGE_ERROR) counts
  as one the client gave up,
  as a stream error does over HTTP/2: its handler was started and
  stopped all the same.
- **Shutdown:** a graceful one (`shutdown`, SIGTERM) takes no new
  connections; each connection sends GOAWAY with the first client stream
  it hasn't seen, refuses later ones with H3_REQUEST_REJECTED (never
  processed, so a client may retry them elsewhere), answers the rest, and
  closes with H3_NO_ERROR once they're over and the GOAWAY is
  acknowledged. At the grace period's end, or on `stop`, the rest close
  with CONNECTION_CLOSE at once.

**Not implemented:** server push, CONNECT tunnels, the QPACK dynamic
table.

**Checked by:** `pixi run quic-check`: aioquic's HTTP/3 client (pinned)
against `tests/h3/h3_server.mojo`, plain and under ASAN, WebSockets
included, and requests given up while their handlers wait (the views the
handlers hold read the same when they wake, other requests having come
meanwhile; a connection that gives up more than its allowance, or has the
server reset as many with bodies that disagree with their lengths, is closed);
unit tests for QPACK (RFC 9204 B.1) and the framing.
`pixi run h3-grpc-ws-check`, aioquic again: gRPC over HTTP/3 (a unary
call, deadlines kept by the server, a stream cut by its deadline, ten
rounds both ways each answered before the next is sent, a call its
client cancels and the handler stopped); the same asked of a gateway over
HTTP/3 whose upstream speaks HTTP/2 over TLS; and WebSockets through the
reverse proxy (below). Plain and under ASAN.

## QUIC (RFC 9000, 9001, 9002), server side

- **Packets:** protection and header protection on AWS-LC (checked byte for
  byte against RFC 9001's Appendix A), coalesced packets, packet numbers in
  their spaces, duplicates dropped before their frames are read (a number
  older than the 32 ranges remembered counts as one), a client's first
  Initial only in a
  datagram of 1200 bytes or more. QUIC v1 and v2 (RFC 9369); a datagram that large
  in another version gets a Version Negotiation packet. A client that would rather
  have v2 than v1 (it lists v2 first in RFC 9368's `version_information`) gets it,
  whichever it started in.
- **The handshake:** this server's TLS 1.3 over QUIC (no records, no
  ChangeCipherSpec or KeyUpdate; ALPN and the client's transport parameters
  required), its keys installed level by level, HANDSHAKE_DONE; Initial
  keys dropped at the first Handshake packet, Handshake keys once
  confirmed. A client's 1-RTT packets aren't read before its Finished (RFC 9001
  5.7): acknowledged, they would tell it the handshake was confirmed (4.1.2), and
  a lost Finished would never come again. Up to four are kept, unacknowledged, and
  read once the Finished comes, so a request sent with a lost Finished isn't lost too.
- **Key updates (RFC 9001 6):** a client's are followed (the next phase's
  keys are ready before its first packet in it; the previous phase's open
  packets reordered across the update for three PTOs). The server makes its
  own after 4M packets under one key, half AES-GCM's confidentiality limit,
  once the client has acknowledged a packet of the current phase.
- **Recovery (RFC 9002):** RTT estimation, loss by packet and time
  threshold, probe timeouts with backoff, NewReno congestion control with
  persistent congestion; lost frames are resent, not packets. A probe during
  the handshake carries every CRYPTO byte not yet acknowledged, at both levels;
  after it, a probe with nothing new to carry is a PING.
- **Streams:** reassembled in order within the flow control limits we set,
  which move on as the application reads; ours kept until acknowledged,
  and a one-way stream of ours until we end it (HTTP/3's control stream
  lasts the connection);
  RESET_STREAM both ways (a stream reset stays until its RESET_STREAM is
  acknowledged; STOP_SENDING is answered with one). What a stream had left
  to read when the client reset it goes back to the connection's window
  at once. A frame for a stream of the wrong direction or initiator
  (STREAM or RESET_STREAM on one of ours, MAX_STREAM_DATA or STOP_SENDING
  on a receive-only one or on one of ours not opened) is
  STREAM_STATE_ERROR. A packet whose reserved header bits are set once
  its protection is off, or that carries no frame, is PROTOCOL_VIOLATION.
  A client's stream
  numbered below the highest it
  has opened is taken when it comes late (reordered, or its first packet
  lost and sent again: RFC 9000 3.2); only the streams that were here and
  are over are ignored.
- **Datagrams:** 1350 bytes to start, or the client's max_udp_payload_size
  if lower (Initials padded to 1200); before the client's address is
  validated, at most three times what it sent. Path MTU discovery (RFC
  9000 14.3, RFC 8899's search) then raises it: once the handshake is
  confirmed a probe (PING and padding, on its own) tries 1472 bytes (1452
  over IPv6: a 1500-byte link's), within the client's limit; one
  acknowledged raises the size, one lost three times narrows a binary
  search that stops within 16 bytes. A lost probe isn't congestion;
  persistent congestion at a raised size goes back to 1350 and stops the
  probes. The socket sets Don't Fragment (IP_PMTUDISC_PROBE on Linux), so
  a probe too large is dropped rather than fragmented. On
  Linux, bursts of same-size datagrams go out in one `sendmsg` (UDP GSO)
  and arrive by `recvmmsg`, 32 at a time.
- **Address validation (RFC 9000 8.1):** with `ServerConfig.h3_retry`, a
  new client gets a Retry first (stateless; its token holds the original
  Destination Connection ID, and the transport parameters then name both
  IDs), and only the Initial that brings the token back opens a
  connection. Each connection gives its client a NEW_TOKEN token once the
  handshake is complete; a later connection from that address that
  presents it skips the Retry and the amplification limit. Tokens are
  AES-128-GCM sealed under a key made at start and shared by the workers,
  bound to the address (a Retry's to its port too); a Retry's lasts 10 s,
  NEW_TOKEN's a day, neither past a restart.
  A NEW_TOKEN token is good once (RFC 9000 8.1.4): each has a number, and
  the server keeps, for the last 2^20 it gave (128 KiB, shared by the
  workers), whether it has been presented. One that comes a second time,
  to any worker, or that 2^20 newer ones have followed, is no token: its
  client is treated as one that brought none (it may be asked for a
  Retry, and its address is not taken as proven), never refused. Every
  connection gets a new one, so a client always has one it has not used.
  A Retry's token opens one connection at a time: it is good only in an
  Initial for the connection ID its Retry gave, which that connection
  holds while it lasts. An Initial with a Retry token
  that doesn't open is dropped (RFC 9000 8.1.2 allows that instead of
  INVALID_TOKEN, and it builds nothing for a forged source).
  Without `h3_retry`, a worker's endpoint asks every new client for a
  Retry all the same while it holds 100 connections that are half open
  (their handshake not complete), so datagrams with made-up source
  addresses open no more of them: HAProxy's rule and its default
  (`tune.quic.fe.sec.retry-threshold`). A connection leaves the count
  when its handshake completes, or else when the endpoint lets go of it:
  at the idle timeout (30 s), or, if it closed or was closed before
  that, at the end of its closing or draining period (three PTOs: about
  3 s for a connection that never measured a round trip, 90 s at most),
  through which it is still held and still counted. An Initial that
  closes the connection it opens therefore opens no more of them than
  one that says nothing. Connections whose handshake is complete don't
  count, however many, so a busy endpoint asks nothing more of its new
  clients. A hundred datagrams every 30 s are enough to keep an endpoint
  asking: what that costs a new client is the Retry's round trip.
  A client that brings a token is not asked, by either rule: a token is
  proof of the address, which is all a Retry establishes. A NEW_TOKEN
  token proves the address alone (not the port), so it keeps a returning
  client clear of the threshold, for the one connection it is good for:
  a sender at a real address opens one connection past the threshold for
  each handshake it has completed or each Retry it has answered, and
  `h3_retry` and the threshold bound what forged addresses can open.
- **Limits a client can't move:** handshake (CRYPTO) data is kept out of
  order only within 64 KiB of what TLS has read (CRYPTO_BUFFER_EXCEEDED
  past that); a RESET_STREAM's final size counts against the stream's and
  the connection's flow control as the bytes would; an ACK Delay is taken
  as an hour at most and never as negative; a closed connection is kept
  for three probe timeouts and 90 s at most.
- **Connection IDs (RFC 9000 5.1):** a client gets up to four of ours, as many as its
  `active_connection_id_limit` lets it hold, and a new one for each it retires; we hold
  up to four of its, retiring what its Retire Prior To says.
- **A client that moves (RFC 9000 9):** a packet from a new address that is the client's
  newest and isn't only probing moves the connection there, whether the client chose to
  or a NAT rebound it. Until a PATH_CHALLENGE comes back answered, the address gets at
  most three times what it sent; three unanswered, a second apart, and the connection
  goes back to the last address it had proven. More than a new port starts congestion
  control, RTT and the path MTU search over, and a client that moved with a new
  connection ID of ours gets one of its own used in return. PATH_CHALLENGE and
  PATH_RESPONSE go in datagrams of their own, filled to 1200 bytes where the limit
  allows, an answer to where its challenge came from.
- **Several workers on one port:** each has its own socket (SO_REUSEPORT), and the first
  two bytes of its connection IDs name it. A classic BPF program on the group
  (`route_by_connection_id`, `SO_ATTACH_REUSEPORT_CBPF`) gives a short header packet,
  and a QUIC v1 Handshake packet, to the socket its ID names, so a client that moved
  reaches its connection, not the worker its new address hashes to. Every other packet
  goes by the hash of the addresses: a client's first Initial and its 0-RTT packets,
  whose ID is the client's own choice, and in QUIC v2, whose long header types have
  other codes (RFC 9369 3.2), Handshake packets too, which is the same worker for as
  long as the client has not moved, and it may not before the handshake is over. (The
  program reads the type as v1's whatever the version, so a v2 0-RTT packet goes by the
  first two bytes of an ID the client chose: to the hash's worker unless they happen to
  be a worker's number, and then it is dropped there, as 0-RTT is anywhere.) It needs
  no privileges.
- **Stateless reset (RFC 9000 10.3):** a short header packet for no connection here gets
  one, smaller than the packet (at most 43 bytes, at least 21), with a token derived
  from the connection ID under a key the workers share; every ID we give out comes with
  its token. A client's own reset ends the connection. Without the BPF program (macOS,
  or a kernel that refuses) several workers send none, since the packet may be another's.
  The key doesn't outlive the process, so clients of a restarted server aren't told.
- **Closing:** CONNECTION_CLOSE on an error, then draining; the idle
  timeout (30 s, or the client's if lower).
- **ECN (RFC 9000 13.4):** on Linux, how each datagram came marked is counted per packet
  number space and reported in ACK_ECN, and a packet marked CE is acknowledged at once.
  Our 1-RTT packets go out ECT(0): ten, then the rest once an acknowledgment shows the
  marks getting through; a client that doesn't report them, or reports too few, gets no
  more. More packets reported CE count as a congestion event. A new address tests again.

**Not implemented:** 0-RTT, a preferred address, GSO-like batching on macOS.

**Checked by:** `pixi run quic-check` (aioquic: the handshake, a 200 KB
stream, 50 streams at once; then HTTP/3 through a UDP proxy that drops 5%
of the datagrams both ways and delays another 5%: a 100 KB upload, four
300 KB downloads at once and 50 requests at once, every byte checked;
across key updates, the client's and the server's, which updates every 200
packets in this build (`-D QUIC_KEY_UPDATE_PACKETS=200`); 120
connections held at once, none asked for a Retry; a NEW_TOKEN
token taken back; a field section that doesn't decode, with its FIN;
path MTU discovery through the proxy on a 1500-byte
path (datagrams of 1472), one of 1400 (1395) and one of 1350 (no
raise); a graceful shutdown with a request in flight; then a
server with `h3_retry`: a Retry before the first connection, none with a
token back, one for a token presented a second time, one for a forged token,
and no connection for a forged Retry token; then the QUIC Interop Runner's
server (`tests/quic/interop`) over HTTP/0.9:
files, Retry, a resumed session, QUIC v2 from the start and chosen for a client that
started in v1; through a relay playing a NAT, a client rebound to
new ports during a transfer, with one worker and with four on one port, one that moves
with a new connection ID, Version Negotiation, stateless reset and ECN marks both ways),
and unit tests in `tests/quic/` (RFC 9000's and 9001's vectors,
tokens and the log of those presented, the endpoint's count of half-open
connections, with those that close before their handshake, and its Retries).

**The QUIC Interop Runner** (quic-interop/quic-interop-runner, run with
the image in `tests/quic/interop`), our server against six clients. The first run
(2026-11-09) found five faults, all fixed: Initial keys kept when a token had proven the
address; timeout probes during the handshake that were PINGs where the lost flight
should go again; 1-RTT packets read and acknowledged before the client's Finished; v2
chosen for clients that list v1 first; and, after the handshake, probes that were PINGs
where an unacknowledged response should go again. With those fixed:

| Client | Passed | Unsupported by the client | Failed |
|---|---|---|---|
| ngtcp2, neqo, aioquic | H DC LR C20 M S R 3 B U A L1 L2 C1 C2 6 V2 BP BA | Z E CM | none |
| quiche | H DC LR M S R 3 B A L1 L2 C1 C2 6 BP BA | C20 Z U E V2 CM | none |
| picoquic | H DC LR C20 M S R 3 B U A L2 C1 C2 6 V2 BP BA | Z E CM | L1 |
| quic-go | H DC LR C20 M S R 3 B U A L2 C2 6 BP BA | Z E V2 CM | L1 C1 |

(The runner's names: H handshake, DC transfer, LR longrtt, C20 chacha20, M multiplexing,
S retry, R resumption, 3 http3, B blackhole, U keyupdate, A amplificationlimit, L1/L2
handshake/transfer loss, C1/C2 handshake/transfer corruption, 6 ipv6, V2 QUIC v2, BP/BA
rebind-port/rebind-addr, Z 0-RTT, E ECN, CM connectionmigration.) The remaining failures
were the response lost every time at 30% loss while PINGs got through, fixed next.
The four loss and corruption tests again with that (50 connections each, 30% of packets
lost or corrupted, so a run can differ from the next): neqo, picoquic and aioquic passed
all four; quic-go, ngtcp2 and quiche one connection short in one test each (quic-go L1,
ngtcp2 L1, quiche C1). One of those showed a request sent with a lost Finished, read by
nobody: such packets are now kept until the Finished comes.
quiche's client keeps a file open per request: its container needs more than 1,024
descriptors for multiplexing.

## TLS 1.3 (RFC 8446), server side

- **The protocol is written in Mojo:** the handshake state machine, key
  schedule, and a record layer in the connection's own buffers. AWS-LC
  supplies the primitives only (AEADs, key exchange, signatures, HKDF,
  SHA-2, constant-time compares). No cryptography is written in Mojo.
- **TLS 1.3 only, deliberately.** Clients that can't speak it get a
  handshake failure, and there is nothing to downgrade to.
- **Suites,** in preference order: AES-128-GCM, ChaCha20-Poly1305,
  AES-256-GCM.
- **Key exchange:** X25519MLKEM768 (post-quantum hybrid, preferred), X25519,
  P-256. A HelloRetryRequest is sent only when no offered share is usable.
- **Certificates:** one chain per server, ECDSA P-256 or RSA, signing with
  RSA-PSS SHA-256/384/512, and RSA keys up to 8192 bits. Encrypted PEM keys
  are refused.
- **Certificate reload** (`HttpServer.reload_tls(cert_pem, key_pem)`): the
  chain and key are replaced while the server runs, HTTP/3's too. New
  handshakes present the new ones; connections already open, and
  handshakes already started, keep theirs. A pair that
  doesn't match (or a key of an unsupported kind) raises, and nothing
  changes. Each certificate is reference-counted: the config holds one
  reference, each handshake takes one at its first ClientHello (so a
  HelloRetryRequest doesn't change it) and drops it once its flight is
  signed, and the last to let go frees it. The swap is a pointer exchange
  under a spinlock, so workers never wait on more than that. Session
  tickets survive a reload.
- **Client certificates** (mutual TLS, RFC 8446 4.3.2, 4.4.2, 4.4.3):
  `start_tls(..., client_auth=ClientAuth.required(ca_pem))`, or
  `.optional(ca_pem)`. Over HTTP/1.1, HTTP/2 and HTTP/3 alike.
  - The flight has a CertificateRequest after EncryptedExtensions: an empty
    context, signature_algorithms (ECDSA P-256 with SHA-256, P-384 with
    SHA-384, RSA-PSS with SHA-256, -384 and -512), and
    certificate_authorities naming the roots (left out if they don't fit
    in 64 KB).
  - The client's chain (16 certificates at most, no extensions) is
    verified by AWS-LC against the roots given: the validity dates and
    the client-authentication purpose, no name. Its CertificateVerify
    ("TLS 1.3, client CertificateVerify") must use a scheme listed and fit
    its key (RSA of 2048 bits or more).
  - Alerts: no certificate when required, certificate_required (116);
    another CA's, unknown_ca (48); expired, certificate_expired (45); not
    for client authentication, unsupported_certificate (43); a bad
    signature, decrypt_error (51); a scheme not listed or not fit for the
    key, illegal_parameter (47); otherwise bad_certificate (42).
  - Optional means a client may send none; one it sends must verify.
  - The client's Finished (and so the resumption secret) covers its
    Certificate and CertificateVerify.
  - Over QUIC, the client's 1-RTT packets aren't processed until its
    Finished checks out (RFC 9001 5.7), so no request runs unauthenticated.
  - Handlers see the certificate with `Request.client_certificate()`
    ([APP-CONTRACT.md](APP-CONTRACT.md#client-certificates)).
- **ALPN** `h2` and `http/1.1`. SNI is acknowledged.
- **Resumption:**
  - One session ticket per connection, sent with the first response, sealed
    with XChaCha20-Poly1305 under a per-process key.
  - Tickets last 2 hours and die with the process.
  - Resumption is `psk_dhe_ke` only: there's a fresh key exchange every
    time.
  - A ticket from a session with a client certificate carries it (the
    DER, up to 8 KiB; a larger one gets no ticket), so the resumed session
    has the same identity; no CertificateRequest is sent when resuming
    (RFC 8446 4.3.2). Where certificates are required, a ticket without
    one isn't taken (the client gets a full handshake, which asks), nor is
    one whose certificate has expired since.
- **0-RTT is not accepted.** Early data is skipped up to 16 KiB, then the
  connection is refused.
- **KeyUpdate** is handled both ways. The server rekeys by itself before
  2^24 records (`TlsConfig.rekey_after`). A client's request for new keys
  is answered before the next application data. One answer waits at a
  time: a client that asks again before it has read the answer is
  answered by that one. While a send is waiting for room (a WebSocket
  handler's second task, say) the answer goes out under that send, behind
  the record that waited.
- **Dummy ChangeCipherSpecs** (compatibility mode) are dropped, however
  many, from the first ClientHello to the client's Finished, even inside a
  fragmented handshake message (RFC 8446 5).
- **Records that make no progress:** dummy CCSs, empty application data
  and KeyUpdates. At most 32 in a row are taken; the 33rd is refused
  (unexpected_message), so a peer can't keep a worker busy with them
  (CVE-2020-25648). This is BoringSSL's bound too.
- **The ClientHello** may be up to 128 KiB. After a fatal alert, the server
  half-closes and drains, so the peer can read the alert.

**Not implemented:**
- TLS 1.2 and earlier;
- post-handshake client authentication, revocation checks for client
  certificates, and reloading the client roots (they are fixed at start);
- `psk_ke` and external PSKs;
- 0-RTT;
- ECH, OCSP stapling and certificate compression;
- the P-384, P-521, X448 and FFDHE groups, AES-CCM, and EdDSA certificates;
- kTLS.

**Checked by:**
- `pixi run tlsfuzzer`: 37 TLS 1.3 scripts, about 2,100 probes, and
  against a server asking for client certificates
  (`tests/tls/mtls_server.mojo`, optional mode) `certificate-request`,
  `certificate-verify` (RSA-PSS) and `ecdsa-in-certificate-verify`
  (P-256 and P-384), 299 probes of malformed and mis-signed
  CertificateVerify messages among them. Probes for
  features left out on purpose are listed in
  `tests/tls/tlsfuzzer-expected.txt`, with three of
  `test-tls13-multiple-ccs-messages`, which expects a second dummy CCS to
  be refused, and one of `certificate-request`, which doesn't expect
  certificate_authorities. It also runs `tests/tls/rekey_check.py` (the server's own
  KeyUpdates) and `tests/tls/progress_check.py`, which checks the bound on
  records that make no progress: CCS runs, KeyUpdates and empty records,
  32 taken and the 33rd refused.
- `pixi run bogo`: BoringSSL's runner, 236 server tests passing; disabled
  ones are listed with reasons in `tests/tls/bogo/config.json`.
- `pixi run tls-interop`: 38 checks against OpenSSL, AWS-LC's `bssl` and
  curl.
- `pixi run mtls-check`: 59 checks of client certificates and reload, over
  HTTP/1.1, HTTP/2 and HTTP/3, against OpenSSL's `s_client` and
  `s_server`, Python's `ssl`, curl (LibreSSL) and aioquic: each mode, key
  kind and refusal with its alert, a chain through an intermediate, what
  the handler sees (against OpenSSL's printing and hashlib), resumption
  with the identity, reloads with connections open and 2,000 or more
  handshakes racing 40 reloads, and the outbound client's certificate;
  plain and under ASAN.
  `tests/tls/test_mtls.mojo` runs the same cases in memory.
- RFC 8448's traces, as test vectors in `tests/tls/`.

## TLS 1.3, client side

The outbound client's HTTPS: the same key schedule and record layer, a
client handshake of its own, and AWS-LC's X.509 checks. Its profile (TLS
1.3, X25519, ECDSA and RSA-PSS servers, KeyUpdate, close_notify, a client
certificate when asked) and checks are in [OUTBOUND.md](OUTBOUND.md#https).

## WebSockets (RFC 6455)

- **Over HTTP/1.1 (in cleartext and over TLS), HTTP/2 (RFC 8441) and
  HTTP/3 (RFC 9220).** Any async handler accepts with `res.websocket()`
  and `await ws.accept(protocol)`, or refuses by answering normally. The
  same handler serves all three ([below](#over-http2-and-http3-rfc-8441-rfc-9220)).
  - An invalid handshake gets a 400, or a 426 for a protocol version other
    than 13. Invalid includes a repeated key or version field, and an
    invalid subprotocol offer (a non-token, a repeat, more than 128).
  - The 101 carries the handler's fields and the chosen subprotocol, which
    must be one the client offered (compared exactly).
- **Messages:** text (checked as UTF-8) and binary. Fragments are joined,
  however many, up to `ws_max_message` (1 MiB by default). A message must
  arrive whole within `ws_message_timeout_ms` (30 s by default) of its first
  byte; control frames don't extend that, and an idle WebSocket may wait
  indefinitely. The room a message over 16 KiB took is given back when
  the handler asks for the next, so an idle WebSocket doesn't hold its
  largest message. Pings are answered, and pongs dropped. Over HTTP/1.1 a
  ping that arrives while 16 KiB of output waits for the client to read
  it is not answered (RFC 6455, 5.5.3: a pong need only answer the latest
  ping), so a client that sends pings without reading the pongs can't
  pile them up; the next ping after it reads is answered.
- **Sending:** one frame per message. A send over `ws_max_message`, or a
  ping over 125 bytes, is refused with nothing sent. Handlers can also send
  pings.
- **Protocol errors** close the connection:
  - 1002: unmasked or reserved frames, fragments out of order, oversized or
    fragmented control frames, invalid close codes;
  - 1007: invalid UTF-8;
  - 1008: a message too slow;
  - 1009: a message over the limit.
- **Closing.** The server echoes a peer’s close. When a handler returns,
  the server sends 1000 (1011 on handler failure) and waits up to two
  seconds for the peer. After a protocol error on HTTP/1.1, it sends the
  close frame and ends its side of the TCP connection immediately.
  Graceful shutdown sends 1001.

### Over HTTP/2 and HTTP/3 (RFC 8441, RFC 9220)

- **Offered always:** the server's SETTINGS carry
  SETTINGS_ENABLE_CONNECT_PROTOCOL = 1 on every HTTP/2 and HTTP/3
  connection. The server can't tell which routes take WebSockets (any
  async handler may accept, as over HTTP/1.1), and a route that doesn't
  answers as it would anything else. Browsers then open WebSockets on a
  connection they already have.
- **The handshake** is an extended CONNECT with `:protocol websocket`. The
  application sees the GET it stands for: method GET, `:path` as the
  target, `:authority` as Host, `is_websocket()` true. So routes and
  handlers are the HTTP/1.1 ones, unchanged; `is_http2()` and `is_http3()`
  tell the protocols apart.
  - `accept` answers 200 (not 101) with the handler's fields and the
    subprotocol, without Sec-WebSocket-Accept (the client sends no key).
  - Refused as over HTTP/1.1 (400; 426 for a version other than 13), and
    with a 400 when the client's side of the stream has already ended, or
    content came before the answer (a content-length, or DATA).
  - A 2xx answer made without `accept` becomes a 501, since a 2xx tells
    the client its WebSocket was accepted (RFC 9110, 9.3.6). Another
    `:protocol` gets a 501 too (RFC 9220, 3).
- **Frames** travel in DATA both ways, under the streams' flow control.
  - A send waits while 64 KiB (HTTP/2) or 256 KiB (HTTP/3) of its stream
    is unsent.
  - The client's frames are decoded behind the request head. The client's
    window reopens as they're decoded, and not while that much output
    waits, so a client that sends pings without reading the pongs is held
    to about a window of them.
  - An HTTP/2 stream whose window stays shut past `write_timeout_ms` is
    reset (CANCEL), and its sends return ERR_CLOSED: the rule for a
    response that flow control has stopped (HTTP/2's limits, above). A
    message larger than the client's window that the client then took,
    and silence after it, is not that.
- **The end:**
  - The client's END_STREAM (FIN) without a close is the end of input, as
    TCP's end is (1006). A reset ends it too.
  - When the handler returns, our close goes, then END_STREAM (FIN). Over
    HTTP/2 the stream then waits up to 2 s for the client's close or its
    END_STREAM. If the close comes while the client's side is still open,
    the stream is reset with NO_ERROR (RFC 9113, 8.1); if neither comes,
    with CANCEL (RFC 8441, 5). Over HTTP/3, what the client still sends is
    read and dropped until its FIN.
  - A graceful shutdown sends GOAWAY, then each WebSocket's 1001.
- **The response hook** sees status 200.

### Compression: permessage-deflate (RFC 7692)

Off by default; `ServerConfig.ws_deflate` turns it on. Handlers see
nothing different: messages arrive decoded and are coded as they're sent.
- **Negotiation.** `accept` takes the first permessage-deflate offer it
  can, across the Sec-WebSocket-Extensions fields, and answers it.
  - An offer with an unknown parameter, a repeated one, or an invalid
    value is declined, and the next one considered. Invalid values include
    a window outside 8-15, a leading zero, and a value on a
    no_context_takeover. Quoted values count as their contents.
  - The answer always carries server_no_context_takeover, which 7.1.1.1
    lets a server add unasked. Each message is coded on its own by the
    worker's coder, so a WebSocket holds no compressor state.
  - server_max_window_bits (8-15) is answered with the value offered, and
    the server's matches stay closer than 2^bits bytes.
  - client_no_context_takeover is agreed to when offered; the decoder then
    keeps no window.
  - client_max_window_bits isn't answered: the decoder keeps the full
    32 KiB window, which suits any client (7.2.2).
- **Receiving.** RSV1 on a data message's first frame marks it compressed.
  - RSV1 anywhere else closes with 1002: on a later fragment, on a control
    frame, or without the extension.
  - The payload is joined up to `ws_max_message`, and decoded once whole,
    up to `ws_max_message` again. Past that the decoder stops and the core
    closes with 1009, so a small payload can't make a large allocation.
  - A payload that isn't valid deflate closes with 1002, invalid UTF-8
    text with 1007.
  - A final block (BFINAL, 7.2.3.4) ends the message where it is, as
    zlib's decoders end it. An empty payload is an empty message.
  - Unless the client agreed to client_no_context_takeover, the decoder
    keeps the last 32 KiB of what its compressed messages decoded to. They
    are kept in a buffer of up to 64 KiB, so they move down once per 32 KiB
    or so.
- **Sending.** Text and binary messages are coded at level 1, ending in a
  sync flush whose 00 00 FF FF is dropped (7.2.1). A message that coding
  doesn't make smaller goes as it is, with RSV1 clear. Control frames are
  never compressed.
- **Cost.** A WebSocket whose client keeps its window holds 64 KiB for it.
  The room for a compressed payload goes back once it is decoded, if it
  is over 16 KiB (as a message's does when the handler asks for the next).
  Each worker has one coder and decoder, made with its first compressed
  response or message.

**Not implemented:**
- context takeover in the server's own coder (it always answers
  server_no_context_takeover), and extensions other than
  permessage-deflate;
- automatic heartbeats (handlers can send pings);
- the ASGI bridge serves WebSockets over HTTP/1.1 and HTTP/2, not HTTP/3
  (it doesn't serve HTTP/3 at all).

**Checked by:**
- `pixi run ws-check`: 63 raw-frame checks, in cleartext and over TLS, and
  under ASAN (among them a client that sends pings and reads nothing for
  a while, then reads again and is answered). 13 of them cover
  permessage-deflate, with Python's zlib as
  the client's coder: negotiation, windows kept and dropped, fragments,
  the RFC's examples, server_max_window_bits read back by a decoder that
  checks every distance, the 1009 limit, and protocol errors.
- The same `ws-check`, over HTTP/2 (h2c and ALPN h2), plain and under
  ASAN:
  - `tests/ws/ws_h2_check.py`: 25 checks with hyper-h2 (the `h2` package,
    pinned) as the HTTP/2 client. They cover the setting, the 200, echo of
    text and binary up to the limit, fragments and pings, subprotocols and
    fields, the request seen as a GET, refusals (400, 426, 501, malformed
    CONNECTs reset with PROTOCOL_ERROR, DATA before the answer), closes
    both ways and the stream's end after them, the 2 s wait then CANCEL,
    END_STREAM and RST_STREAM from the client, protocol errors (1002,
    1007, 1009), the message timeout (1008), six WebSockets and requests
    on one connection, flow control both ways with a 4 KiB client window,
    a ping flood held back, permessage-deflate, and the drain's 1001
    after GOAWAY.
  - `tests/ws/ws_h2_node.mjs`, when node is on PATH: 11 checks with
    Node's HTTP/2 client (nghttp2).
- Over HTTP/3: 16 checks in `pixi run quic-check` with aioquic (the
  setting, the 200, echo up to 300 KB, fragments and pings, closes both
  ways and FIN after them, 1002, refusals, five WebSockets beside ten
  requests), and 3 in its drain lane (the 1001 after GOAWAY), plain and
  under ASAN.
- The ASGI bridge over HTTP/2: `tests/asgi/h2_asgi_check.py`'s
  `h2.websocket.*` cases in `pixi run asgi-check` (echo with a
  subprotocol, the close reaching the application, the scope, a denial).
- `tests/ws/ws_interop.py` (`WS_INTEROP_PYTHON=... pixi run ws-check`):
  the `websockets` library's client, at its defaults and at every window
  size it can ask for.
- `pixi run ws-autobahn`: the Autobahn testsuite's 517 cases (2026-11-19):
  510 OK, 4 NON-STRICT, 3 INFORMATIONAL, none FAILED.
  - 12 and 13 (permessage-deflate, 216 cases): all OK.
  - 1 to 10 (301 cases): 294 OK. NON-STRICT is 6.4.1-4: invalid UTF-8 is
    found once the message is whole, not fragment by fragment.
    INFORMATIONAL is 7.1.6 and 7.13.1-2, close codes the server may
    choose. (9.3.1-3 and 9.4.1-3, 4 MiB in fragments of 64 to 1024 bytes,
    failed while a message was held to 4096 fragments; its size and its
    timeout bound it now.)
  - In the 117 cases where the server fails the connection (1002, 1007),
    it ends its side of the TCP connection as soon as its close frame is
    out, and drops what still arrives until the client closes. Autobahn
    judges every close OK.
- `pixi run proto-fuzz`'s `inflate-message` and `message-roundtrip`
  targets, under ASAN.
- `tests/http/test_websocket.mojo` (with the offer parser and a compressed
  session), `tests/compress/test_permessage_deflate.mojo` (the codec), and
  the soak.

## Response trailers

`Response.trailer(name, value)` adds a field sent after the body, up to
the response's end (after a streamed body's sends too):
- **HTTP/2 and HTTP/3:** a HEADERS frame after the last DATA, which ends
  the stream (with no body: the head, then the trailers). A response with
  trailers declares no content-length: it ends where its stream does, as
  over HTTP/1.1 it ends with its chunks.
- **HTTP/1.1:** in the last chunk. A buffered body with trailers is sent
  chunked, as one chunk; one with a declared length, HTTP/1.0 and HEAD
  drop them.
- **Refused:** what `header` refuses, and the fields that describe or
  route the content (Content-Type, Content-Encoding, Content-Range,
  Host), which RFC 9110 6.5.1 keeps out of trailers.

Checked by `pixi run h2-check` (curl reads them over HTTP/2 and
HTTP/1.1) and `pixi run quic-check` (aioquic over HTTP/3).

## gRPC over HTTP/2

`mojo_http.grpc`: unary and streaming calls on the server's routes, one
route a method (`POST /package.Service/Method`), with no generated code.
- **`GrpcCall(req, res)`** (unary) checks `application/grpc` (else HTTP
  415) and takes the request's one message, at most 4 MiB
  (RESOURCE_EXHAUSTED), whole (INTERNAL otherwise). `reply` frames the
  answer and puts `grpc-status: 0` in the trailers; `fail(code, message)`
  answers Trailers-Only, the message %-encoded. An unrouted method is
  HTTP 404, which clients read as UNIMPLEMENTED.
- **`GrpcStream(req, res)`** (server, client and bidirectional streaming,
  in an `async def` handler): `await call.recv()` gives the client's
  messages as they arrive (1 a message, 0 the last was sent, negative
  when the client went away or its messages were wrong, which fails the
  call), `await call.send(w)` frames and sends a reply, `finish()` or
  `fail(code, message)` puts the status in the trailers.
- **Compression:** request messages coded with gzip or deflate (zlib's
  format, its Adler-32 checked) are decoded, by this repository's
  inflater. A client whose request has `grpc-encoding` or
  `grpc-accept-encoding` (gRPC's own clients all send the second) is told
  `grpc-accept-encoding: identity,deflate,gzip`; one that mentions neither
  gets a reply without it. Another coding
  is UNIMPLEMENTED, a compressed flag without one INTERNAL. Replies are
  coded as the request was, when the client takes that back (its
  `grpc-accept-encoding` lists it, or it lists none), as grpc-go's
  servers answer; `compress_replies("gzip" | "deflate" | "identity")`
  chooses otherwise. A reply under 64 bytes, or one no smaller coded, goes
  as it is (flag 0). The coder is the worker's (`Compress`'s).
- **Deadlines:** `grpc-timeout` is the call's deadline (`deadline_ns`,
  `expired`). In an async handler the server keeps it: when it passes,
  the call is answered DEADLINE_EXCEEDED there and then (Trailers-Only,
  or in the trailers after what a stream had sent) and the handler's
  task is cancelled, so whatever it waits on returns and it unwinds;
  what it replies afterwards is dropped. Until then the request's
  context carries the deadline (`req.context().deadline_ns()`): its
  sleeps end there, and an outbound call made through it is capped by
  it. A synchronous handler can't be stopped: its reply after the
  deadline is DEADLINE_EXCEEDED.
- **Protocol Buffers' wire format** (`ProtoReader`, `ProtoWriter`):
  varints, zigzag, the fixed widths, floats, length-delimited fields,
  nested messages and packed repeated fields (`ProtoPacked`); groups and
  malformed input refused. `bytes`, `text` and `packed` give nothing for
  a field that isn't length-delimited, whatever a message sends where a
  string was expected. The typed writers follow proto3's implicit
  presence (zero values left out).
- **Code from a `.proto` file:** `python3 tools/proto_to_mojo.py
  greeter.proto -o greeter_pb.mojo` (proto3; plain Python, nothing to
  install).
  - **A struct per message,** with `write`, `encode` and `parse`: every
    scalar type, strings (checked as UTF-8), bytes, enums (as `Int`, with
    constants), nested messages and enums, `repeated` (packed, and read
    either way), `optional` and message fields with their presence
    (`has_name`), `oneof` (`which_name`), and maps (a `Dict`). Fields a
    message doesn't know are kept and written back. `parse` refuses what
    isn't a message of its kind, and nesting past 64 deep. A message that
    holds itself, directly or through others, has that field as its
    bytes: a Mojo struct can't contain itself.
  - **A trait per service,** and `add_greeter[Impl](router)`: each `rpc`
    is a method that takes the request (a stream's `GrpcStream`) and
    returns a gRPC status. Its handler parses the request, calls the
    method and writes the reply; a request that doesn't parse is
    INTERNAL, one past the server's `max_body` RESOURCE_EXHAUSTED.

    ```mojo
    struct Greeter(GreeterService):
        @staticmethod
        @always_inline
        async def say_hello(request: HelloRequest, mut reply: HelloReply, mut call: GrpcCall) -> Int:
            reply.message = String("Hello, ", request.name)
            return GRPC_OK
    ```

    The methods are `@always_inline async def`s.
  - **Not generated for:** proto2, imports, groups, extensions (each
    reported).
- **Over HTTP/2** in cleartext (prior knowledge) and TLS, and over
  HTTP/3.

- **A client** (`GrpcChannel`, client.mojo), on the HTTP/2 client
  ([OUTBOUND.md](OUTBOUND.md)): a handle any worker calls through, each
  with its own connections (`http://` with prior knowledge, `https://`
  by ALPN `h2`).
  - `await channel.unary(path, message, deadline_ns)` gives the reply
    (`GrpcReply`), or fails with the call's status: `ERR_GRPC + status`
    as the outcome's code (`grpc_status` takes it back out), the
    server's message, %-decoded, as its text.
  - `channel.call(path, deadline_ns)` is a streaming call
    (`GrpcClientCall`): `metadata(name, value)` before anything is sent
    (False, and nothing added, for a name that isn't the caller's to set:
    one beginning `:` or `grpc-`, `te`, `content-type` and the other
    fields HTTP/2 and gRPC use themselves, or bytes a field can't hold),
    `await send(message)`, `finish()`, `await recv()` (1: a message; 0: over
    with OK; -1: over with `status()`), `header` and `trailer` for the
    server's metadata. Sending and receiving don't wait for each other.
    A call dropped before it is over is cancelled (RST_STREAM), so the
    server's handler is told.
  - A deadline is absolute; it goes as `grpc-timeout`, and every wait
    here keeps it too (DEADLINE_EXCEEDED). A server that can't be
    reached is UNAVAILABLE; an answer that isn't gRPC's takes the status
    gRPC's mapping gives its HTTP status.
  - From a `.proto` file the generator also makes a service's client
    (`GreeterClient(channel)`): a unary method takes the request struct
    and gives the reply's (`TaskOutcome[HelloReply]`), a streaming one
    gives the call.
  - Compression: a server's gzip- or deflate-coded messages are read
    (the client says it takes both), decoded within `max_message`. Ours
    go as they are unless the channel's `compress` or a call's
    `compress(...)` names gzip or deflate; then the call says so and each
    message of 64 bytes or more that codes smaller goes coded. A coded
    message in a coding the client doesn't read, or that doesn't decode,
    fails the call (INTERNAL).
  - No retries, no balancing over several addresses, no keepalive pings.

**Not implemented:** reflection.

**Checked by:** `pixi run h2-check`, with gRPC's own client (grpcio, its C
core): sums, zero and negative values, an error and its message,
metadata, a 100 KB echo, an unrouted method, 200 calls at once on one
channel, requests compressed with gzip and deflate, a deadline as the
server sees it, server streaming (2,000 replies), client streaming (with
gzip), bidirectional (50 messages, and 20 calls side by side), a stream a
client's deadline cuts short; over h2c and TLS, plain and under ASAN;
through curl, the replies' coding as sent (gzip and deflate back for
coded requests, a handler's choice, a client that takes none, a short
reply), and the server keeping a deadline itself (curl sends
`grpc-timeout` and has none of its own): a unary call and a stream that
would run five seconds answered DEADLINE_EXCEEDED when their time is up,
their handlers stopped there, calls within their deadline untouched;
`tests/grpc/test_proto.mojo`.
Over HTTP/3, `pixi run h3-grpc-ws-check` (aioquic): a unary call, the
same deadline checks, both ways at once, and a cancelled call.
`pixi run grpc-codegen-check`: `tests/grpc/codegen/kitchen.proto` (every
kind of field, a service with each kind of method) through
`tools/proto_to_mojo.py`, served, and called with the Python that
grpcio-tools (protoc) generates from the same file: every field at its
edges, presence, maps, a message inside itself, 300 messages made at
random and 200 calls at once all come back equal; a packed field sent
unpacked and the reverse; unknown fields kept; six kinds of bytes that
aren't a message, and eighty levels of nesting, refused; a status with
its message, each kind of stream, deadlines; and what the generator
refuses. Then the generated client (`tests/grpc/codegen/kitchen_client.mojo`)
calls that server, and grpcio's own: a unary call, a status and its
message, each kind of stream (both ways with each message answered
before the next is sent), deadlines kept and sent, an unknown method, a
stream cut by its deadline, 600 KB each way, 200 calls at once, a server
that isn't there; and to grpcio's, a megabyte each way, metadata there
and back, and a dropped call reaching the handler.
To grpcio's the lane has it gzip every reply, so all of that is read
back coded, and a second channel sends its requests gzip-coded.
`tests/grpc/test_client.mojo`: a channel over TLS (ALPN `h2`), answers
that aren't gRPC's, a task cancelled while its call waits (the server's
handler stopped), a closed channel; messages gzip- and deflate-coded
both ways, a short one left as it is, a call's own choice, and replies
in a coding the client doesn't read, or that don't decode, refused.
Plain and under ASAN.

## PostgreSQL (protocol 3.0), client side

`mojo_http.pg`: `Postgres(url)` is a handle any worker queries through;
each worker opens its own connections as queries need them, up to
`max_conns`. The URL's user, password and database are percent-decoded;
a NUL (`%00`) in the user, the database, the application name or a
config's host is refused when the handle is made (it raises), since in
the startup message it would end the value and begin another parameter.
- **Authentication:** trust, cleartext, md5 and SCRAM-SHA-256 (RFC 5802
  and 7677; the server's signature checked, and an AuthenticationOk that
  skips it refused). The password as its UTF-8 bytes, no SASLprep.
  PBKDF2, HMAC and the hashes are AWS-LC's. Each request is answered
  once, in order: a second request for a password or for SCRAM, a second
  continuation, or SCRAM's result before its turn ends the connection
  (`ERR_PG_PROTOCOL`), so PBKDF2 runs once for a connection and a server
  that began SCRAM or md5 isn't then given the password in the clear.
  (One that asks for it in the clear to begin with is given it, as by
  libpq without `require_auth`.) Until AuthenticationOk the server may
  send an authentication request, an error or the protocol it speaks,
  and nothing else, as libpq has it: a ReadyForQuery, a parameter or key
  data before it ends the connection (`ERR_PG_PROTOCOL`), so a session
  never begins with a SCRAM exchange left unfinished; so does another
  authentication request after it.
- **Statements:** the extended protocol, each query its own Sync. A
  statement is prepared once per connection the first time it runs there
  (Parse and Describe ride ahead of its Bind), keyed by its SQL, up to
  `statement_cache` per worker; past that it runs unnamed. A failed
  Parse is retried next time; `26000` and `0A000` (the session lost the
  statement, or its plan's shape changed) prepare it again.
- **Pipelining:** a query goes to the connection with the fewest
  outstanding; what's queued goes out in one write, and the results come
  back in order. The pool grows while every connection is busy, up to
  four connecting at once. A server out of slots (`53300`) lowers the
  worker's cap to the connections it has open (one at least) for 15 s
  (`LIMIT_HOLD_NS`); then `max_conns` is the cap again, looked at when
  the next query arrives, and a server still full refuses the next
  connection and lowers it for another 15 s. The refusal comes before
  anything about the server is authenticated, so it is not kept for
  good. `Postgres.limit()` is the calling worker's cap now.
- **Reconnecting:** a connection that fails (the lookup, the connect,
  TLS, the startup, the login) or is lost once it was up is replaced at
  once the first time: a server that restarts, or closes an idle
  connection, costs no wait. When the one after fails too, with no query
  answered in between, the next is begun 100 ms later (`RETRY_NS`), then
  200 ms, doubling up to 5 s (`RETRY_MAX_NS`), and one at a time rather
  than four. The queries that need that connection are queued on it and
  wait with it, each until its own deadline; if it then fails before it
  was ever ready and no other is up, they fail with its error, as they
  did. A query answered by a connection made since the last failure
  ends the waiting. Connections lost together count as one failure. So
  a server that takes connections and ends each (or refuses each) is
  asked again a handful of times in a query's deadline, where it was
  asked as fast as it answered; and with the database down, a query may
  wait up to 5 s for the attempt that fails it, or that finds the server
  back. A transaction's connection (`begin`) waits the same way; a
  listener's keeps its own time, once a second.
- **Transactions:** a `Batch` of statements, each with its parameters,
  run by `transaction` as one pipeline under a single Sync, which the
  server runs as one implicit transaction: all commit (`BatchRows`, one
  `Rows` each), or the first failure rolls back the rest, its error
  naming the statement after the SQLSTATE (`23505 statement 2 of 3:
  ...`). A success has a result for every statement: a server that ends
  the transaction with fewer and no error, or sends more, ends the
  connection (`ERR_PG_PROTOCOL`), and `BatchRows.tag(i)` and `take(i)`
  give no tag and no rows for a statement the batch didn't have. No
  connection is set aside: it pipelines with other queries. Not
  interactive (a statement can't use an earlier one's result: for that,
  the next entry); no BEGIN or COMMIT inside, nor statements barred from
  transaction blocks. Parsed unnamed, not cached.
- **Interactive transactions:** `begin()` (or `begin("ISOLATION LEVEL
  SERIALIZABLE")`) sets one of the worker's connections aside, runs BEGIN
  there and gives a `Transaction`: `query`, then `commit` or `rollback`,
  each statement its own Sync on that connection, so the program can
  decide the next from what the last returned.
  - A statement the server refuses fails the transaction as PostgreSQL
    has it: later ones are refused (`25P02`), and `commit` rolls back and
    fails with `25P02`.
  - Dropped before `commit` or `rollback` (an early return, an error, its
    task cancelled, its client gone), it is rolled back: a ROLLBACK nobody
    waits for goes behind whatever it has outstanding, and the connection
    is the pool's again once that is answered with the session idle. A
    cancelled task's later statements, its COMMIT included, aren't sent.
    A connection that doesn't come back within 30 s is closed.
  - A connection lost mid-transaction fails its statements with
    `ERR_PG_LOST`, a COMMIT on its way too (it may or may not have
    committed).
  - Transactions hold at most all but one of a worker's connections (the
    only one, where `max_conns` is 1); the next `begin` waits its turn
    until its deadline. With every connection held, the pool's queries
    wait for one to come back. A connection taken from the pool finishes
    what it had outstanding first.
  - A transaction is its worker's, like a listener. `SET` (as against
    `SET LOCAL`) stays on the connection after it returns to the pool.
- **Text both ways:** parameters as the server would read them in SQL,
  results as it writes them (`Rows.text`, `int`, `float`, `bool`,
  `is_null`, column names and type OIDs). A cell the result doesn't
  have (a row past the last, a column past those the server described)
  reads as NULL, as libpq's `PQgetvalue` does: how many columns there
  are is the server's to say, `Rows.column_count()` the application's
  to check where it matters. A row comes after its statement's one
  description: a row without one, or a second description, ends the
  connection (`ERR_PG_PROTOCOL`).
- **Failures:** a server error is `ERR_PG` with `SQLSTATE message`
  (`sqlstate` takes the code out, or gives "" for a code that isn't
  five digits or upper-case letters; an error's fields are text, with
  U+FFFD where the server's bytes weren't UTF-8); a connection lost mid-query fails what
  it had sent (`ERR_PG_LOST`) and moves the rest (to a connection that
  is up, else to a new one: "Reconnecting", above); a query given up on
  (its deadline, 30 s by default, or its task cancelled) still runs, its
  result dropped. Results past `max_result` (64 MiB) are refused.
- **Sizes:** what one message may be goes by where the connection is.
  Before the session is ready, when nothing about the server is
  authenticated, libpq's bounds: 2,000 bytes for an authentication
  request or a protocol negotiation, 30,000 for anything else (an error,
  a parameter, a notice), the length's own four bytes counted. Once
  AuthenticationOk has come, a notice or an error goes by the session's
  limit, as in libpq: a server's warning at login (a role's setting it
  can't apply), or a pooler's error, may be longer, and its text is
  kept. After, `max_result` and 1 MiB. A message that announces more ends the
  connection when its length is read (`ERR_PG_PROTOCOL`), and no room is
  made for it; so does a transaction answered with more results than it
  has statements (or with fewer and no error), and a row with more or
  fewer columns than its statement's description gave (the one kept for
  a prepared statement
  included): `rows.text(r, c)` is within the row for every described `c`.
- **Shutdown:** a graceful stop closes each connection once idle; `stop`
  at once; `close()` the calling worker's.
- **TLS** as libpq's `sslmode`: `prefer` asks for it (SSLRequest) and
  goes on in plain text if the server says no; `require` insists,
  unverified (the chain checked if `sslrootcert` is given); `verify-ca`
  checks the chain, `verify-full` the chain and the host; `disable` and
  `allow` don't ask.
  - **With no `sslmode` given** it goes by where the database is, which
    is where the driver leaves libpq's default. On this machine (a
    loopback address) it is `prefer`. Anywhere else it is `verify-full`: a
    server that declines TLS, or whose certificate this machine doesn't
    trust for its name, is refused before the startup message, so before
    any password. Going without TLS or without the check is for the URL
    to say (`sslmode=disable`, `prefer`, `require`).
  - TLS 1.3 with ALPN `postgresql`,
  through the outbound client's sessions; roots from `sslrootcert`, else
  the system's. Bytes after the server's `S` are refused (plain text
  slipped in ahead of the handshake).

- **LISTEN/NOTIFY:** `listen(channels)` gives a `Listener` with a
  connection of its own on the calling worker, outside the pool (LISTEN
  is the session's), which runs `LISTEN "channel"` (the name quoted as an
  identifier) for each once it's up. `await l.next(deadline)` takes the
  next notification (1: `channel`, `payload`, the sender's `pid`), or 0
  at the deadline, `ERR_PG_LOST` once after the connection went (it
  listens again on a new one, at most once a second; what was sent
  meanwhile is lost), `ERR_PG` once a LISTEN failed, `ERR_CLOSED`. Up to
  `max_pending` (10,000) wait, the oldest dropped past that and its
  bytes given back (the bound counts notifications; one is under 8 KB).
  Dropping the handle closes its connection. `notify(channel, payload)` is
  `SELECT pg_notify($1, $2)` on the pool.

**Not implemented:** direct TLS (`sslnegotiation=direct`), Unix sockets,
COPY, binary formats, cancel requests (a statement given up on runs to its
end on the server).

**Checked by:** `pixi run pg-check` (postgres:18 in Docker: every
password method and their failures, types, errors that leave the
connection usable, a deadline, 50,000 rows, DML, 500 queries at once over
four connections, transactions (committed together; a unique violation
and a syntax error each rolling back what came before; none; 50 beside 50
queries on two connections, each counted once), interactive transactions
(what one wrote seen by its own statements and not by the pool's until
COMMIT; ROLLBACK; a mode for BEGIN; a statement decided from an earlier
one's row; a failed statement, the next refused, COMMIT rolling back; one
dropped, one whose task was cancelled inside a statement and one whose
backend was terminated, each leaving nothing behind and the next
transaction served; 40 read-then-write transactions on one row beside 40
queries, each counted once; a pool of one connection, its queries waiting
for the transaction; a second `begin` to its deadline and a third to the
first one's end; a handler's transaction whose client leaves
mid-statement), LISTEN/NOTIFY (50 in
order with the sender's pid, a deadline, a name that needs quoting, the
listening backend terminated and the listener back, closing, the inbox's
bound), handlers on two workers and a graceful shutdown; and a
second server with ssl=on: require, prefer, verify-ca, verify-full and an
unknown root refused, require refused by the plain server, the server's
own view of the TLS, 500 queries at once over it; both servers again by
their containers' own addresses, as databases on another machine: with no
sslmode given, the plain one refused and the other refused for its
certificate, each accepted once the URL says how; also under ASAN);
`tests/pg/test_wire.mojo` (the messages, SCRAM against RFC 7677's
example, the mode with none given, and which addresses are this
machine's, a listener's inbox holding what waits while 4,900 of
5,000 are dropped, and a NUL in a startup parameter refused); `tests/pg/test_peer.mojo` (a server on loopback that says
what one shouldn't: authentication requests repeated and out of order,
messages at and past each size, ten results for two statements, rows
of one, three and no columns where two were described).

## Redis (RESP2), client side

`mojo_http.redis`: `Redis(url)` is a handle any worker sends commands
through, built as the PostgreSQL client is: each worker opens its own
connections as commands need them, up to `max_conns` (4), and pipelines
what's queued on each.
- **Commands:** `run(Cmd(...))` for any; `get`, `set` (with a time to
  live), `delete`; `send` runs one without waiting for its reply.
- **Replies:** status, integer, bulk string, nil and arrays (nested), as
  `Reply`. An error reply is a failed outcome (`ERR_REDIS`, its text),
  and the connection carries on. A reply that can't be one drops the
  connection (`ERR_REDIS_PROTOCOL`): a number outside 64 bits and a bulk
  string announced past 512 MiB (Redis's own limit) among them. So does
  one past `max_reply` (64 MiB, `ERR_REDIS_LIMIT`).
- **Connections:** `AUTH` (with or without a user) and `SELECT` from the
  URL (`redis://user:password@host:port/db`) before anything else; a
  failure there fails what was queued on it (`ERR_REDIS_AUTH`).
- **Failures:** a connection lost fails what it had sent
  (`ERR_REDIS_LOST`) and moves the rest; deadlines (30 s by default) and
  cancellation as for PostgreSQL.
- **TLS:** `rediss://`, TLS 1.3 by the outbound client's sessions (no
  ALPN): the certificate verified against the system's roots or
  `?ca_file=`'s, for the host; `?verify=ca` checks the chain only,
  `?verify=none` nothing (encrypted, to whoever answers). A refused
  handshake fails what was queued as a connection that never was
  (`ERR_REDIS_CONNECT`). A client certificate (`?cert_file=&key_file=`)
  for a server that asks.
- **Pub/sub:** `subscribe(channels)` and `psubscribe(patterns)` give a
  `Subscription` with a connection of its own on the calling worker,
  outside the pool (a subscribed connection takes no other commands): it
  begins as any (AUTH, SELECT), then subscribes; what it's pushed is kept,
  confirmations dropped. `await sub.next(deadline)` takes the next
  message (1: `channel`, `pattern`, `payload`, until the next call), or 0
  at the deadline, `ERR_REDIS_LOST` once after the connection went (it
  subscribes again on a new one, at most once a second; what was
  published meanwhile is lost), `ERR_CLOSED`. Up to `max_pending` wait
  (10,000), the oldest dropped past that (`dropped`) and its bytes given
  back. The bound counts messages, not bytes: one may be as large as
  `max_reply`, so a subscription to large messages wants a smaller
  `max_pending`. Dropping the
  handle closes its connection. `publish(channel, message)` is PUBLISH on
  the pool.

- **Transactions:** `redis.multi()` gives a `RedisTransaction`: `add`
  queues a command in it, and `await tx.exec()` sends `MULTI`, the
  commands and `EXEC` as one piece (nothing of another task's comes
  between them, even on a shared connection) and gives the array of
  their replies. A command that fails while running is an error element,
  and the rest run, as Redis does it; one Redis refuses to queue fails
  the `EXEC` (`ERR_REDIS`, with both reasons) and nothing runs.
  `await tx.watch(key)` is optimistic locking: from the first one the
  transaction has a connection of its own (apart from the pool, kept
  for the next, at most `max_conns` held at once on a worker; a `watch`
  past that waits its turn, within its deadline), `tx.run(cmd)` reads on
  it, and `exec` fails with `ERR_REDIS_CHANGED`, nothing run, if a
  watched key changed. Dropped or `discard()`ed before `exec`, it runs
  nothing and its watches are forgotten. Its connection lost before
  `EXEC` went out: nothing ran (`ERR_REDIS_LOST` says so); after, it may
  have.

**Not implemented:** RESP3, cluster and sentinel.

**Checked by:** `pixi run redis-check` (redis:7 in Docker, open, with a
password, and over TLS only: every reply type, an error, a time to live, a
deadline, 500 commands at once, AUTH and SELECT, handlers on two workers;
pub/sub: 100 messages in order, a deadline, 100 KB, a pattern, both
subscriptions' connections killed (`CLIENT KILL TYPE pubsub`) and back,
closing, the inbox's bound;
transactions: a batch as one, a command that fails while running, one
Redis won't queue, `WATCH` with the key unchanged and changed, a
transaction dropped and one discarded, its connection killed before
`EXEC`, a `WATCH` whose deadline passes waiting its turn, 50 tasks
raising one counter by watching it, 200 batches among 200 single commands
on one connection with none split;
TLS verified for its chain, unverified, refused for its name and for an
unknown root, 500 commands at once over it; also under ASAN);
`tests/redis/test_resp.mojo` (commands, replies and their lengths,
numbers at the ends of their range, a reply of 20,000 elements measured
as it arrives without going back over any, and a subscription's inbox holding
what waits while 4,900 of 5,000 are dropped).

## A process-wide cache

`mojo_http.cache.MemoryCache`: byte values with a time to live, one cache
for the process, shared by every worker. 64 shards, each behind a spin
lock held only to look up, copy or replace an entry. `get` copies the
value out. A `remove` is seen by every worker's next `get`, as a cache in
front of a database needs when a write and the next read land on
different workers. `max_entries` bounds the entries (a 64th of it to a
shard), not their bytes: where a key or a value comes from a request,
bound its size before it is set. A new key in a full shard takes the
place of one of eight entries looked at there, as Redis's sampling does:
one whose time is up, or else the one set longest ago (setting a key
again makes it new). A set therefore costs the same in a cache of any
size, and what goes is among the oldest, not always the very oldest.
Which shard a key falls in depends on a number drawn when the cache is
made, so keys can't be picked from outside to fill one shard. **Checked
by:** `tests/cache/test_memory.mojo` (the entries looked at for a new key
in a full cache, the expired going before the fresh and the oldest before
the newer, keys chosen for one shard of an unkeyed hash, four threads at
once on the same keys).

## Reverse proxy (an upstream)

`Upstream(url)` forwards requests from an async handler
(`await up.forward(req, res)`) to an HTTP/1.1 server, over each
worker's pool of pipelined connections, as the PostgreSQL client pools.
- **Up:** the method, and the target in origin-form (an absolute-form
  target's path and query: its authority is not sent, since the upstream
  would take its host from it over Host); the fields less the hop-by-hop
  ones (and the fields `Connection` names) and Expect; the client's Host (or the
  upstream's: `preserve_host`); `X-Forwarded-For` appended,
  `X-Forwarded-Host`, `X-Forwarded-Proto` if configured; the body, with
  its length.
- **Down:** the status, the fields less the hop-by-hop ones and Date, the
  body (chunked decoded); a HEAD keeps the upstream's length.
- **Not forwarded:** a CONNECT, which asks for a tunnel: 501.
- **Bodies as they come.** What is short and all there goes whole, over
  the pool. The rest is passed on a piece at a time, the piece in hand
  all that is held, so the slower side sets the pace:
  - **a response** longer than `stream_over_bytes` (1 MiB), or with no length and
    paused part way for `stream_after_ms` (10 ms; at once for
    `text/event-stream` or `X-Accel-Buffering: no`): the handler's task
    reads the upstream connection itself, sending each piece to its
    client before reading the next. The connection is outside `max_conns`
    meanwhile, what was queued behind it goes elsewhere, and it returns
    to the pool at the body's end;
  - **a request** whose body isn't here yet and is longer than `stream_over_bytes`
    or has no length: on a connection of its own, through the outbound
    client's transport, each piece written to the upstream before the
    next is read from the client; its response comes back the same way.
    Not pipelined, not retried; a group gives it to one member.
  - **Either side leaving ends the other.** A client that goes away
    closes the upstream connection. An upstream that breaks off, or
    sends nothing for `stream_idle_ms` (60 s), cuts the client's response
    short: the deadline is for the response's head, the idle limit for
    what follows.
- **Failures:** a lost connection sends its idempotent requests again,
  once, and fails the rest with 502; an unreachable upstream is 502, a
  late one 504. `Connection: close` from the upstream sends what was
  queued behind it elsewhere.
- **A client that goes away** while its request is with the upstream
  closes that upstream connection, if the request has it to itself: the
  upstream's handler is cancelled as if the client had been its own (a
  transaction it holds open is rolled back). With other requests
  pipelined on the connection it is left to answer them, and the answer
  nobody waits for is read and dropped.

An `https://` upstream is reached over TLS 1.3 (ALPN http/1.1, SNI) by
the outbound client's sessions, verified against the system's roots or
`UpstreamConfig.ca_file`'s, for its host (`verify`: VERIFY_CA the chain
only, VERIFY_NONE nothing), with a client certificate if the upstream
asks (`cert_file`, `key_file`); a failed handshake is a 502.

**Several servers** (`Upstreams(urls)`, or from configured `Upstream`s):
each request goes to the member with the fewest requests in flight on
this worker, the scan starting at a member that turns with each request,
so ties go round. A member that can't be reached (its lookup, connect or
handshake failed, nothing sent, none of its connections up) is down on
that worker for 5 s (`DOWN_NS`), passed over while another is up, and
the request goes on to the next member, whatever its method; afterwards
it's tried again (passive health). A request sent and then lost or
answered late stays 502 or 504; one deadline covers every member tried.

- **WebSockets** are carried by their messages, so a client's over
  HTTP/1.1, HTTP/2 (RFC 8441) or HTTP/3 reaches an HTTP/1.1 upstream the
  same way. The upstream is asked first (the WebSocket client:
  [OUTBOUND.md](OUTBOUND.md)), with the subprotocols the client offered
  and the fields any forwarded request has. If it switches, the client's
  handshake is answered with the subprotocol it chose, and two tasks pass
  messages, one each way, each sent before the next is taken. A close
  crosses with its code and reason; a side that vanishes closes the other
  (1001 to the upstream, 1011 to the client). An upstream that answers
  some other way (a 403, a page) has that response passed on. Messages
  from the upstream are bounded by `UpstreamConfig.ws_max_message`
  (16 MiB), the client's by `ServerConfig.ws_max_message`.
  permessage-deflate is the client's side's only.

- **HTTP/2 upstreams** (`Upstream(url, http2=True)`,
  `UpstreamConfig.http2`), which is what a gRPC server is. Every request
  is a stream on the worker's HTTP/2 connections to the upstream (the
  client in [OUTBOUND.md](OUTBOUND.md): prior knowledge in cleartext,
  ALPN `h2` over TLS; one connection until it carries all the streams
  its peer allows, then another, `max_conns` at most).
  - **Both ways at once.** One task reads the request's body from the
    client and writes it to the stream, a piece written before the next
    is read; the handler's own reads the response and sends it on, a
    piece sent before the next is taken. Neither waits for the other, so
    a response may begin, or end, while the request's body is still
    going: gRPC's client-streaming and bidirectional calls pass as they
    are. A slow reader on either side holds the other's sender back
    through the stream's window.
  - **The head goes on as it arrives**, when more is to come, so a
    client has a call's first fields (or an event stream's) while it
    waits. A response that is its fields and nothing else stays one
    frame, as a gRPC status sent alone must.
  - **Trailers are passed on as trailers**, so `grpc-status` arrives
    where its client looks for it; the client's `te: trailers` is kept.
  - **Ends.** A client that leaves, or whose body breaks off, resets its
    stream (the upstream's handler is cancelled, as for a deadline the
    client gave up on). An upstream that resets the stream cuts the
    client's response short, or is a 502 if none of it had come. An
    upstream that can't be reached is a 502 (UNAVAILABLE to a gRPC
    client).
  - **Two clocks.** The response's head is due by the deadline `forward`
    was given (absolute: a 504 the moment it passes); with none given,
    30 s after the request's body has gone, so an upload isn't late for
    being long. And the exchange may not stand still for longer than
    `stream_idle_ms`: a response with nothing to say is waited for while
    the request's body is still going up, and cut once neither has moved
    for that long. A call that may be silent both ways for longer (a
    long-lived gRPC stream with no keepalive messages) needs the limit
    raised, or 0 for none.
  - Nothing is held whole, retried or pipelined. A group's members speak
    one protocol, all HTTP/2 or none. A WebSocket to such an upstream is
    still asked for over HTTP/1.1.

**Not implemented:** other upgrades, active health checks, weights; an
HTTP/1.1 upstream's early answer to a request still being sent (the
answer is a 502); request trailers.

**Checked by:** `tests/http/test_upstream.mojo` (both servers in the
test: fields, bodies, chunked, HEAD, an upstream closing after each
response, 300 requests at once over four connections, 502 and 504; an
`https://` upstream: forwarded, 300 at once, 502 for a certificate of
another name; a group of two servers and a closed port: spread over the
two and none lost, 300 at once, a group of closed ports 502, one server
stopped and the rest, a POST included, from the other) and
`tests/http/test_upstream_stream.mojo` (read through the outbound
client's streams: 4 MiB byte for byte; a chunked response's pieces when
they were sent; server-sent events; all over one upstream connection,
back in the pool each time; an upstream that breaks off, with a length
and chunked, and one cut at the idle limit; a 256 MiB response held back
by a client that stops, and its handler stopped when the client leaves;
streams beside a pool of one; the same through a group and to a TLS
upstream; request bodies of 12 MiB with a length and 3 MiB in chunks, a
64 MiB one held back by an upstream that reads slowly, a client leaving
part way, an upstream that isn't there; a client giving up on a whole
request, and the upstream's handler told; a request pipelined behind a
response that becomes a stream, moved to a connection of its own and
answered long before the stream ends), plain and under ASAN.
WebSockets: `tests/http/test_upstream_ws.mojo` (text, binary and 300 KiB
there and back, fifty messages in order, the subprotocol, the forwarded
fields, each side's close reaching the other with its code and reason, a
403 and a page for a handshake, an upstream that isn't there, a client
that vanishes, an upstream that stops), and from outside `pixi run
ws-proxy-check`: the Autobahn testsuite through `tests/ws/ws_proxy.mojo`
to the echo server, sections 1 to 7 and 10 (247 cases: 233 OK, 3
INFORMATIONAL, 11 NON-STRICT, which are the server's own four and seven
where an echo and the close that follows it arrive in either order
through two hops; none FAILED), then one WebSocket over HTTP/2 with
hyper-h2. Both under ASAN. From an HTTP/3 client (`pixi run
h3-grpc-ws-check`, aioquic's extended CONNECT): text, 300 KB of binary,
fifty messages in order, a ping, the subprotocol, closes both ways with
their codes, a 403 for a handshake, five at once.
HTTP/2 upstreams: `tests/http/test_upstream_h2.mojo` (asked over HTTP/2
and HTTP/1.1: fields, a body echoed with trailers after it, a response of
fields and trailers alone, 4 MiB sent while its echo is read, a chunked
body from an HTTP/1.1 client, HEAD, all over one upstream connection; an
upstream that resets the stream, and one cut at the idle limit; a
256 MiB response held back by a client that stops, and handlers stopped
when their clients leave; 504 and 502; 300 requests at once; a group
with a member gone), and from outside `pixi run grpc-proxy-check`:
grpcio's client through a gateway to this project's gRPC server (the 38
checks `grpc-codegen-check` makes of it directly) and to grpcio's own
server (16: metadata there and back, initial and trailing, text and
binary; 4 MiB each way; a server stream's messages as they are sent; ten
rounds both ways, each answered before the next is sent; a deadline and
a cancellation, each reaching the upstream's handler; 200 calls at once;
UNAVAILABLE for an upstream that isn't there). Both under ASAN.

## Static files

To serve generated HTML with directory indexes, follow the
[static site guide](STATIC-SITES.md).

`Static(app, root, prefix, cache_control, precompressed, cache_bytes,
cache_file_max)` serves files from under a root for GET and HEAD, and
passes everything else to the wrapped application.
- **Refused paths go to the application:**
  - `..`;
  - empty or dotfile segments;
  - NUL or an encoded `/`;
  - malformed escapes;
  - any path whose canonical form (`realpath`) is outside the root;
  - a file that turns out to be outside the root once it is open: after
    each open the descriptor itself is checked (where the kernel says it
    leads), so a name swapped for a symlink between the check and the open
    is sent nothing from;
  - everything, when the root is empty.
- **Fields:** Content-Type by the extension of the name requested
  (`application/octet-stream` for one it doesn't know; a file whose
  name isn't UTF-8 is served by its bytes like any other),
  Content-Length, Last-Modified, a weak ETag (modification time and size),
  Accept-Ranges, and `X-Content-Type-Options: nosniff`.
- **Conditional requests:** `If-None-Match` (weak comparison), else an exact
  `If-Modified-Since`, gives a 304.
- **Ranges:** one byte range gives a 206, and a range past the end gives a
  416. Several ranges give the whole file, and so does any `If-Range`:
  If-Range needs a strong validator, the ETags are weak, and a file's
  modification time can't show that it didn't change twice within that
  second (RFC 9110, 13.1.5 and 8.8.2.2).
- **Pre-compressed twins** (`precompressed=True`): `app.js.br` or
  `app.js.gz` beside `app.js` goes to a client whose `Accept-Encoding`
  takes that coding (the higher q, brotli on a tie), with the original's
  Content-Type, `Content-Encoding`, and the twin's own ETag, Last-Modified
  and length. Every response under the option says `Vary:
  Accept-Encoding`; a range request gets the original. A twin is sent
  whatever its age, as nginx's `gzip_static` does.
- **The cache:** each worker keeps the files it served, up to
  `cache_bytes` (32 MiB) in all and `cache_file_max` (1 MiB) each. A
  request `stat`s the file as named (symlinks followed) and compares inode,
  size, and modification and change times (to the nanosecond) with the
  cached copy's, so an edit, a rename over it, a retargeted symlink or a
  file put back with its old modification time is served on that very
  response. On Linux each worker also watches (inotify) every directory a
  cached file's path goes through, up to `/` (above the root, only the
  entry on the way down counts), and each cached file itself, and skips
  those `stat`s while no event has come: a hit then costs one read of the
  watch that finds none. That is exact rather than a delay, since a file
  replaced before the client sent its request has its event queued before
  the request is read. The file's own watch hears what a directory's
  can't: a change made through another hard link, in any directory, made
  before or after the file was first served. Network and FUSE filesystems
  aren't watched (a change made elsewhere makes no event), nor is a file
  whose own watch is refused, nor anything once a directory's is; then a
  hit costs the `stat`, one more for a twin. A miss costs the `realpath` and the read. Requests and HTTP/2 streams hold references to
  the copy they send, so a replacement never disturbs a response under
  way.
- **A copy as new as its file:** the kernel stamps a write with its clock
  as of the last tick (1 to 10 ms apart), cut to what the file system
  keeps, so two writes of one length within a tick leave the same times,
  and a copy read between them matches the file by `stat`. A copy made
  while its file's modification or change time was less than 20 ms old
  (two ticks of the slowest clock; 2 s if either time is a whole second
  or the file system is another machine's), or ahead of the clock, is
  therefore not believed by its times: a check that finds them unchanged
  reads the file again, until it has been read with them old. This is
  git's rule for an index entry as new as its index ("racily clean"). A
  copy of an older file, and any copy while nothing happens under the
  root, costs what it did; a new one costs a read of its file per check
  (per event under the root where it is watched, per request where it
  isn't) for those 20 ms (2 s), a file whose times are ahead of the
  clock for as long as they are. The times are compared with the clock
  files are stamped by (`CLOCK_REALTIME_COARSE`), which follows the wall
  clock when it is set. Not covered: a network file system whose server's
  clock is more than two seconds from this machine's. The ETag is the
  modification time and size and so the same for both contents; it is
  weak for that reason.
- **Reading:** a cached copy goes out from where it is: over TLS its records
  are sealed straight from it (HTTP/2: DATA frame headers and payloads
  sealed together, `seal_gather`); in the clear HTTP/1.1 sends from it and
  HTTP/2 copies each DATA frame's payload into its output. A larger file is
  read with `pread`, 64 KiB at a time.
  No `sendfile` yet.
