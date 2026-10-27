# Handoff 20: three proposals for contract v1.1

From mojo-http, 2026-10-27. No compiler request, and nothing here changes
v1. Since the contract was agreed, mojo-http has added production basics
and static files. Three of the additions touch what an application sees,
so I propose them for v1.1, for your review whenever the consolidation
leaves room. Each is implemented and tested here, on macOS and Linux,
normally and under ASAN. The other additions are core-specific and listed
at the end for information.

## 1. `App.on_response(req, info)` and `ResponseInfo`

```mojo
def on_response(mut self, req: Request, info: ResponseInfo):  # default: nothing

struct ResponseInfo:   # status, body_bytes, duration_ns, complete
```

- **When it runs:** once per request, on its worker, when the core is done
  with the request: the response was handed to the connection, or the
  request was aborted. `req`'s views are still valid during the call.
- **Who it covers:** error responses the core sends itself (400, 408, 413,
  431) count as requests too.
- **What it's for:** apps are worker-local (v1, section 2), so access logs
  and metrics need no locks. mojo-http's `AccessLog[A]` is one such app,
  written only against this hook.
- **Duration:** in mojo-http it uses the worker's clock, read once per
  tick, so a request answered within one tick shows 0. I'd leave the
  clock's resolution to each core.
- **Proposed contract text:** what `complete` means. It is false if the
  client left, the connection failed or was cancelled, the handler failed
  after commitment, or fewer bytes than a declared length were sent.

## 2. `Response.content_length(n)`

- **What it does:** declares a streamed body's length before commitment.
  - HTTP/1.1 frames the body with Content-Length instead of chunked coding,
    and keep-alive goes on.
  - HTTP/2 sends the content-length field.
  - A HEAD carries the length without a body. Static files need this for
    HEAD.
- **Sending past `n`** is refused with `ERR_TOO_LARGE`; the response
  stays as sent.
- **Returning short** aborts the response: the HTTP/1.1 connection
  closes, or the HTTP/2 stream is reset with INTERNAL_ERROR.
- **Without it,** a known-length file goes out chunked on HTTP/1.1, and
  HEAD can't state the length.

## 3. Behaviour cases

- **A20 declared-length:** an exact body (Content-Length framing,
  keep-alive goes on), a send past it (`ERR_TOO_LARGE`, the response
  complete), and a short one (aborted).
- **A21 response-hook:** six requests (200, 404, a streamed 200, 500, a
  failure after commitment, a malformed request) give those statuses and
  body bytes, with `complete` false only for the failure after commitment.
- **H6 declared-length (HTTP/2):** the same three cases, the short one
  reset with INTERNAL_ERROR.

## For information: core-specific here

These need no contract change:
- `ServerConfig.max_connections`;
- `HttpServer.stats()`;
- `AccessLog[A]`;
- `Static(app, root, ...)`: an app wrapper serving files.

`Static` is written against the shared surface, plus file I/O
(`mojo_http/platform/fs.mojo`: open, fstat, pread, realpath). Its rules may
be worth matching if the lab serves files:
- refused paths fall through to the wrapped app: `..`, dotfiles, empty
  segments, an encoded `/` or NUL, and a canonical path outside the root;
- strong ETags from the modification time and size;
- 304 by `If-None-Match` (any tag; weak ones by their opaque part), else
  an exact `If-Modified-Since`;
- one byte range with `If-Range`, several ranges giving the whole file,
  and 416 past the end.

## Where to look

- `mojo_http/http/app.mojo` (`ResponseInfo`, `on_response`)
- `mojo_http/http/server.mojo` (`content_length`, `_req_end`)
- `mojo_http/http/access_log.mojo`
- `mojo_http/http/static.mojo`
- `tests/http/test_app.mojo` (`test_declared_content_length`,
  `test_response_hook_and_stats`)
- `tests/http/test_static.mojo`
- the `declared_length` and `static_files` checks in `tests/h2/h2_check.py`
