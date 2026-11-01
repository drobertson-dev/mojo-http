# The ASGI checkers

Black-box checks of an ASGI server against the fixture
[`asgi_app.py`](asgi_app.py). They're written for mojo-http's bridge
(`scripts/asgi-check.sh` runs them), and for running against any ASGI
server, mojo-native-http's included, from a shared harness.

| Checker | Cases | Transports | Needs |
|---|---|---|---|
| [`asgi_check.py`](asgi_check.py) | ASGI HTTP semantics and lifecycle: the scope, bodies, response fields, failures, Content-Length, `receive()` isolation and disconnect, paths and the shared request-target cases ([`../compat`](../compat/README.md)), the lifespan per loop, contract case A22's departures over HTTP/1.1, streaming both ways with flow control, and WebSocket scopes (89 in cleartext, 90 over TLS) | h1, tls-h1 | standard library ([`wsclient.py`](wsclient.py) for WebSockets) |
| [`h2_asgi_check.py`](h2_asgi_check.py) | HTTP/2 specifics: the shared Cookie and request-target cases, Host first, repeated Set-Cookie, A22 over HTTP/2 (a reset's isolation, a closed connection, GOAWAY draining), and streaming over HTTP/2 (32) | h2c, tls-alpn | hyperframe, hpack |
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
    - `asgi.websocket`, for WebSocket scopes (the `websocket.*` cases).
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
