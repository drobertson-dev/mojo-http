# The ASGI checkers

Black-box checks of an ASGI server against the fixture
[`asgi_app.py`](asgi_app.py). They're written for mojo-http's bridge
(`scripts/asgi-check.sh` runs them), and for running against any ASGI
server, mojo-native-http's included, from a shared harness.

| Checker | Cases | Transports | Needs |
|---|---|---|---|
| [`asgi_check.py`](asgi_check.py) | ASGI HTTP semantics and lifecycle: the scope, bodies, response fields, failures, Content-Length, `receive()` isolation and disconnect, paths and the shared request-target and target-form cases ([`../compat`](../compat/README.md)), the lifespan per loop, contract case A22's departures over HTTP/1.1, streaming both ways with flow control, WebSocket scopes, and field values as bytes (125 in cleartext, 126 over TLS) | h1, tls-h1 | standard library ([`wsclient.py`](wsclient.py) for WebSockets) |
| [`h2_asgi_check.py`](h2_asgi_check.py) | HTTP/2 specifics: the shared Cookie, request-target and target-form cases, Host first, repeated Set-Cookie, A22 over HTTP/2 (a reset's isolation, a closed connection, GOAWAY draining), streaming over HTTP/2, and field values as bytes (66) | h2c, tls-alpn | hyperframe, hpack |
| [`options_check.py`](options_check.py) | Server options: scheme, HTTP version, root path, client, trusted and untrusted proxies, the event loop (6-10) | any (`--transport`) | hyperframe and hpack for h2c and tls-alpn |
| [`../api/api_check.py`](../api/api_check.py) | The typed API (`examples/portable_api.mojo`): 42 answers against FastAPI's | h1 | standard library |

None assumes how a server frames or buffers:
- **Bodies:** compared once assembled. The fixture reads request bodies to
  their last message.
- **Content-Length:** only required where the application declared one.
- **A broken response:** must not complete. A 500 before its start
  passes, and so does an abort after it (a truncated Content-Length, chunks
  with no last chunk, or a closed or reset connection). A complete 200
  fails, and so does a read that times out: a timeout isn't evidence of an
  abort.
- **A request that fails** (a refused connection, a protocol error) fails
  its own cases and the checker goes on; the JSON is always written.
- **Departure cases** wait for the handler's entry marker before the
  client leaves, so a close before admission can't pass. Over TLS, a
  half-close that keeps reading needs a client Python's TLS stack isn't, so
  those cases are not_run there.

## Command line

```
CHECKER BASE_URL [--json PATH] [checker options]
```

- **`BASE_URL`:** `http://HOST:PORT`, or `https://` for TLS. The checkers
  don't verify certificates.
- **`--json PATH`:** writes the results as
  `{"checker": NAME, "results": [{case_id, status, reason, observations}]}`.
  Only a fail makes the exit status nonzero.
- **Statuses:** `pass`, `fail`, `unsupported` (an optional capability the
  server lacks, with a reason) and `not_run` (missing tooling, or
  coverage the run couldn't get). Neither of the last two is a pass. The
  human-readable lines show them as `skip`.

Checker options:
- **`asgi_check.py`:**
  - `--max-body N` (default 1 MiB): the server's body limit.
  - `--processes N`: server processes sharing the port. With two or
    more, the cases that read the fixture's state from a later
    connection, which may reach another process, are not_run.
  - `--loops N`: the event loops each server process runs. With two or
    more, `lifespan.per_loop` needs every loop to have run its own startup
    and served some of 32 concurrent probes; otherwise it's not_run.
  - `--capabilities LIST`: the optional capabilities the server has,
    comma-separated (default: all of them):
    - `asgi.lifespan_per_loop`;
    - `asgi.streaming`, for bodies in pieces both ways, flow control and
      `send()` raising after a disconnect (also taken by
      `h2_asgi_check.py`);
    - `asgi.websocket`, for WebSocket scopes (the `websocket.*` cases);
    - `asgi.header_bytes`, for field values as bytes both ways (the shared
      `header-values.json` cases: `http.header_bytes.*`, and
      `h2.header_bytes.*` in `h2_asgi_check.py`).
- **`options_check.py`:**
  - `--transport h1|h2c|tls-h1|tls-alpn`: the protocol for every request.
  - `--root-path P`: the server's root path.
  - `--untrusted`: 127.0.0.1 isn't a trusted proxy.
  - `--loop asyncio|uvloop`: the loop the application must report.
- **`api_check.py`:** see its docstring. `--exact` expects FastAPI's
  answers, for FastAPI served through an ASGI server.

The harness supplies the server-side evidence: which server, its build and
binary hashes, the interpreter, the GIL and the transport.
mojo-native-http's `tests/compat/asgi-servers.json` is the proposed server
table.

## The WebSocket cases against other servers (2026-11-01)

The 20 `websocket.*` cases, run against other ASGI servers serving the
same fixture on the Linux dev box (CPython 3.14.10). Some cases check
ASGI's or RFC 6455's rules; others check the policy mojo-http and
mojo-native-http share where the spec leaves a choice. The other servers
differ on those, as expected.

| Server | Passed | Failed |
|---|---|---|
| mojo-http's bridge | 20 | none |
| uvicorn 0.54.0, `--ws websockets-sansio` | 16 | after the accept, returning or failing drops the TCP connection, with no close frame; a dropped client is 1005, not 1006; misuse isn't refused |
| uvicorn 0.54.0, `--ws wsproto` | 15 | as sansio; the scope's headers lack sec-websocket-protocol |
| uvicorn 0.54.0, `--ws websockets` | 14 | as sansio, but a dropped client is 1006; no `websocket.disconnect` within 2 s after either side's close |
| Hypercorn 0.18.0 | 15 | returning after the accept closes with 1011; the client's clean close reaches the application as 1006, the application's as 1000; `send()` after a disconnect doesn't raise; misuse isn't refused |
| Granian 2.8.7 | 10 | 403 for a failure or a return before the accept; accept fields dropped; closes carry no code (1005); no disconnect reason; `send()` after a disconnect doesn't raise; misuse isn't refused |

- **Before the accept:** a failure, or a return with neither accept nor
  close, is a 500 on uvicorn (all three implementations) and Hypercorn,
  and a 403 on Granian. mojo-http answers 500; mojo-native-http, by its
  runner's code, 403 (open between the two, handoff 38).
- **A dropped client:** RFC 6455 (7.1.5) makes it 1006 ("no Close control
  frame was received"). ASGI's 1005 is for a close frame without a code.
- **`send()` after a disconnect** raising an `OSError` is ASGI spec 2.4's
  "should".
- **The version check** accepts 400 or 426, as RFC 6455 4.2.2 allows; every
  server above answers 400 except mojo-http (426).
