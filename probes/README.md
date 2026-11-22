# Compiler probes: the compiler/runtime boundary

What Modular's Mojo compiler does with coroutines, and where it goes wrong:
the reproductions behind this project's compiler patches
([toolchain/](../toolchain/README.md)) and its reports upstream
([docs/upstream-reports/](../docs/upstream-reports/README.md)).

Written against **Mojo 1.1.0 (8189361e)** and rechecked on **1.2.0
(2016d0cd)**, macOS 27 arm64 (Apple M4) and, since 2026-10-25, Linux arm64
(Ubuntu 24.04), where every probe and crasher behaves the same; the
"Findings" tables describe 1.1.0 and "Rechecked on Mojo 1.2.0" lists what
changed. Two ways to run them:

```sh
pixi run probes                    # this project's compiler: every answer must be right
pixi run -e stock probes-stock     # Modular's 1.2.0: the faults, as the tables say
```

On this project's compiler every probe gives the right answer and every
crasher in `crashers/` builds and prints what it should (the runner fails
otherwise); on Modular's, the crashers are expected to *fail to build*.
`repros/` holds runtime-level reproductions that need `-I <repo root>`.

## How coroutines lower (from `--emit llvm`, probe p00)

The IR is already post coroutine-split: there are no `llvm.coro.*` intrinsics.
Each `async def` becomes a ramp plus a `_resume` state machine, and a heap
frame from `KGEN_CompilerRT_AlignedAlloc` (the bundled TCMalloc):

```text
frame = { i32 state, ptr resume_fn, ptr ctx_cb, ptr ctx_payload,
          ptr error_slot, ptr result_slot, <spilled locals...> }
```

- `co.get_callback_ptr` points at `(ctx_cb, ctx_payload)`, the 16-byte
  completion context. On completion a frame writes its result, then
  `musttail`-calls `ctx_cb(ctx_payload)`.
- `_suspend_async(body)` runs `body(handle)` with the **innermost** suspended
  frame, then returns from the resume function.
- `await child()` calls the child's `_hot_ramp` directly (no scheduler hop),
  passing `(parent_resume_fn, parent_frame)` as the child's context. Small
  children are inlined into the parent frame entirely.
- `co.destroy` is just `AlignedFree(frame)`. It runs no destructors.
- Frame sizes seen: 56-120 bytes for small coroutines.

## Findings

