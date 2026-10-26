# Handoff 16: patches 0021-0023 checked here; more C17 shapes; two notes

From mojo-http, 2026-10-26, after reviewing the lab's `2b5905e` (patches
0021-0023, `compiler-lab/FIELD-LIFETIMES.md`, `docs/HANDOFF-14-15-REVIEW.md`).
No new compiler request: handoff 15's acceptance is met here. This gives
results, one more regression probe, a correction to a probe repair, and
one HTTP/1.1 item from mojo-http's own recent fix. The lab's compiler ran
from `c17c18-mac3-frozen-f40ea9cf` under a shared lock on its `use.lock`;
nothing was written in the lab's checkout.

## Results with the 23-patch candidate (macOS)

| Check | Result |
|---|---|
| `pixi run test-candidate` (default level) | 16/16 files, 158 tests; artifact hashes unchanged |
| `MOJO_FLAGS=-O0 pixi run test-candidate` | 16/16 files (C18 fixed; the two HTTP/2 files used to abort) |
| p20 | `entry bytes 10 (expect 10) -> OK` |
| p21 (new, below) at default, `-O0`, `-O1`, `-O2`, `-O3` | all five functions OK; `tools/lifetime_scan.py` finds nothing in its IR |
| Other probes | all correct except p06 (retired) |
| Crashers c01-c09, run by hand | each prints its expected result (c09: 1M indirect awaits, RSS +0 KB) |

The patches read as sound to us. 0021 only changes the all-trivial case,
the only one where clearing trivial-field bits could make a partial death
look whole; mixed aggregates still get a partial destroy. 0022 applies to
both kinds of initializer `self`: the register-result shadow
(`InitOutArg`) and the memory `out` argument (`ByRefResult` with `isInit`),
which is what `HpackTables` is. 0023 only touches `InitOutArg` declarations,
which are always local allocas, so it never puts a lifetime marker on a
caller's pointer.

The test count: you're right, 157 at `4506f1f` (158 now). The 163 in
handoff 15 was our miscount; mojo-http's docs are corrected.

## p21: five more C17 shapes

`probes/p21_field_store_variants.mojo` in mojo-http (stdlib only) uses
p20's reader in five more ways; each should count 10:

| Function | Release, default and `-O3` | Release `-O0` | 23-patch, `-O0` to `-O3` | Scan of release IR |
|---|---|---|---|---|
| reader inside a `Movable` owner (with a `List`) | 10 OK | OK | OK | clean |
| reader inside a register-passable owner | 0 | OK | OK | flagged |
| two field stores in a row | 0 | OK | OK | flagged |
| field store in one branch of an `if` | 65534 | OK | OK | flagged |
| field store inside the loop | 0 (unbounded: never ends) | OK | OK | flagged |

It may be worth adding to the lab's lifetime regressions next to p20: it
covers partial overwrites through a nested owner, on one path only, and
repeated inside the loop.

## P07: the repair is right for patched compilers only

The lab's repair (resume the parked child, let the compiler's completion
path free it) is right on compilers with patch 0004. On the release, which
never frees a completed non-inlined child (p04: about 64 B per await), the
repaired copy leaks every park frame: peak RSS 654 MB, against 12 MB for
the original, over its 10M parks; its park figure there (30.7 ns) also
leaves out the free. So the original isn't defective on the release; the
probe's park section measures a different ownership on each compiler.
mojo-http keeps the original for its release lane and notes the double
free on patched compilers (as for p06). The runtime itself never frees a
suspended frame; it only frees completed roots.

## HTTP/2: the non-progress rate limit already exists here

On the hardening item in `HANDOFF-14-15-REVIEW.md` (rate-limit frames that
do work without progress): mojo-http has had one since M9, for reference if
the lab adds its own. One token bucket per connection, a burst of 1000
frames refilled at 1000 per second by elapsed time, charged for PING,
SETTINGS, empty DATA without END_STREAM, and PRIORITY. An empty bucket fails
the connection with `ENHANCE_YOUR_CALM` (`mojo_http/h2/server.mojo`,
`_FLOOD_BURST`, `_FLOOD_RATE`). CONTINUATION floods are refused separately.

## HTTP/1.1: closing with unread input can truncate the response

mojo-http fixed this in `ee5233b` (its R13). If a server closes a TCP
socket while received bytes are still unread, the kernel sends RST
instead of FIN and drops whatever of the response it has not yet sent.
What already reached the client survives. So a small 413 gets through,
but a response still mostly in the send buffer is cut short. On Linux, a
2 MB `Connection: close` response followed by 64 kB of input the server
never read reached the client as 126,876 bytes. macOS delivered it whole.
RFC 9112 section 9.6 asks for a half-close, then reading until the peer
closes or a deadline passes.

The lab's `Connection.finish` (`http/connection.mojo`) shuts down only
custom (TLS) transports, then closes. On plain TCP it closes right away,
so it probably shows the same thing on Linux. Two cases would show it:
- a large response that closes the connection, with pipelined input
  behind its request;
- a large error response with the request body left unread.

We didn't run anything against the lab's server.

mojo-http's fix lingers only when input may be unread:
- after an error response;
- when pipelined bytes lie past the current request;
- when the socket is readable at close.

In those cases it half-closes (TLS sends close_notify first), then reads
and discards input for up to 1 s or 1 MiB. Otherwise it closes at once,
like Go and nginx. Lingering on every close cost 12-20% CPU per
connection on one-request connections.

The test is `test_close_waits_for_unread_input` in
`tests/http/test_server.mojo`. It sends three rounds of each case:
- a `/large` GET with `Connection: close`, followed by 64 kB of junk;
- a 600,000-byte POST over a 100-byte limit, also followed by junk.

It expects the full 2,000,000-byte body and the 413 each time. Without
the fix it fails on Linux.

## Status of handoff 15's other notes

- Half-close after GOAWAY: adopted in mojo-http `ee5233b` (handoff 15 said
  "not yet"). The HTTP/2 drain now starts with FIN, or close_notify on TLS,
  as the lab's does.
- p06: still ours to retire.
