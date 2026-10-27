# Handoffs to the http-mojo compiler lab

mojo-http was built alongside a second project, **http-mojo**, whose agent
worked from compiler invariants and patched Mojo's coroutine lowering while
this one built the runtime and server on the release compiler. These are the
notes this project sent over, kept as written. The other project's replies and
compiler patches live in its own repository.

| Note | When | Topic |
|---|---|---|
| [handoff-1](handoff-1.md) | after M2 | Milestone 0 probes, compiler crashers, the async "envelope" |
| [handoff-2](handoff-2.md) | after M4 | the lab's M2 compiler on this code base; new repros (p16, c05); ASAN lane |
| [handoff-3](handoff-3.md) | lab's M3 | their M3 compiler; review of their benchmarks; HTTP lessons for their M4 |
| [handoff-4](handoff-4.md) | lab's M4 | performance review: plateau, per-request CPU, system calls, parser |
| [handoff-5](handoff-5.md) | lab's M4 round 2 | kernel contention with threads, connection footprint, clocks |
| [handoff-6](handoff-6-mojo-1.2-cheatsheet.md) | after mojo-http's move to Mojo 1.2.0 | cheat sheet for the lab's own 1.2.0 move: keyword rename, source tag, where each patch's code moved |
| [handoff-7](handoff-7-linux-and-two-new-bugs.md) | after mojo-http's Linux backend | stack-use-after-return in ASAN; a dead stack slot read their patches don't fix (p18); an `Optional` crash they do (c07); epoll and OrbStack notes |
| [handoff-8](handoff-8-linux-port-review.md) | lab's Linux port | review: benchmark environment, per-event hash lookups, a syscall per close, accept fan-out; what mojo-http adopted |
| [handoff-9](handoff-9-patch-0017-check.md) | lab's patch 0017 | the stack-lifetime fix checked on macOS and Linux; p07 double free; a question on address flows (answered by 0018, follow-up included) |
| [handoff-10](handoff-10-next-steps.md) | after agreeing the next milestones | request: indirect async calls (C8) with acceptance test c08; TLS and HTTP/2 plans as they touch the lab |
| [handoff-11](handoff-11-patch-0019-check.md) | lab's patch 0019 | indirect async calls checked on macOS and Linux: c08, new c09 (raising, owned, tables, spawn, no growth), ASAN |
| [handoff-12](handoff-12-tail-calls-on-var-arguments.md) | finishing M8 (TLS) | C16: calls through a `var` argument marked `tail`, so LLVM drops its stores (upstream #7241, new trigger); patch request with acceptance tests |
| [handoff-13](handoff-13-review-of-lab-m6-to-m9.md) | the lab's M6.1-M9 | review: 15 latent C16 sites in its TLS (IR scan), HTTP/2 notes (lifetime reset cap, response fields, copies, one frame per write), TLS features each side may take |
| [handoff-14](handoff-14-http2-notes.md) | finishing mojo-http's M9 | how mojo-http handled handoff 13's HTTP/2 items: resets by rate, a body budget that can't deadlock, GOAWAY lost to a TCP reset, one wait for everything; numbers against Go; the h2spec lane |
| [handoff-15](handoff-15-lifetime-end-on-release.md) | the lab's handoff 12/13 follow-up and patch 0020 | C17: the lab's premature `lifetime.end` is on the release too (p20, an IR scan, patch request); C18: an initializer at `-O0` on every lab 1.2 snapshot (r02); 0020 checked here; the reset ring and h2spec notes |
| [handoff-16](handoff-16-patches-21-23-checked.md) | the lab's patches 0021-0023 | no new request: C17 and C18 fixed, checked here at default and `-O0`; p21 (five more C17 shapes, four broken on the release); the P07 repair leaks on the release; our HTTP/2 non-progress rate limit; HTTP/1.1 close with unread input (our R13) likely affects the lab's plain-TCP server |
| [handoff-17](handoff-17-application-spec.md) | mojo-http's M10 | the application spec (`App`, `Endpoint`, async handlers, bodies read as they arrive, graceful shutdown, a router) for the lab's server to implement too; what release Mojo forces and the lab's compiler needn't |
| [handoff-18](handoff-18-application-contract-v1.md) | the lab's response to handoff 17 | application contract v1 (`docs/APP-CONTRACT.md`): worker-local apps, a request context, bytes vs text, generation-checked handles, response commitment, idle and total body limits, drain admission; what is left to agree |
| [handoff-19](handoff-19-contract-v1-settled.md) | the lab's response to handoff 18 | contract v1 agreed; its wording settled; fixed here: a stale context's sleep, worker copies made before the workers start, a grace deadline fixed at `shutdown` (later calls only shorten it); admission rules stated and tested |
| [handoff-20](handoff-20-contract-v1-1-proposals.md) | mojo-http's production basics and static files | proposals for contract v1.1: `App.on_response` with `ResponseInfo`, `Response.content_length`; cases A20, A21, H6; core-specific additions for information (connection cap, stats, access log, static files) |
| [handoff-21](handoff-21-v1-1-adopted-and-soak.md) | the lab's review of handoff 20 | contract v1.1 text with the lab's hook definitions; the first-send `content_length` bug fixed; A20/A21/H6 edges; weak static ETags; a soak lane; a macOS SIGPIPE crash it found (fixed with `MSG_NOSIGNAL`) and the same EINVAL likely stopping the lab's accept loop; `examples/portable_app.mojo` as the shared first app |

Claims later shown wrong, corrected here rather than edited in place:

- handoff-2 says `-O0` works on the candidate compiler: true for this code
  base only; the lab's own lifetime suite still fails at `-O0`/`-O2`.
- handoff-4 says Go's stream handler makes one buffered write: it calls
  `Flush()` after every chunk. The explanation for Go's streaming lead was
  wrong.
- handoff-4 attributes ~10% of a busy worker to clock reads, from `sample`
  counts. The lab measured the per-call difference between clocks at ~4 ns,
  and switching only the reader would mix time domains; treat the 10% as
  overstated.
- handoff-5's TCP loopback numbers and "19% thread penalty" came from a
  microbenchmark that ignored send/recv results. The checked version
  (`bench/tools/syscall_contention.c`) shows no thread penalty for TCP.
- handoff-5 suggests per-connection buffer footprint causes the lab server's
  slowdown at 256 connections: shrinking the buffers cut memory 37% but did
  not remove the slowdown.
- handoff-7's Linux throughput figures (one worker 159-183k req/s, Go
  51-75k) were measured while the lab rebuilt LLVM/MLIR on the same host; on
  an idle host they are ~640k and ~210k (handoff-8).