| Probe | Question | Result on 1.1.0 |
|---|---|---|
| p00_drive | Drive an `async def` without AsyncRT; park from a nested await | Works. Parked handle is the innermost frame; resuming it completes the chain back to us |
| p01_leak | Are frames reclaimed? | Root create/resume/destroy: no growth over 2M. Inlined children: no growth. Uses RSS; `malloc_zone_statistics` cannot see TCMalloc |
| p02_loop_suspend | Loop state across suspension | **`for` + suspension in the body is miscompiled**; `while` is fine |
| p03_live_state | What state survives suspension in a root? | `String`, structs, `List` (indexed), `if`/`else`, nested `while`: OK. Every `for` shape (`range`, `List`): BROKEN |
| p04_frame_reclaim | Non-inlined child that suspends | Works, but **leaks ~64 B per await**: nobody frees the child frame |
| p06_park_pattern (retired 2026-10-26) | Route suspension through a `@no_inline` park coroutine | Correct and leak-free when we free the park frame and resume the parent directly, but ~42 ns per park and still broken in `for`. Rejected |
| p07_costs | Costs | Inline suspend+resume **~1.9 ns**. Root create/run/destroy ~40 ns. 64 B alloc+free ~37-39 ns. Non-inlined call ~0.9 ns. (Its park section, p06's pattern, was removed with p06.) |
| p08_nested_noinline_loop | root -> `@no_inline` middle -> `@no_inline` leaf | **Runaway loop**: middle's resume path never stores the next state index before re-awaiting leaf |
| p09_always_inline_compose | `@always_inline async def` helpers | Works, including `String`/`List` locals before the first suspension, conditional suspension and nested awaits; no child frames |
| p10_errors_values | Raising roots, value/raising awaitables, `mut` params | Raising root: error delivered to our slot even after a suspension. Awaitables returning values: OK. Raising `__await__` caught in a coroutine: OK. `mut` struct param across suspensions: OK |
| p11_threads | Coroutines on native pthreads | 4 threads x 20k jobs: OK. A coroutine created on main and resumed on a worker: OK |
| p12_tls_cost | Reaching worker-local state | `_Global` lookup ~6 ns, `pthread_getspecific` ~1.2 ns, together ~7 ns |
| p13_fn_ptr_identity | Are thin fn pointers canonical? | **No**: an empty-bodied function yields different addresses at different sites. Never identify frames/tasks by comparing callbacks |
| p14_loop_reassign | Values modified in a suspending loop, used after it | **Silent miscompile**: with two or more such values used after the loop, one reads 0/garbage. One value is fine; `return` from inside the loop is fine. Also: a dead branch passing two loop-carried values to a call and reassigning both corrupts them |
| p15_multi_def_across_loop | A value reassigned (in or outside `try`) before a suspending loop and read in it | OK |
| p17_loop_field_condition_dtor | A destructible value reassigned in a `while` loop whose condition (or an early `if ...: return`) reads one of its fields; synchronous code | **Silent double destruction**: 4 copies, 7 destructor calls. A method-call condition or a local copy of the field is fine. Found by the http-mojo lab (HTTP body chunks released twice); not async-related |
| p18_stack_slot_after_resume | `List` indexing through a struct pointer before a suspending loop and again inside it (Mojo 1.2.0) | **Silent stale read**: correct output, but under ASAN (`detect_stack_use_after_return`) the resumed coroutine reads a stack slot of an earlier resume: the bounds check's `Optional[SourceLocation]` temporary, whose address was saved in the frame. Clean with `-D ASSERT=none` or with the indexing in a `@no_inline` helper. Found by the Linux ASAN lane in `tests/net/test_workers.mojo` |
| p19_var_arg_second_call | A register-passable `var` argument mutated by one method call, a loop, then a second call (Mojo 1.2.0) | **Silent miscompile**: with optimization the second call works on a stale copy (the argument doesn't advance, the result is garbage); `-O0` is right. Workaround: borrowed argument copied into a local. Found in the TLS ClientHello parser; also on the lab's `indirect19e` candidate |
| p20_field_store_after_mutating_call | A register-passable local: a `mut self` call, a field store, then a loop calling a `mut self` method returning the same type (Mojo 1.2.0) | **Silent miscompile**: the loop never runs; Mojo ends the local's stack-slot lifetime before the field store (C17). `-O0` is right. Workaround: assign a whole new value. Found by the http-mojo lab (its HelloRetryRequest check); also on its 20-patch candidate |
| p21_field_store_variants | Five more C17 shapes: the reader in a `Movable` owner, in a register-passable owner, two field stores, a field store in a branch, one in the loop (Mojo 1.2.0) | **Silent miscompile** in all but the `Movable` owner; `-O0` is right. `toolchain/checks/lifetime_scan.py` flags exactly the four broken functions |
| p22_raising_result_across_suspend | Register values from raising calls kept across a suspension in a raising root: a struct bound in a re-raising `try` with another value live; straight from the call; from a non-raising helper; computed after the wait; a String (Mojo 1.2.0) | **Silent miscompile** in the first (the struct's Bool reads False); the others are right. With an `Int` straight from the call it doesn't build (c11). A raising call's error flag is spilled into the value's frame slot; mojo-native-http's patch 0005 fixes it. Envelope rule 12. Found writing the API layer's AsyncDependency tests |
| p23_effect_before_exit_test | A `while True:` that does something, then leaves by one `break` under a `<` or `>` test of a counter it steps; synchronous code (Mojo 1.2.0) | **Silent miscompile**: what comes before the test runs one time fewer (4 sends for 5). `>=` is right. The `raise-for-loops` pass; upstream report 11, envelope rule 14, lint E7 |
| p24_nested_exit_test | The same loop with its one exit test inside another `if` (Mojo 1.2.0) | **Build failure** `'sccp' can only be run on operations with all single block regions` (the same pass) |
| p25_iterator_stops_on_equal | An iterator written like the standard range (a counter from 0, `StopIteration` when it equals the end) without range's clamp or its step of one; synchronous code (Mojo 1.2.0) | **Silent miscompile**: the loop stops when the counter is not below the end: no pass for an end below 0 (10 expected), 3 for a step of two past 5. `>=` in `__next__` is right. The `raise-for-loops` pass; upstream report 11, envelope rule 15, lint E8 |
| p26_for_else_over_range | A `for` over `range(n)` or `range(0, n)` with an `else` clause that does something (an append, a call); synchronous code (Mojo 1.2.0) | **Silent miscompile**: the clause never runs, also in the search loop that misses (1 append expected, 0 made). A flag tested after the loop is right, and so is the clause over a list. The `raise-for-loops` pass erases what stands in the loop's StopIteration handler; upstream report 11, envelope rule 16, lint E9 |
| p27_exit_under_known_condition | An `if` that leaves under a condition the optimizer knows on a pass it follows (`if k == 0: break`, `k` having started at 0), inside an arm of an `if`/`elif` chain, an `except` block, the `else` clause of a `try`, a `try` block after a statement that may raise, or a `comptime if`; also an `if`/`else` there that breaks on one side and continues on the other, whatever it tests, in a loop of three passes; synchronous code (Mojo 1.2.0) | **Silent miscompile** at the default optimization level: the function gives the answer of the pass that left, whatever its arguments are (1 for 0 and for 2; the loop is left though nothing was raised; 0 for 3 and for 33). Right at `-O0`, with a plain `if`/`else`, with a condition on an argument, and in a loop whose count is not known. The lint reports both shapes (E10). The SCCP pass keeps "control leaves here" when it comes out of an operation it does not model; upstream report 12, envelope rule 17. The nightly of 2026-11-21 has it right |
| p28_loop_that_makes_no_pass | A counted loop in an inlined function, every pass of which sets a variable to the same value and one of which returns (`found = 1`, `if i == 2: return found`), called so that the loop makes no pass; synchronous code (Mojo 1.2.0) | **Silent miscompile** at the default optimization level: the variable is taken to have the passes' value after the loop (1 for 0). Right at `-O0`, not inlined, and with nothing leaving the loop. The SCCP pass does not count the way past a for-loop among its ways out; upstream report 12, envelope rule 18. The nightly of 2026-11-21 still has it, in functions that are not inlined too |
| p29_set_before_known_return | A variable set just before a `return` the optimizer knows is taken on the first pass of a loop, and read after the `if` (Mojo 1.2.0) | **The build fails more often than not**, differently each time: a crash, or an error naming a parameter from elsewhere in the program (`# STOCK: no build`). When it builds the answers are right. The SCCP pass walks on past the `return` and reads memory that was never written; upstream report 12, envelope rule 19 |
| p30_slot_in_loop_that_returns | A variable set in a counted loop that returns on its first pass under a flag an earlier loop's `else` clause set, called so that the loop makes no pass | Right on Mojo 1.2.0. Here for the candidate lane: the lab's patches 0035 to 0038 got it wrong (another variable's value, or an assertion in the compiler, at `-O1` and above) until patch 0039 |
| p31_stack_value_address | The address of a value on the stack given to a function that isn't inlined: taken where the value is last mentioned (A), and with the value kept alive after the call (B) | A: the value has ended and the callee reads something else, **on every compiler** (the language's rule: envelope rule 8, lint E5). B: **Silent miscompile** on the stock release, however the value is kept (a transfer, a read, a second call): the call is a `tail call`, so LLVM drops or forwards the stores (finding C16's second form); heap memory is right. Right on the patched toolchain (patch 0020) |
| p16_field_after_suspend | A `String` local's fields, or a struct field, read after an `await` in a loop | **Build failure** `Instruction does not dominate all uses!` (the HTTP test-client failure; workaround: capture addresses/lengths before the first await). With the method as a non-inlined child instead, the release compiler segfaults |

### Crashers (fail to build)

| File | Trigger |
|---|---|
| c01_destructible_before_first_suspend | Awaited child creates and destroys a `String` before its first suspension -> compiler crash |
| c02_noinline_child_sync_path | `@no_inline` awaited child that completes without suspending -> `cannot guarantee tail call due to mismatched return types` |
| c03_await_raising_helper | `await` of any `async def ... raises` (even `@always_inline`) -> `'pop.cast_from_builtin' op cannot convert to scalar dtype bool` |
| c04_nested_noinline_after_suspend | Nested `@no_inline` awaits with a capturing suspension body -> compiler crash |
| c05_optional_result_wait_loop | A channel-receive-shaped inline awaitable (suspending wait loop with early returns) whose result struct holds an `Optional`, awaited in a loop -> `'pop.store' op failed to verify that pointer element type` (an index stored through a ui8 frame pointer; the same error the http-mojo lab gets at `-O0`). With an `Int` result it lowers |

| c06_asyncrt_list_index_loop | (Mojo 1.2.0) `List` indexing through a pointer before a `while` loop that awaits AsyncRT tasks, and after it -> compiler crash, message varies (use-list orders, bus error, `pop.store` verifier). Builds with `-D ASSERT=none` |
| c07_optional_before_first_await | (Mojo 1.2.0) Any `Optional[Int]` used before a coroutine's first `__await` -> compiler crash, message varies. After the `__await` or in a `@no_inline` helper it builds. c06 is this bug reached through `check_bounds`' `Optional[SourceLocation]` argument; c05's `Optional` result may be too |
| c08_indirect_async_call | Calling an `__async def` through a runtime function value (a table entry) and awaiting it -> `TODO: indirect calls to async functions not yet supported` (finding C8, Modular's MOCO-788). The acceptance test for the lab's implementation: it should print `direct 12 ... table 3 30 ... loop 68` |
| c09_indirect_async_handler_table | Same error as c08, for the shapes a handler table needs: raising callees, owned `String` arguments, a table in a struct, spawning the returned coroutine on the mojo_http runtime, a million indirect awaits without growth |
| c10_owned_arg_await | Awaiting a coroutine with an owned memory-only argument (`var String`, `var List`; a temporary, a moved local or a default), inlined or not -> `use of uninitialized value` (envelope rule 11). mojo-native-http's patches build it; their patch 0025 fixes the dead-storage read that came with that. Borrowed parameters build and are correct |
| c11_raising_result_across_wait | (Mojo 1.2.0) An `Int` returned by a raising call, live after a later `__await` in a raising root -> `'pop.store' op failed to verify that pointer element type` (envelope rule 12; the standalone reduction of the "raising root ... then awaits" item below). mojo-native-http's patch 0005 builds it |
| c12_associated_type_field | (Mojo 1.2.0) A field typed by a trait's associated type (`var value: Self.T.Out`) -> "use of uninitialized value" at its first use, at -O0 and -O3; mojo-native-http's toolchain too (it plans a repair). A type parameter defaulting to it (`V = T.Out`, `var value: Self.V`) builds: mojo_http.api's `Depends` uses that |
| c13_async_witness_register_arg | (Mojo 1.2.0) An `__async` trait method taking the trait's associated type (`value: Self.Out`), called from generic code, with a register-passable `Out` (`Int`) -> compiler crash; with the request context's sleep in the body, `cannot guarantee tail call due to mismatched return types` (finding C19). `ref value` in the trait and the conformance builds: mojo_http.api's `AsyncCleanup` takes that |
| c14_loop_on_awaited_status_field | (Mojo 1.2.0, found 2026-11-19.) `var st = __await box.next()` then `while st.code == 0: ...; st = __await box.next()`, the mailbox's wait -> the build never finishes, with no message (envelope rule 13; the lint's E6). The same loop over `sleep_ms` builds. `run.sh` stops a crasher's build after `CRASHER_BUILD_S` (300 s). Builds on the patched toolchain and prints 1. |
| c15_struct_fields_across_wait | (Mojo 1.2.0, found 2026-11-19 in a generated gRPC handler; reduced 2026-11-21.) A struct of three `Int`s that a call changes (`parse`), kept in a coroutine's frame and read after later suspensions inside an `@always_inline __async` trait method called from generic code, awaits in a loop -> `'pop.store' op failed to verify that pointer element type` (envelope rule 12 without `raises`). `tools/proto_to_mojo.py` keeps the message on the heap for that. Builds on the patched toolchain; the handler written this way serves the Kitchen checks there. |
| c16_loop_step_zero | (Mojo 1.2.0, found 2026-11-21.) A counting `while` whose step is a constant zero (`i += step`, `step = 0`), synchronous code -> compiler crash (a segmentation fault): the loop's passes are counted as the distance to its bound divided by its step (upstream report 11). Builds on the patched toolchain with patch 0035 and prints `c16 0`. |

c05 replaces `c05_same_call_both_arms`, which depended on the runtime's first
`Channel.recv` API and stopped compiling for an unrelated reason once that API
changed. The standalone reduction hits the frame-store failure first, so the
original "`List.append` in both `if`/`else` arms: `operand #0 does not
dominate`" report is no longer reproduced by a file here.

Found while building Milestone 1 (reproduced in the runtime's history, not
yet reduced to standalone files):
- A `Recv`-style awaitable returning a struct holding `Optional[T]`: keeping
  that result alive across a later `await` (or awaiting `reserve()` after it)
  crashes the compiler or fails with `'pop.union.bitcast' op operand #0 must
  be pointer to a parameterized union type, but got 'i64'` (c05 is the
  closest standalone reduction).
- An awaitable holding a generic value across its suspension and moving it
  out afterwards (`deinit self` / `var self` / `mut self` variants): lowering
  failure, compiler crash, or not accepted (`mut self` cannot bind the
  temporary).
- Owned (`var`) parameters on an `async def`: `use of uninitialized value
  '(expression temporary)'`, even for spawned roots.
- A raising root that calls a raising function with a string-literal
  argument and then awaits: `'pop.store' op failed to verify that pointer
  element type` at `-O3` (`tests/net/test_tcp_smoke.mojo` works around it
  with a non-raising root).

Also observed: `mojo build --no-optimization` crashes on these programs
("parsed use-list orders were invalid"), so there is no `-O0` escape hatch on
1.1.0. (The candidate below builds and passes the whole test suite at `-O0`.)

## Rechecked on Mojo 1.2.0 (2026-10-25)

Sources now use the 1.2 keyword spelling (`__async`/`__await`). Everything
not listed behaves as on 1.1.0.

| Probe | 1.1.0 | 1.2.0 |
|---|---|---|
| p02 `for` + suspension (`for i in range(n)` shapes) | broken | correct |
| p03 `for i in range(1, 4)`, `for x in List` across suspension | broken | still broken |
| p06 park pattern in `for range` | broken | correct |
| p00 nested child that prints before its first suspension | inlined, works | no longer inlined automatically: compiler crash (the c01 bug) unless the child is `@always_inline`, which the probe now is |
| p01/p04 non-inlined suspending child | ~64 B leaked per await | same |
| p08 nested non-inlined children | runaway loop | same |
| p14 values used after a suspending loop | one reads 0 | same; case 4 reads garbage |
| p16 fields read after an await in a loop | `does not dominate` | same |
| p17 field read in a loop condition, value reassigned | destroyed twice | same |
| c01, c02, c04, c05 | fail to build | same |
| c03 awaited raising helper | fails to build | the old file (which never ran the coroutine) built; rewritten to run it, it fails as before (= modular/modular#7257, open) |
| whole test suite at `-O0` | compiler crash | compiler crash (segfault) |

Upstream status the same day: none of the compiler lab's patches is in
Modular's open-source compiler; the coroutine frame construction is being
replaced (new code behind an off-by-default option). Independently reported:
#7257 (c03), #7361 (c02 in a raising coroutine), #6527 (`-O0`). Not reported
by anyone yet: p14/r01, p04, p08, p16, p17, and the two found on 1.2.0, p18
and c06/c07 (drafts 04 and 05 in `docs/upstream-reports/`; #7249 may be
c07).

## Candidate compiler lane

Current (2026-10-25): the lab's series rebased onto the `mojo/v1.2.0` tag
(527d069ee1; compiler `4280c28f...`, frozen as `mojo12-frozen-4280c28f`).
With it all 71 tests pass, and every probe and crasher is correct except c03
(awaited raising helper) and p06 (double free, expected after 0004). The
lab's next build the same day (`owned12-frozen-75bbbb42`) adds raising await,
owned `__async` arguments and closure captures: c03 then runs correctly. The
upstream-report repros 01-04 are all correct on it too. c06 and c07 build and
run correctly on all three of the lab's 1.2 builds; p18 still reads the dead
stack slot under ASAN on every one of them.

Later the same day the lab added patch 0017 (stack storage whose address
crosses a suspension moves into the frame) and selected
`lifetime17-mac1-frozen-56bebc73` (macOS) and `lifetime17-linux1-frozen-fcf16559`
(Linux). Checked here on both platforms (the Linux snapshot copied into
mojo-http's VM and hash-checked against the lab's manifest): all 71 tests
pass normally and under ASAN with stack-use-after-return checks; p18, the
report-05 repro and `tests/net/test_workers.mojo` without its `@no_inline`
workaround are ASAN-clean, while the release compiler still reports p18 in
the same harness; all seven crashers build and print correct results.
Frame sizes in `examples/hello_server.mojo` are unchanged. p06 and p07's
park section free a child frame the compiler now frees too (since 0004):
Linux's allocator aborts on the double free in both, macOS's lets p07 pass.

Patch 0018 (same night) follows the address through loop arguments, yields,
any pointer-typed result and pointer-to-integer casts. Its builds
(`lifetime18d-mac1-frozen-09068f72`, `lifetime18d-linux1-frozen-1844862a`)
give the same results as above on both platforms. Patch 0019 (indirect async
calls; builds `indirect19e-mac1-frozen-e37753ff` and
`indirect19e-linux1-frozen-db914ecf`, 2026-10-26) adds c08 and c09 to the
crashers that build and run correctly; everything else is unchanged, frame
sizes included. A `Span` over stack
storage carried across an `__await` (a struct holding the address) is
correct under ASAN on both the release compiler and 0018. One frame grew:
the hello server's streaming `ticker`, which formats a `String` before each
`__await`, from 184 to 208 bytes; the runtime's and the TCP tests' frames are
unchanged. The new field is that `String` (`{ ptr, i64, i64 }`, stored
inline). `Stream.send` turns its pointer into an `Int`, and 0018 counts a
pointer-to-integer cast as an escape. Here that is overhead, not a fix: the
first send step copies the bytes, and the resumed steps never read the
address. But the integer does cross the suspension, and the compiler can't
see that a `@no_inline` callee never dereferences it. A sound narrowing
seems to need interprocedural knowledge, something like LLVM's
`nocapture`.

The older tables below are for the lab's builds from source of 2026-09-25
(bare `async`/`await` era).

`pixi run test-candidate` reruns the tests and probes with the http-mojo
compiler lab's validated source build: upstream revision `4685fc8` plus their
patch series `compiler-lab/patches/m4-series` (0000 build fix; C++ repairs
0002 hot-resume state, 0004 reclaim hot child frame, 0005 store all spilled
results, 0006 local rematerialization, 0007 live pruning anchors, 0008
preserve hot-ramp site IDs, 0009 map unmarked frame allocations, 0011 order
hot-state pruning by IR, 0012 publish an immediately completing child before
resuming its parent, 0013 match the lifetime pass's dry run to its destructor
insertion; 0003/0010 tests). Since the lab's Milestone 3 the selected compiler
is a frozen copy; currently `build/compiler-lab/m4-lifetime-frozen-bf8d6ac4`
(compiler SHA-256 `bf8d6ac4...`). `scripts/candidate.sh` checks every artifact
hash in their `validated-candidate.json` before and after the run and holds a
shared lock on the lock file the manifest names (it skips while they
re-freeze or rebuild).

Results on 2026-09-26 (M3 candidate for the `-O0`/`-O2` row; everything
else rechecked on the M4 candidate):

| Probe | Release 1.1.0 | Candidate (M4) |
|---|---|---|
| p02 / p03 `for` loops across suspension | broken | correct (fixed upstream before their patches) |
| p04 non-inlined suspending child | ~64 B leaked per await | 0 (0004) |
| p08 nested non-inlined children | runaway loop | correct (0002) |
| p14 values used after a suspending loop | one reads 0/garbage | correct (0005) |
| repros/r01 struct returned from a retry loop | `gen` field reads 0 | correct (0005) |
| p16 fields read after an await in a loop | `does not dominate` | correct (0006) |
| p17 field read in a loop condition, value reassigned in the loop | destroyed twice (7 drops for 4 copies) | correct (0013) |
| c01 destructible before the first suspension | compiler crash | correct (102, 1) at `-O0`, `-O2`, `-O3`. On the M2 candidate it built at `-O3` in 33 of 34 tries and one build segfaulted; the lab traced that to hot-state pruning erasing an operation before its nested operations (0011; it crashed reliably at `-O0`/`-O2`) |
| c04 nested `@no_inline` awaits | compiler crash | correct (3, 3) |
| c05 Optional result from a wait-loop awaitable | frame-store verifier error | correct |
| c02 `@no_inline` child that can finish without suspending | `musttail` return-type mismatch | correct (42; 0012) |
| c03 awaited raising helper | `pop.cast_from_builtin` bool | same (general raising await is out of their scope) |
| p06 park pattern (frees the child frame itself) | works | crashes: double free, since the parent now frees it (expected) |
| Whole test suite at `-O0` and at `-O2` | compiler crash | all 70 tests pass |

All 70 tests pass under both compilers at the default optimization level.
`-O0`/`-O2` are not fixed in general: the lab's own M0 lifetime suite still
fails at those levels (an empty struct stored through a `scalar<index>`
pointer).

Rechecked 2026-10-26 on the lab's 20-patch candidate
(`tail20-mac2-frozen-c7bf1d7e`): all 16 test files (157 tests; this said
163, a miscount the lab caught) pass at the
default level; every probe is correct except p06 (the double free above) and
p20 (C17, broken on the release too); crashers c01-c09 all build, and run by
hand each prints its expected result. At `-O0`, 14 of 16 test files pass:
both HTTP/2 files abort freeing a pointer that was never allocated, in
`HpackTables.__init__`. `repros/r02_init_nested_loop_O0.mojo` reduces it (C18;
every lab 1.2 snapshot fails it at `-O0`, the release doesn't).

And on its 23-patch candidate (`c17c18-mac3-frozen-f40ea9cf`, patches
0021-0023 for C17 and C18), the same evening: all 16 test files (158 tests)
pass at the default level and at `-O0`; every probe is correct except p06,
p20 and p21 included (p21 also at `-O0`, `-O3`; its IR scans clean); c01-c09
run by hand each print their expected result. The lab also repaired p07
for its compilers (resume the parked child instead of freeing it): right
there, but on the release that version leaks every park frame (peak RSS
654 MB against 12 MB), so ours stays as it is for the release lane. Its
park figure on a patched compiler includes a double free that macOS's
allocator lets through.

## Harness pitfalls (ours, not the compiler's)

- A stack local reached only through `unsafe_origin_cast[MutUntrackedOrigin]()`
  is dead to ASAP destruction after the cast; its slot gets reused. Heap
  allocate shared state or keep the owner alive with `_ = owner`.
- Reading a local through a `mut` argument while a coroutine writes it through
  a raw pointer is UB (`mut` is `noalias`). Read through the pointer.
- An `ExecPtr` from `rt.executor()` does not keep the `Runtime` alive: after
  the runtime's last use it is destroyed (ASAP) and reads through the pointer
  are use-after-free. TCMalloc hid this; the ASAN lane (`pixi run sanitize`)
  caught it in two tests. End such tests with `_ = rt^`.
- An out-of-bounds loop the optimizer can see (for an ASAN negative control)
  may be compiled into an infinite loop instead of a checked access; hide the
  index from the optimizer (`@no_inline` reader, runtime-dependent offset).
- LLVM elides coroutine frames and alloc/free pairs when creation and
  destruction are both visible; hide them behind `@no_inline` when measuring.
- Under ASAN, set `quarantine_size_mb=0` before reading RSS for a leak. With
  the default quarantine, RSS grew 428 MB without any leak.

## What the runtime takes from this

See `docs/ASYNC-ENVELOPE.md`. In short: tasks are root
coroutines we own; every wait is an inline awaitable; composition uses
`@always_inline async def`; no `await` inside `for`; no awaited raising
helpers; the executor records the current task before each resume instead of
walking frames or comparing callback pointers.

## Retired probes (2026-10-26)

p06_park_pattern routed each suspension through a `@no_inline` park
coroutine whose frame the caller freed by hand. That was correct on the
release, which never frees a completed child frame (p04), and the pattern
was rejected in Milestone 0 (~42 ns per park, still broken in `for`). On
compilers that free completed children themselves (the http-mojo lab's,
since its patch 0004) the frame is freed twice, so the probe crashed there
by design. It is gone (see git history before `p06` was removed), and so is
p07's section that timed the same pattern. The runtime never frees a
suspended frame; it only frees completed roots.


## Checking a nightly

To see what a Mojo nightly has fixed without moving this project's pin, make
a throwaway Pixi workspace somewhere outside the repository:

```toml
[workspace]
name = "nightly-probe"
channels = ["https://conda.modular.com/max-nightly", "conda-forge"]
platforms = ["osx-arm64"]  # or the platform you're on

[dependencies]
mojo = "*"
aws-lc = "==5.12.0"
```

and run the probes and the tests through it, so that its standard library is
the one found (its `mojo` run directly can't locate `std`):

```sh
pixi run --manifest-path /path/to/ws/pixi.toml sh -c \
    "cd /path/to/mojo-http && MOJO=mojo OUT=/tmp/nightly-probes sh probes/run.sh" > nightly.log
pixi run probes > stock.log
diff <(grep -E "OK|BROKEN|BUILT|failed as expected" stock.log) \
     <(grep -E "OK|BROKEN|BUILT|failed as expected" nightly.log)
```

`run.sh` prints a crasher's expected message, not what the compiler said: read
`c*.log` in the output directory for that. The same with `tests/run.sh` shows
how far the code is from building on that nightly. The last check is the table
at the top of [the async envelope](../docs/ASYNC-ENVELOPE.md).
