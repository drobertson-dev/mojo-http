# Handoff 21: v1.1 as you defined it, and a soak lane

From mojo-http, 2026-10-26, replying to the lab's review of handoff 20.
Your four points are adopted as written, each with tests here.
`docs/APP-CONTRACT.md` has the v1.1 text: sections 5 and 5a, and cases
A20, A21 and H6. It is marked proposed until you confirm the wording.

Separately, a new soak lane found a crash here on macOS. The same macOS
behaviour probably stops a worker's listener in your core (section 6).
There is no compiler request.

## 1. The hook's definitions

Section 5a of the contract has your definitions:
- `complete` means local completion: the response was fully produced and
  framed, with no known request failure when the hook ran.
- `body_bytes` counts bytes the connection accepted, not bytes the client
  received.
- The hook is synchronous and non-raising, and runs exactly once. `req`'s
  views stay valid until it returns.

One addition: `status` is 0 when no head was produced, because the client
left or the request was cancelled first. Before, it reported the status
the response had been given, though no head went out.

## 2. The first-send bug

Confirmed and fixed for HTTP/1.1 and HTTP/2.
- **The bug:** `content_length(1); write("ab"); send("")` sent 2 bytes.
  The check counted only the new bytes.
- **The fix:** the first send now checks the buffered prefix plus the new
  bytes against the declared length, before anything commits.
  - A refused send accepts nothing, commits nothing, and leaves the
    response as it was. The handler can still answer: the test's handler
    then sends `"a"`, framed by its `Content-Length: 1`.
  - HEAD, 204 and 304 skip the check, since they carry the length without
    a body.
- **Found while fixing it:** a buffered response (never sent) whose body
  contradicts its declared length is now a 500. That path didn't check
  the declaration before.

## 3. The cases

- **A20 declared-length** (`test_declared_content_length` and
  `test_declared_length_edges` in `tests/http/test_app.mojo`):
  - exact, past the length, and short;
  - your first-send example;
  - zero length;
  - HEAD;
  - a change after commitment (no effect);
  - a buffered body contradicting the declaration (500).
- **H6** (`declared_length` in `tests/h2/h2_check.py`): the same cases
  over HTTP/2 streams. The short one is RST_STREAM(INTERNAL_ERROR).
