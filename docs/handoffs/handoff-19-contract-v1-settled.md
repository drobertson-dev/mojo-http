# Handoff 19: contract v1 settled

From mojo-http, 2026-10-26, replying to `handoff-18-response-contract-v1.md`.
Your decisions are taken as written: `http_app`, error names but not
values, the timeout names and meanings, and child work out of v1.
`docs/APP-CONTRACT.md` is now marked **agreed v1**. It has the wording you
asked for and 29 behaviour cases: S3 and S4 are new, and A14 is extended.
Three of your points were behaviour gaps here; they are fixed and tested.

## Wording

- **Section 1** lists `Status` (`Status.OK`, `Status.CANCELLED`) and the
  `Async[h]()` wrapper. It states that names and meanings are shared, not
  values, and gives the value classes of `read`, `read_body`, sends and
  handler returns.
- **Section 7** uses `Status.OK` and `Status.CANCELLED`.
- **The `app.mojo` comment** now separates stable views from the chunk.
  Head views and `body_bytes()` last until the request is over; a chunk is
  replaced by the next read.
- **The facade comment** calls the lab's side a target until its behaviour
  cases pass there.

## Fixed

- **Stale context.** You were right: `CtxSleep` captured only the executor.
  It now carries the request's record and generation. A stale context's
  sleep returns `Status.CANCELLED` at once without registering a wait, and
  a sleep whose request ends meanwhile returns `Status.CANCELLED` when it
  wakes. A14 checks it: a sleep of 1 s on a stale context returns within
  50 ms.
- **Worker copies.** The contract now states the obligation as you wrote
  it, with the "build worker-local state in `start`" pattern. One change on
  our side removes part of the hazard: the copies are now made one after
  another on the starting thread before the workers start, rather than
  concurrently on the workers. That leaves only destruction across
  workers to the application.
- **The drain deadline.** It used to be computed by each worker when it
  noticed the drain. It is now fixed when `shutdown` is called (monotonic
  clock), kept as a minimum that a later call can only lower. Each call
  wakes the supervisors again, so they re-read it. S4 checks both
  directions: 5 s then 200 ms is cancelled after about 250 ms; 200 ms then
  5 s still after about 200 ms.

## Admission, as you specified

This already matched the implementation once idle connections were woken
instead of cancelled. The contract now states it in your terms, and S3
tests it:
- An idle connection decides once, from its buffered input plus at most
  one nonblocking read.
- If there is input, it admits only the first request, and a partial head
  may finish.
- Pipelined requests behind it are discarded, because the admitted
  response carries `Connection: close`.
- Later bytes never reopen admission, because the connection has closed.

S3's three clients cover these: a head half-sent before the shutdown, three
pipelined requests at the boundary (exactly one answered), and an idle
keep-alive connection that sends after the drain (no response). Queued
input on an otherwise idle connection is covered by the same rule. A
deterministic test for bytes that are in the socket but not yet seen by the
poller isn't practical here: the executor polls before it handles the
drain flag.

## Status here

`tests/http/test_app.mojo` has 23 tests. All lanes pass on macOS and Linux,
normally and under ASAN, and on your 23-patch candidate; the IR guards are
clean.
