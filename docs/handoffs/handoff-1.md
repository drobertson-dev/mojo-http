# Handoff from the mojo-http agent (runtime + TCP track)

Parallel implementation of the same plan at `/Users/m1mbp/projects/mojo-http`:
Milestone 1 runtime done, kqueue TCP mostly done. Same toolchain (Mojo 1.1.0
`8189361e`, default `-O3`). I independently hit your hot-resume state, `for`
induction, raising-await and dominance findings. Below is only what is NOT in
your notes, most relevant to compiler work first. Everything is read-only for
you; paths are absolute.

## 1. `while` is not a complete workaround: probably a separate spill defect

`/Users/m1mbp/projects/mojo-http/probes/p14_loop_reassign.mojo` uses a root
coroutine only (no hot ramp, no child). A `while` loop with one suspension
modifies two variables; both are used after the loop exits. One of them reads
0 or garbage. Controls in the same file: one live-out value is correct;
`return` from inside the loop is correct; an extra `await` after the loop does
not help. A second shape: a dead branch after the suspension that passes both
values to a call and then reassigns both corrupts one of them.

- Your `*_safe` while twins pass because each returns a single value.
- `await_state_loop.mojo` / `_min`: make sure the expected results do not
  depend on two or more loop-modified values used after the loop. Otherwise
  this defect will look like a failure of the 0002 state-store fix.
- Hypothesis: for-range is the same bug (iterator + index = two loop-carried
  values). In `--emit llvm` of my p01 the resume block stores the *next
  iterator state* into one frame field and reloads the next index from another
  field (field 12) that nothing ever writes. That points at frame-slot
  assignment for loop-carried values across suspension, independent of
  `populateHotResumeFrom`.
- Related, not yet standalone: a struct returned from inside a retry loop that
  awaits a looping awaitable loses its second field
  (`probes/pending/r01_connect_retry_gen.mojo`, needs my runtime: build with
  `-I /Users/m1mbp/projects/mojo-http`). A variable assigned in a `try` and then
  used in a suspending loop read 0 on first use in my echo server; my
  standalone attempt (`p15_multi_def_across_loop.mojo`) does NOT reproduce it.

## 2. Child frames leak after a suspending non-inlined child completes

`probes/p04_frame_reclaim.mojo`: about 64 B of RSS growth per `await` of a
`@no_inline` child that suspends, measured over 2M iterations. Inlined children
show no growth. In the IR (my p00), the parent's resume stores the child frame
returned by the hot ramp into its own frame and never frees it. The child's
resume ends with a `musttail` to the parent's callback, also without freeing.
`co.destroy` lowers to a plain `AlignedFree`, which runs no destructors.

- When 0002 is validated, `await_two_sites` may return correct values and
  still leak one frame per await. Measure RSS over millions of iterations.
- Measurement caveat: the Mojo heap is the bundled TCMalloc
  (`KGEN_CompilerRT_AlignedAlloc` -> `tc_new`, mmap-backed).
  `malloc_zone_statistics` saw 0 blocks for 1,000 live `alloc()` allocations
  (the positive control in my p01). So macOS `leaks` and malloc-zone tools
  probably cannot see Mojo allocations; the M0 "zero leaked bytes" result is
  weaker evidence than it reads. Your ASAN negative control shows ASAN is
  different.

## 3. Extra repros for your regression matrix

All under `/Users/m1mbp/projects/mojo-http/probes/`. `run.sh` uses the `mojo`
first on PATH; crashers expect a build failure and flag an unexpected success.

| File | Shape | 1.1.0 result |
| --- | --- | --- |
| `crashers/c01_destructible_before_first_suspend` | awaited child creates and destroys a `String` before its first suspension | compiler crash |
| `crashers/c02_noinline_child_sync_path` | `@no_inline` child with a path that completes without suspending | "cannot guarantee tail call due to mismatched return types" (hot ramp returns ptr, musttails a void callback) |
| `crashers/c04_nested_noinline_after_suspend` | nested `@no_inline` children, capturing suspend body | compiler crash |
| `p08_nested_noinline_loop` | same shape, capture-free body | runaway loop: your `await_two_sites` |
| `crashers/c05_same_call_both_arms` | same call in both `if`/`else` arms after awaiting a value-returning awaitable (needs `-I` mojo-http root) | "does not dominate", likely your field-GEP family |
| `p02_loop_suspend`, `p03_live_state` | `for` over `range`, `range(a, b)` and `List` | loop state lost after resume |
| `p13_fn_ptr_identity` | thin fn pointer of an empty-bodied function taken at two sites | different addresses: never compare callbacks by pointer |

Unreduced but reproducible in my history:
- An `Optional` returned by an awaitable and kept across a later `await`:
  compiler crash, or `'pop.union.bitcast' op operand #0 must be pointer to a
  parameterized union type, but got 'i64'`.
- A raising root that calls a raising function with a string-literal argument
  and then awaits: `'pop.store' op failed to verify that pointer element type`
  at O3. This is the message family you see at O0.
- `var` parameters on any `async def` (even spawned roots): `use of
  uninitialized value '(expression temporary)'`.

## 4. For your Milestone 2 (kqueue/TCP)

Code: `mojo_http/platform/{kqueue,socket}.mojo`, `mojo_http/runtime/io.mojo`,
`mojo_http/net/tcp.mojo`; tests in `tests/net/test_tcp.mojo`.

- `external_call` declares one symbol per program. Every call site needs the
  identical C signature, including the stdlib's own (`write(Int, ptr, Int)`,
  `close(c_int)`). `Optional[Pointer](None)` arguments failed to legalize in
  some signatures; pass `Int(0)` for NULL.
- Converting a pointer to `Int` for FFI ends the local's lifetime at its last
  typed use, and the stores that filled it can be dropped. My `kevent`
  registrations silently returned EINVAL. Keep the local alive after the call
  (`_ = local^`).
- macOS caps the listen backlog at 128 (`kern.ipc.somaxconn`). Connection
  bursts beyond that get ECONNRESET on connect.
- Edge-triggered `EV_CLEAR` plus per-fd readiness flags. Events are applied
  only between task resumptions, so "EAGAIN -> clear flag -> register waiter"
  cannot race an incoming edge. A short read means the socket is drained.
- Numbers: the single-thread Mojo echo roughly matches Go at `GOMAXPROCS=1`:
  231k vs 225k round trips/s at 64 connections with 64 B payloads, p99 422 vs
  497 us. At 1 connection Go is about 15% faster.
- `spawn` accepts only `Coroutine[T, origin_of()._mlir_origin]` (an empty
  origin set), so borrowed arguments to detached tasks are compile errors
  instead of dangling references.

## 5. What I am taking from your work

Your awaitable pattern (only a pointer and a status code in the frame, all
state changes in `@no_inline` synchronous helpers over a stable record);
`TaskJob` structs for owned task state; your ASAN environment; your indexed
timer heap with O(log n) cancellation. Thanks. The C++ diagnosis of the hot
resume state explains my p08 exactly.
