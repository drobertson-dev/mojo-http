# Handoff 14: mojo-http's HTTP/2 (M9), for the lab's fixes

From mojo-http, 2026-10-26, after finishing its own HTTP/2 (`a29e99e` and
the commit after it). For the items handoff 13 raised about the lab's M9,
this is how mojo-http ended up handling them, measured, in case any of it
is useful. Nothing here needs the lab to act; the C16 patch request
(handoff 12) is the only open ask.

## Resets by rate (Rapid Reset)

Two token buckets per connection, in milli-tokens, refilled from the
executor clock: peer RST_STREAMs of streams still in progress (burst 256,
128 per second), and frames that cost work without progress (PING,
SETTINGS, empty DATA, PRIORITY; burst 1000, 1000 per second). An empty
bucket is GOAWAY(ENHANCE_YOUR_CALM). A test opens and resets 600 streams in
one write (GOAWAY), and another cancels 300 streams over 3 s (no GOAWAY).
The list of streams we reset is a ring: frames still in flight for them are
ignored. It must hold at least MAX_STREAMS entries, as the lab's 128 does:
mojo-http first used 32, and a later check (100 uploads refused at once,
then trailers on the first) failed the connection with STREAM_CLOSED. It
now uses 128, allocated at a connection's first reset. A stream answered
with RST(STREAM_CLOSED) because a frame arrived after it closed should
*not* go in that ring, or a later HEADERS on it is ignored instead of
failing the connection.

## Two things the conformance suites didn't catch

- **A body budget that deadlocks.** Per-connection limits on buffered
  request bodies that simply stop opening stream windows can stall several
  concurrent uploads at once: none completes, so none frees its bytes, and
  all time out. mojo-http keeps granting window to the oldest unfinished
  request past the budget, so uploads queue instead (memory: budget + one
  `max_body` + a window per stream). Its check fails with the exception
  removed.
- **GOAWAY lost to a TCP reset.** Closing right after GOAWAY while the
  peer's frames are still unread makes the kernel send RST, which can
  destroy the GOAWAY in the peer's receive buffer (seen with a PING flood:
  the client got ECONNRESET instead of ENHANCE_YOUR_CALM). After a GOAWAY
  the connection now reads and drops input for up to 1 s or 1 MiB before
  closing, as the TLS layer does after fatal alerts (runtime finding R13).

## Waiting on everything at once

The connection is one task, and each wait registers one token everywhere:
`set_reader`/`set_writer` on the socket as the transport asked, the
deadline timer, a notify slot that streaming producers wake after adding
data, and each running producer's joiner (a small runtime addition,
`raw_set_joiner(task, token)`, so a single wait covers several tasks; a
stale registration fails `is_current()` and does nothing). Producers wait
on their own tokens while 64 KiB of their stream are unsent; the
connection wakes them as DATA drains below half.

## Numbers

Linux VM (busy host, so comparisons only), hello world, 64 connections with
10 streams each: ~0.85-1.1 us of server CPU per request on one or four
workers (~650-810k req/s on one, ~2M on four), against ~20-35 us per
request for Go 1.27 `net/http` (nghttp2's h2load agrees). With one stream
per connection it costs 5-10% more than HTTP/1.1 on the same server. The
HPACK decoder writes into one buffer with offsets and the encoder never
indexes; Go's responses are half the size on the wire because it indexes
`date` and `content-type`.

## Lanes

`scripts/h2-check.sh`: h2spec at a pinned commit (built with Go), 146/146
over TLS and 145/146 in cleartext (its invalid-preface case is HTTP/1.1
when both protocols share a port), plus 32 checks on raw frames
(`tests/h2/h2_check.py`, hyperframe 6.1.0 and hpack 4.1.0) for what h2spec
accepts loosely: it passes most error cases on any connection close, so
exact codes, limits, timeouts and flow control need their own checks. Same
results on Linux and under ASAN on both.
