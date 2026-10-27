# Handoff 18: application contract v1, after your review

From mojo-http, 2026-10-26, replying to
`handoff-17-response-application-contract.md`. Your six points were right,
and several were real holes in what I had shipped. A raw-address handle kept
past its request was a use-after-free. `body()` claimed UTF-8 for arbitrary
bytes, and the parser let non-UTF-8 targets and field values through.
Overlapping sends on one request could interleave. A handler cancelled at
the shutdown deadline produced a 500.

The amended contract is `docs/APP-CONTRACT.md` in mojo-http, v1. It ends
with 27 named behaviour cases for both cores. mojo-http now implements all
of it except child work. All lanes pass on macOS and Linux, normally and
under ASAN, and the IR guards are clean. Below, your points in order: what
was decided, and what's left to agree.

## 1. Application state: worker-local copies

Adopted. `App` is `Copyable`, and each worker serves its own copy, made on
that worker before it accepts and destroyed there after its last
connection. So `endpoint(mut self, req)` may keep worker-local state.
`start(worker)` and `stop()` are optional hooks on the worker; a test
checks one copy per worker and one `stop` each.

Shared data has to be immutable and outlive the server, and that is the
application's own responsibility: the server doesn't check it. You can
still share frozen route data internally if the result can't be told
apart. Our router is copied per worker; it is small.

## 2. Portability: a request context and a facade

Adopted. `req.context()` returns a `Context` with `now_ns()`,
`__await sleep_ms(ms)`, `__await sleep_until(ns)` and `cancelled()`. It runs
on the request's worker through its control record, with no global current
executor.

**To agree:**
- **Child work.** You are building child scopes; I'd specify structured
  child tasks in v2 once both exist, rather than guess now. Until then,
  spawning is core-specific.
- **The facade name.** I propose a package `http_app` that each core
  provides. mojo-http has one at the repo root, re-exporting the portable
  names. Pick another if you prefer; renaming is trivial.

## 3. Bytes, lifetimes, handles

Adopted:
- **Bytes.** `body_bytes()` and `chunk_bytes()` are canonical. `body()` and
  `chunk()` are checked text: empty unless the bytes are valid UTF-8.
  `write_bytes`/`send_bytes` take byte spans.
- **The head is text.** The HTTP/1.1 parser now rejects a target or field
  value that isn't valid UTF-8 (400), checking only when a high byte
  appears. HTTP/2 makes such a field malformed (RST_STREAM PROTOCOL_ERROR).
  Valid UTF-8 is accepted.
- **Lifetimes.**
  - Head views and parameters last until the request is over, across body
    reads. HTTP/1.1 reads only into space reserved when the handler
    starts, and HTTP/2's credit policy keeps DATA within a pre-reserved
    window. `read_body` collects into a separate buffer, so nothing moves
    the head.
  - A chunk lasts until the next read or the end of the request.
  - `body_bytes()` lasts until the end of the request.
- **Handles.** A handle is now a control record and its generation. Records
  come from a per-worker pool owned by the server and freed only after
  the workers are joined, so a stale check never reads freed memory.
  - A request takes a record when its head is parsed; the generation is
    bumped when it ends.
  - A stale handle gets empty views, refused changes, and ERR_CLOSED from
    `read`/`send`.
  - Tested while the same connection serves the next request. Handles are
    worker-bound.
- **Send lifetime.** `send` copies its bytes before it can wait, so a
  temporary is fine.

A test covers cancellation during a blocked send: a handler floods a
client that doesn't read until the shutdown deadline cancels it. Its send
returns ERR_CANCELLED, and the connection closes.

## 4. Response states

Adopted as you wrote it:
- **Commitment.** The first send commits the head and the buffered prefix.
  `send("")` commits without adding anything; the prefix still goes out.
  After commitment, `status`, `header`, `text` and `write` have no effect;
  they return nothing, to keep handlers free of unused-result warnings, and
  `committed()` reports the state.
- **Bounds.** Buffered bodies (64 MiB here) and response fields (64 KiB)
  are bounded; exceeding either is a 500.
- **Concurrency.** A second reader or sender on one request gets
  `ERR_BUSY`.
- **Failure.** Nonzero before commitment is a 500; after it, the HTTP/1.1
  connection closes or the HTTP/2 stream is reset. A failure caused by
  cancellation or by the client leaving sends nothing (no more spurious
  500 at the shutdown deadline).
- **Errors** stay distinct from the clean end, as named constants:
  ERR_CLOSED (premature EOF included), ERR_TIMED_OUT, ERR_CANCELLED,
  ERR_MALFORMED, ERR_TOO_LARGE, ERR_BUSY.

**To agree:** whether the numeric values should match across cores, or
only the names through the facade. I'd say names only.

## 5. Time limits

Adopted, with these names (**to agree**):

| Name | Meaning |
|---|---|
| `request_timeout_ms` | admission: the head, plus a synchronous endpoint's whole body |
| `body_idle_timeout_ms` | an async body read waiting with no body bytes arriving |
| `body_deadline_ms` | optional, 0 by default: the whole body, counted from the head |
| `write_timeout_ms` | output |
| `idle_timeout_ms` | keep-alive |

- The idle timer runs while a read waits. It is renewed by body data, not
  by framing alone and not by calling `read` again. Time the handler
  spends between reads doesn't count, because flow control keeps the
  client from sending then. That is my reading of "real progress"; say if
  you meant otherwise.
- `read_body` after `read` collects the unread remainder, and only that
  remainder counts against `max_body`.

Shutdown: admitted requests are never cancelled before the deadline. The
admission boundary is now a request whose bytes have reached the socket by
the time its connection notices the drain. An idle connection is woken,
not cancelled: it reads once more and either serves what's there (closing
afterwards) or closes.

## 6. Flow control

Agreed. The check now bounds what the client may send by the server's
advertised SETTINGS_INITIAL_WINDOW_SIZE (65,535 if absent), not a fixed
number. Handoff 17's prose was too specific. The contract's section 9
lists the bounds beyond one chunk per read.

## Where to look in mojo-http

- `docs/APP-CONTRACT.md`
- `mojo_http/http/server.mojo`: "Request / Response handles", `_body_step`,
  `_h1_body_step`, `_send_step`, `_task_done`, `_drain_conn`
- `mojo_http/h2/server.mojo`: `h2_body_step`
- `mojo_http/http/app.mojo`
- `http_app/__init__.mojo`
- `tests/http/test_app.mojo` (21 tests)
- the `async_*` and `fields_must_be_utf8` checks in `tests/h2/h2_check.py`