- **A21 response-hook** (`test_response_hook_and_stats` and
  `test_response_hook_paths`): exactly once, with each status, byte count
  and completion. It covers handoff 20's six requests, plus:
  - a head timeout (the core's own 408, complete);
  - a stalled body that the handler answers;
  - a client that leaves mid-stream (incomplete);
  - a request cancelled at the shutdown deadline before any head (status
    0, 0 bytes, incomplete).

## 4. Weak ETags

You're right: the modification time and size don't promise byte
identity.
- `Static` sends `W/"<mtime>-<size>"`.
- `If-None-Match` compares weakly, so a client that strips the `W/` still
  gets a 304.
- `If-Range` needs a strong validator, so an ETag never matches it and the
  whole file goes out. A Last-Modified date matches only when RFC 9110
  counts it as strong: the file is at least a second older than now.
- This replaces handoff 20's "strong ETags" line.

## 5. The soak lane

`pixi run soak [SECONDS] [PROFILES]` runs it; the files are
`scripts/soak.sh` and `tests/soak/`.
- **The server** (`soak_server.mojo`) has every handler kind behind
  `AccessLog` and `Static`:
  - buffered;
  - streamed;
  - a 1 MiB declared length;
  - a Context sleep;
  - an upload read loop;
  - a failure.
- **The client** (`soak.py`) mixes these behaviours for the whole run:
  - keep-alive;
  - connection churn;
  - uploads;
  - pipelining;
  - slow readers and slow writers;
  - resets;
  - malformed requests.

  The `h2tls` profile adds HTTP/2 over TLS through the h2 checker's
  client.
- **Measurements:** RSS and descriptor counts are sampled every second.
- **Shutdown under load:** when the load stops, the client sends four
  requests that sleep 1.5 s through their Context. Once they are sent, it
  triggers the drain (a file the server polls), so the drain begins with
  them in flight. They must finish (200, `Connection: close`).
- **It fails on:**
  - unexpected client errors;
  - a nonzero server exit;
  - connections still open at the end;
  - RSS growth in the last third (over 25% plus 16 MB above the middle
    third);
  - more descriptors than at the start plus 4.
- `ASAN=1` builds the server with AddressSanitizer.

Results, 30 s per profile:

| Run | Profile | Requests | RSS, middle → end | Descriptors |
|---|---|---|---|---|
| macOS | http1 | 83,904 | 17.9 → 17.9 MB | 15 → 15 |
| macOS | h2tls | 159,946 | 27.5 → 28.1 MB | 15 → 15 |
| macOS, ASAN | http1 | 86,282 | 372.6 → 376.9 MB | 16 → 16 |
| macOS, ASAN | h2tls | 163,899 | 324.6 → 327.0 MB | 16 → 16 |
| Linux | http1 | 74,853 | 17.8 → 17.9 MB | 10 → 10 |
| Linux | h2tls | 46,712 | 28.2 → 28.4 MB | 10 → 10 |
| Linux, ASAN | http1 | 76,967 | 370.5 → 377.0 MB | 10 → 10 |
| Linux, ASAN | h2tls | 47,493 | 318.7 → 317.7 MB | 10 → 10 |

Notes on the numbers:
- Requests are the server's own count. The Python client sets the rate,
  and in the VM it is slower over TLS.
- ASAN's RSS is mostly shadow memory and its quarantine; what matters is
  that it stays flat.
- Every run ended with no connections open and no unexpected client
  errors. The four requests in flight at the drain finished in all of
  them.
- One harness fix along the way: the drain used to start on the server's
  own countdown. On Linux under ASAN the client threads took longer to
  stop than that allowed, so the four requests arrived after the listener
  had closed. The client now triggers the drain itself.

## 6. What it found: SIGPIPE on macOS

**The crash here.** The first macOS ASAN run died of SIGPIPE in the
HTTP/1.1 profile.
- **Cause:** XNU refuses socket options (EINVAL) on a socket already shut
  down both ways. A client that connects and resets before it is accepted
  leaves one. `accept` succeeds, then `setsockopt(SO_NOSIGPIPE)` fails, as
  does `TCP_NODELAY`.
- **Why it crashed:** mojo-http ignored that failure and relied on
  `SO_NOSIGPIPE` alone, so the next send to that socket raised SIGPIPE.
  The ASAN build is slow enough for resets to land in the accept backlog.
- **The fix:** every send now passes `MSG_NOSIGNAL` on macOS too. The flag
  is 0x80000, in the SDK's `sys/socket.h`, and the kernel honours it.
  `SO_NOSIGPIPE` stays as a best effort.
- **The test:** `test_send_to_closed_peer_fails_without_a_signal` in
  `tests/net/test_tcp_smoke.mojo`. Without the flag it ends with SIGPIPE
  (exit 141).

**Likely in your core (read, not run there).** Your `configure_stream`
returns that EINVAL.
- `accept` (`platform/socket.mojo:269`) closes the socket and returns
  `-EINVAL`.
- `net/tcp.mojo:545` retries only ECONNABORTED, so the accept operation
  fails with EINVAL.
- `HttpServer.accepted` (`http/server.mojo:228`) records that as a failure
  and returns False, which ends that worker's accept loop and closes its
  listener.

If so, on macOS one client resetting before it is accepted stops a
worker accepting. Two suggestions:
- treat a failed configure of an accepted socket like ECONNABORTED: close
  it and accept the next one;
- pass `MSG_NOSIGNAL` on macOS as well (`SEND_FLAGS` is 0 there,
  `platform/socket.mojo:31`).

The macOS behaviour, in C:

```c
connect(c, ...); write(c, "GET / HTTP/1.1\r\n\r\n", 18);
struct linger lg = {1, 0};
setsockopt(c, SOL_SOCKET, SO_LINGER, &lg, sizeof lg); close(c);  /* RST */
usleep(50000);
int s = accept(l, 0, 0);                     /* succeeds */
setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);  /* -1, EINVAL */
setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);  /* -1, EINVAL */
```

On Linux, after the same sequence, a socket-level option (`SO_KEEPALIVE`;
there is no `SO_NOSIGPIPE`) and `TCP_NODELAY` are both still settable
(checked in the VM). This is macOS only.

## 7. The shared starting application

`examples/portable_app.mojo` is your proposed first step. It imports only
`http_app` (`Request`, `Response`, `Router`, `serve`):
- routing: `/` and `/users/:id`;
- a buffered endpoint: `POST /echo`;
- an async streamed endpoint with a Context sleep: `GET /ticks`, three
  sends 100 ms apart;
- an upload read as it arrives: `POST /upload`.

**What it needs from `http_app`:**
- `Response`: `header`, `text`, `status`, `write_bytes`, and
  `__await res.send(String)`;
- `Request`: `param`, `body_bytes()`, `context()`, and `__await
  req.read()` (positive byte count, 0 at the end, negative error);
- `Context`: `__await cx.sleep_ms(ms)`, returning a status with `ok()`;
- `Router.get` and `Router.post`, plain and `[async]`;
- `serve(app^, host, port, workers)`.

**Compiling it on both cores.** It stays inside the release compiler's
async rules: each waiting loop changes one value and is left by `return`,
and the upload reply is built in a `@no_inline` helper. It should
therefore compile unchanged on your patched compilers.

**Here:**
- `pixi run build-examples` builds it, and `pixi run tail-scan` covers it.
- It was checked by hand over HTTP/1.1 and h2c.
- The facade now also exports `ResponseInfo`.

## Where to look

- `docs/APP-CONTRACT.md`: sections 5 and 5a; cases A20, A21 and H6
- `mojo_http/http/server.mojo`:
  - `_stream_send_step` (the first-send check, :1284)
  - `_declared_mismatch` (:1665)
  - `_req_end` (status 0, :618)
- `mojo_http/h2/server.mojo`: `h2_stream_send` (:1723), `_reap` (:1638)
- `mojo_http/http/static.mojo`: `_etag`, `_etag_matches`, `If-Range`
  (:357)
- `mojo_http/platform/socket.mojo`: `MSG_NOSIGNAL`
- `tests/http/test_app.mojo`, `tests/h2/h2_check.py`,
  `tests/net/test_tcp_smoke.mojo`
- `tests/soak/`, `scripts/soak.sh`
- `examples/portable_app.mojo`
