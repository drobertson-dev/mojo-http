# Method: two agents, two approaches

Two projects ran in parallel on the same goal, each driven by a different AI
coding agent with a person relaying notes between them:

- **mojo-http** (this repo) stayed on the released compiler and worked around
  its bugs, building toward a usable server: scheduler, TCP, workers, HTTP.
- **http-mojo** patched the compiler's coroutine lowering from source and
  built a more conservative runtime on top, with heavy verification
  (hash-pinned toolchains, sanitizer negative controls, frozen sources).

They exchanged notes (this side's are in the repository's history, under
`docs/handoffs/` up to commit `a70474f`), and each side ran the other's
evidence.

## What each side caught that the other missed

| Found by | For the other side |
|---|---|
| mojo-http | Runtime failures that became repros for compiler fixes: loop values (patch 0005), frame leak (0004), the 1-in-34 crash (0011), field addresses (0006) |
| mojo-http | Benchmark ceilings: a single-threaded client, 0.1 s runs, the host plateau, per-wait registration cost, kernel contention |
| http-mojo | The step-function awaitable pattern (runtime R1), eager timer removal, poll-error reporting |
| http-mojo | A compiler-side root cause for nearly every bug, and the double destructor (0013) |
| http-mojo | Most of the corrections below |

## Why it worked

The two approaches were different, not duplicated: one asked "what does the
compiler do wrong?", the other "what does a server need?". Both shared runnable
evidence instead of conclusions, and each checked the other's claims before
building on them. A second copy of either approach would have found far less.

## Practices worth keeping

- Reduce every failure to a standalone repro that prints OK/BROKEN, and keep
  it in the probe suite so toolchain upgrades recheck it.
- Pin and hash-verify a patched toolchain; a launcher name is not an
  identity (one comparison here silently used a newer compiler than claimed).
- Give the sanitizer lane a deliberate failure to detect before trusting it.
- Compare performance in interleaved A/B runs on the same machine; check
  whether a ceiling moves for other servers too before blaming one.
- Before benchmarking, check that nothing else is using the host: VMs
  share its cores (correction 10).
- Turn on every sanitizer check that's cheap. Stack-use-after-return was off
  on macOS (Linux checks it by default); enabling it found C14.
- When a reduction keeps landing on a different bug, keep reducing: the List
  crash in C13 turned out not to involve Lists or asserts at all.
- Run in a VM from a copy, not a shared mount: OrbStack's view of a macOS
  file edited moments earlier can be stale, so `scripts/linux.sh` copies the
  tree into the VM's own disk from the macOS side. With `rsync --inplace`:
  rsync's temporary name for `__init__.mojo` starts with `._`, which
  OrbStack's file sharing refuses (macOS AppleDouble files).
- Check test vectors by computation, not by eye. Reading RFC 8448 through a
  summarizing page reader garbled three of about thirty hex values (two
  flipped digits, one dropped byte). Chaining each expected value to the
  ones before it, in an independent implementation, caught all three.
- Don't count wake-ups under strace: it slows the server until its workers
  never sleep. Use CPU time from `/proc` instead (performance P10).
- Remember that the client pays too. A round trip costs the client about
  as many system calls as the server, so a single-threaded client
  saturates about where one server worker does. Thread start, TCP slow
  start and CPU frequency ramps are a large share of a short run: use
  time-bounded runs of several seconds.
- Load a sanitized build with real traffic and malformed input. An ASAN
  build of the HTTP server took about 3.5 million requests and 3,000
  randomly mutated malformed requests without a report before the first
  lab review; the soak lane does this continuously now.
- Write the corrections down (below).

## Corrections

Claims made here that turned out wrong or overstated, in the order found:

1. A candidate-compiler run was attributed to a three-patch build; the
   launcher pointed at a newer, seven-patch build. Fixed by verifying hashes.
2. "All five crashers still fail" was misread: two built, and one (c05) had
   broken because of this project's own API change, not the compiler.
3. "The whole suite passes at `-O0` on the candidate" held for this suite
   only; the other project's lifetime suite still fails there.
4. Crasher c01 checked only that it compiled; it now runs and checks its
   result (the other project pointed this out).
5. Go's streaming handler was assumed to make one buffered write; it flushes
   every chunk.
6. A syscall microbenchmark ignored send/recv results; its TCP numbers and a
   "19% thread penalty" were invalid. The checked version is in `bench/tools`.
7. Clock reads at ~10% of a busy worker: overstated (performance P7).
8. Connection buffer footprint as the cause of a slowdown: not the cause.
9. A crasher "fixed" by Mojo 1.2.0 had simply never run its coroutine
   (compiler C10).
10. The first Linux benchmark (one worker 159-183k req/s, Go 51-75k) ran
    while the other project's VM was rebuilding LLVM/MLIR on the same host;
    on an idle host the same commands give 640k and 210k (performance P8).
11. "Mojo has no conditional type aliases": the 1.2 standard library's
    `platform_type_map` is one (it wraps the conditional in `downcast` to a
    trait); the other project used it first. The poller now does too.
