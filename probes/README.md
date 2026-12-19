# Compiler probes: the compiler/runtime boundary

What Modular's Mojo compiler does with coroutines, and where it goes wrong:
the reproductions behind this project's compiler patches
([toolchain/](../toolchain/README.md)) and its reports upstream
([docs/upstream-reports/](../docs/upstream-reports/README.md)).

Written against **Mojo 1.1.0 (8189361e)** and rechecked on **1.2.0
(2016d0cd)**, macOS 27 arm64 (Apple M4) and, since 2026-10-25, Linux arm64
(Ubuntu 24.04), where every probe and crasher behaves the same; the
"Findings" tables describe 1.1.0 and "Rechecked on Mojo 1.2.0" lists what
changed. Since 18 December 2026 the project's compiler is built on **1.3.0
(421b1046)** and the stock lane runs that release, on Linux x86-64:
"Rechecked on Mojo 1.3.0" lists what it fixes and what it keeps. Two ways
to run them:

```sh
pixi run probes                    # this project's compiler: every answer must be right
pixi run -e stock probes-stock     # Modular's 1.3.0: the faults it still has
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
| p17_loop_field_condition_dtor | A destructible value reassigned in a `while` loop whose condition (or an early `if ...: return`) reads one of its fields; synchronous code | **Silent double destruction**: 4 copies, 7 destructor calls. A method-call condition or a local copy of the field is fine. Found as HTTP body chunks released twice; not async-related |
| p18_stack_slot_after_resume | `List` indexing through a struct pointer before a suspending loop and again inside it (Mojo 1.2.0) | **Silent stale read**: correct output, but under ASAN (`detect_stack_use_after_return`) the resumed coroutine reads a stack slot of an earlier resume: the bounds check's `Optional[SourceLocation]` temporary, whose address was saved in the frame. Clean with `-D ASSERT=none` or with the indexing in a `@no_inline` helper. Found by the Linux ASAN lane in `tests/net/test_workers.mojo` |
| p19_var_arg_second_call | A register-passable `var` argument mutated by one method call, a loop, then a second call (Mojo 1.2.0) | **Silent miscompile**: with optimization the second call works on a stale copy (the argument doesn't advance, the result is garbage); `-O0` is right. Workaround: borrowed argument copied into a local. Found in the TLS ClientHello parser; also on the patched `indirect19e` candidate |
| p20_field_store_after_mutating_call | A register-passable local: a `mut self` call, a field store, then a loop calling a `mut self` method returning the same type (Mojo 1.2.0) | **Silent miscompile**: the loop never runs; Mojo ends the local's stack-slot lifetime before the field store. `-O0` is right. Workaround: assign a whole new value. Found in a HelloRetryRequest check; also on the 20-patch candidate |
| p21_field_store_variants | Five more shapes of p20's fault: the reader in a `Movable` owner, in a register-passable owner, two field stores, a field store in a branch, one in the loop (Mojo 1.2.0) | **Silent miscompile** in all but the `Movable` owner; `-O0` is right. `toolchain/checks/lifetime_scan.py` flags exactly the four broken functions |
| p22_raising_result_across_suspend | Register values from raising calls kept across a suspension in a raising root: a struct bound in a re-raising `try` with another value live; straight from the call; from a non-raising helper; computed after the wait; a String (Mojo 1.2.0) | **Silent miscompile** in the first (the struct's Bool reads False); the others are right. With an `Int` straight from the call it doesn't build (c11). A raising call's error flag is spilled into the value's frame slot; the toolchain's patch 0005 fixes it. Envelope rule 12. Found writing the API layer's AsyncDependency tests |
| p23_effect_before_exit_test | A `while True:` that does something, then leaves by one `break` under a `<` or `>` test of a counter it steps; synchronous code (Mojo 1.2.0) | **Silent miscompile**: what comes before the test runs one time fewer (4 sends for 5). `>=` is right. The `raise-for-loops` pass; upstream report 11, envelope rule 14, lint E7 |
| p24_nested_exit_test | The same loop with its one exit test inside another `if` (Mojo 1.2.0) | **Build failure** `'sccp' can only be run on operations with all single block regions` (the same pass) |
| p25_iterator_stops_on_equal | An iterator written like the standard range (a counter from 0, `StopIteration` when it equals the end) without range's clamp or its step of one; synchronous code (Mojo 1.2.0) | **Silent miscompile**: the loop stops when the counter is not below the end: no pass for an end below 0 (10 expected), 3 for a step of two past 5. `>=` in `__next__` is right. The `raise-for-loops` pass; upstream report 11, envelope rule 15, lint E8 |
| p26_for_else_over_range | A `for` over `range(n)` or `range(0, n)` with an `else` clause that does something (an append, a call); synchronous code (Mojo 1.2.0) | **Silent miscompile**: the clause never runs, also in the search loop that misses (1 append expected, 0 made). A flag tested after the loop is right, and so is the clause over a list. The `raise-for-loops` pass erases what stands in the loop's StopIteration handler; upstream report 11, envelope rule 16, lint E9 |
| p27_exit_under_known_condition | An `if` that leaves under a condition the optimizer knows on a pass it follows (`if k == 0: break`, `k` having started at 0), inside an arm of an `if`/`elif` chain, an `except` block, the `else` clause of a `try`, a `try` block after a statement that may raise, or a `comptime if`; also an `if`/`else` there that breaks on one side and continues on the other, whatever it tests, in a loop of three passes; synchronous code (Mojo 1.2.0) | **Silent miscompile** at the default optimization level: the function gives the answer of the pass that left, whatever its arguments are (1 for 0 and for 2; the loop is left though nothing was raised; 0 for 3 and for 33). Right at `-O0`, with a plain `if`/`else`, with a condition on an argument, and in a loop whose count is not known. The lint reports both shapes (E10). The SCCP pass keeps "control leaves here" when it comes out of an operation it does not model; upstream report 12, envelope rule 17. The nightly of 2026-11-21 has it right |
| p28_loop_that_makes_no_pass | A counted loop in an inlined function, every pass of which sets a variable to the same value and one of which returns (`found = 1`, `if i == 2: return found`), called so that the loop makes no pass; synchronous code (Mojo 1.2.0) | **Silent miscompile** at the default optimization level: the variable is taken to have the passes' value after the loop (1 for 0). Right at `-O0`, not inlined, and with nothing leaving the loop. The SCCP pass does not count the way past a for-loop among its ways out; upstream report 12, envelope rule 18. The nightly of 2026-11-21 still has it, in functions that are not inlined too |
| p29_set_before_known_return | A variable set just before a `return` the optimizer knows is taken on the first pass of a loop, and read after the `if` (Mojo 1.2.0) | **The build fails more often than not**, differently each time: a crash, or an error naming a parameter from elsewhere in the program (`# STOCK: no build`). When it builds the answers are right. The SCCP pass walks on past the `return` and reads memory that was never written; upstream report 12, envelope rule 19 |
| p30_slot_in_loop_that_returns | A variable set in a counted loop that returns on its first pass under a flag an earlier loop's `else` clause set, called so that the loop makes no pass | Right on Mojo 1.2.0. Here for the candidate lane: patches 0035 to 0038 got it wrong (another variable's value, or an assertion in the compiler, at `-O1` and above) until patch 0039 |
| p31_stack_value_address | The address of a value on the stack given to a function that isn't inlined: taken where the value is last mentioned (A), and with the value kept alive after the call (B) | A: the value has ended and the callee reads something else, **on every compiler** (the language's rule: envelope rule 8, lint E5). B: **Silent miscompile** on the stock release, however the value is kept (a transfer, a read, a second call): the call is a `tail call`, so LLVM drops or forwards the stores; heap memory is right. Right on the patched toolchain (patch 0020) |
| p32_hot_child_loop_before_first_await | (This project's toolchain before its patch 0047, found 2026-11-29 with generated programs.) An awaited child that is not inlined, with a loop before its first await and a local kept across that await | **Silent miscompile** at `-O0`, `-O1` and `-O3`: the child's hot ramp stored each of the loop's variables into the frame's first slot, so the local came back as the loop's last sum (`x 1026` for `1004`). Where the slot's type differs the build is refused (`crashers/c23`). Modular's 1.2.0 does not build such a child. Built and run at each of the three levels |
| p33_resume_after_unreached_await | (This project's toolchain before its patch 0048, found 2026-11-29 with generated programs.) A coroutine whose `try` body always raises once its helper is inlined, with a `finally` (or `else`) clause that awaits and more awaits after the `try` | **Silent miscompile** at `-O1` and above: the suspension point in the clause's unreached copy was erased after the points were numbered, and each later one stored a number one higher than its case. A resume began the coroutine again from its first line, or went on one await too far, past the lines that make a `List` it then reads |
| p34_many_awaits_through_a_value | (This project's toolchain before its patch 0052, found 2026-11-29.) Two million `__await h(k)` through a value of an async function type, the child finishing at once each time | **Stack overflow** at `-O0`, and at `-O3` when the awaiting function has a local whose address escapes: that await was a plain call, not a tail transfer, and each child's completion resumed its awaiter on top of it |
| p35_jump_before_the_first_await | (This project's toolchain before its patch 0060, found 2026-11-30 in a review of patches 0047 to 0053.) An awaited child with `try: may_raise(); await ...` whose `except` clause awaits (A), or whose handler is the only way to an await after the `try` (B), or with a `match` whose later case awaits (C) | **Silent miscompile** at every level: the raise before the first await was erased from the function the child is resumed in, with the `if` it stood in, so nothing led to the handler's code any more; it was erased as unreached, and a child parked there began again on its resume and never finished. Right while nothing raised. Until patches 0047 and 0050 such children did not build |
| p36_suspension_body_with_a_branch | (This project's toolchain before its patch 0062, found 2026-11-30 in a review of patches 0060 and 0061.) A coroutine that is awaited by name and also called, whose first await is of an awaitable that parks its handle under an `if` | **Stopped on an illegal instruction** at every level, on the first await that took the sliced copy of the first state: the slice kept only the operations directly in the suspension's body, and each arm of the `if` ended in a trap. Until patch 0050 this did not build |
| p37_field_store_in_and_after_loop | (Found 2026-11-29 with generated programs.) A loop whose body stores one field of a value after a nested `for`, with the same field stored again after the loop | **The compiler never finishes** on Modular's 1.2.0 and on its nightly of 2026-11-30; this project's toolchain stopped on an assertion in the lifetime check ("Loop should converge in a couple iterations") until its patch 0063. The search for what the loop's body needs on entry only ever added, and the meet of "part of a value" with "none of it" asks for all of it: the set it reached covered the body's need and was never equal to it. Shapes K and L (the field moved out before a loop nested in a loop) were refused with "cannot be consumed, because 's' is used later", or never finished compiling, until patch 0067. Built and run at each of three levels: every value made is destroyed once, none is read after |
| p38_many_awaits_each_under_an_if | (This project's toolchain before its patch 0065, found 2026-11-30 in a review of patches 0060 and 0061.) A coroutine with 120 awaits, each under its own `if` | **Build failure** `infinite loop`: the walk that numbers a coroutine's states stopped after 20,000 turns whatever the function, and such a chain takes more from about ninety awaits on |
| p39_suspension_that_ends_in_a_branch | (This project's toolchain before its patch 0066, found 2026-11-30 in a review of patches 0060 and 0061.) An awaitable whose closure ends in an `if`, or in a loop, or is empty, awaited where two paths meet that have suspended a different number of times | **Compiler crash** at every level: the walk that numbers the states dropped the path that had passed one suspension more, and the code after the await used what was computed before it without reading it back from the frame. A statement after the branch in the closure always built |
| p40_comptime_for_jump_from_inner_else | (Found 2026-11-30 in a review of patch 0061.) A `break` or `continue` of an outer `comptime for`, written in the `else` clause of an inner `comptime for`: two and three levels, a loop in an `else` clause, values that count their destruction | **Silent miscompile** on Modular's 1.2.0 and on its nightly of 2026-11-30, at every level: the jump does nothing (`comptime for ...: ... else: continue` goes on with the rest of the outer pass). The jumps of a `comptime for` named no loop, and the `else` clause is moved into the inner loop's body before the loops are expanded. Right on this project's toolchain (patch 0068) |
| p42_finally_that_always_jumps | (Modular's Mojo 1.2.0 and its nightly of 2026-11-30.) A `try` whose `finally` clause always ends in `continue`, `break` or `return`, inside another `try` with an `except` or a `finally` clause of its own | **Build refused**, "use of uninitialized value" for a value that is plainly set: the inner clause's jump takes the place of every way out of its `try`, a raise included, but the outer `try` was still told that its body raises, kept an `except` clause with no way in, and the lifetime check refused what that clause used |
| p16_field_after_suspend | A `String` local's fields, or a struct field, read after an `await` in a loop | **Build failure** `Instruction does not dominate all uses!` (the HTTP test-client failure; workaround: capture addresses/lengths before the first await). With the method as a non-inlined child instead, the release compiler segfaults |

### Crashers (fail to build)

| File | Trigger |
|---|---|
| c01_destructible_before_first_suspend | Awaited child creates and destroys a `String` before its first suspension -> compiler crash |
| c02_noinline_child_sync_path | `@no_inline` awaited child that completes without suspending -> `cannot guarantee tail call due to mismatched return types` |
| c03_await_raising_helper | `await` of any `async def ... raises` (even `@always_inline`) -> `'pop.cast_from_builtin' op cannot convert to scalar dtype bool` |
| c04_nested_noinline_after_suspend | Nested `@no_inline` awaits with a capturing suspension body -> compiler crash |
| c05_optional_result_wait_loop | A channel-receive-shaped inline awaitable (suspending wait loop with early returns) whose result struct holds an `Optional`, awaited in a loop -> `'pop.store' op failed to verify that pointer element type` (an index stored through a ui8 frame pointer). With an `Int` result it lowers |

| c06_asyncrt_list_index_loop | (Mojo 1.2.0) `List` indexing through a pointer before a `while` loop that awaits AsyncRT tasks, and after it -> compiler crash, message varies (use-list orders, bus error, `pop.store` verifier). Builds with `-D ASSERT=none` |
| c07_optional_before_first_await | (Mojo 1.2.0) Any `Optional[Int]` used before a coroutine's first `__await` -> compiler crash, message varies. After the `__await` or in a `@no_inline` helper it builds. c06 is this bug reached through `check_bounds`' `Optional[SourceLocation]` argument; c05's `Optional` result may be too |
| c08_indirect_async_call | Calling an `__async def` through a runtime function value (a table entry) and awaiting it -> `TODO: indirect calls to async functions not yet supported` (Modular's MOCO-788). The acceptance test for patch 0019: it should print `direct 12 ... table 3 30 ... loop 68` |
| c09_indirect_async_handler_table | Same error as c08, for the shapes a handler table needs: raising callees, owned `String` arguments, a table in a struct, spawning the returned coroutine on the mojo_http runtime, a million indirect awaits without growth |
| c10_owned_arg_await | Awaiting a coroutine with an owned memory-only argument (`var String`, `var List`; a temporary, a moved local or a default), inlined or not -> `use of uninitialized value` (envelope rule 11). The toolchain's patches build it; patch 0025 fixes the dead-storage read that came with that. Borrowed parameters build and are correct |
| c11_raising_result_across_wait | (Mojo 1.2.0) An `Int` returned by a raising call, live after a later `__await` in a raising root -> `'pop.store' op failed to verify that pointer element type` (envelope rule 12; the standalone reduction of the "raising root ... then awaits" item below). The toolchain's patch 0005 builds it |
| c12_associated_type_field | (Mojo 1.2.0) A field typed by a trait's associated type (`var value: Self.T.Out`) -> "use of uninitialized value" at its first use, at -O0 and -O3. Builds on the patched toolchain. A type parameter defaulting to it (`V = T.Out`, `var value: Self.V`) builds: mojo_http.api's `Depends` uses that |
| c13_async_witness_register_arg | (Mojo 1.2.0) An `__async` trait method taking the trait's associated type (`value: Self.Out`), called from generic code, with a register-passable `Out` (`Int`) -> compiler crash; with the request context's sleep in the body, `cannot guarantee tail call due to mismatched return types`. `ref value` in the trait and the conformance builds: mojo_http.api's `AsyncCleanup` takes that |
| c14_loop_on_awaited_status_field | (Mojo 1.2.0, found 2026-11-19.) `var st = __await box.next()` then `while st.code == 0: ...; st = __await box.next()`, the mailbox's wait -> the build never finishes, with no message (envelope rule 13; the lint's E6). The same loop over `sleep_ms` builds. `run.sh` stops a crasher's build after `CRASHER_BUILD_S` (300 s). Builds on the patched toolchain and prints 1. |
| c15_struct_fields_across_wait | (Mojo 1.2.0, found 2026-11-19 in a generated gRPC handler; reduced 2026-11-21.) A struct of three `Int`s that a call changes (`parse`), kept in a coroutine's frame and read after later suspensions inside an `@always_inline __async` trait method called from generic code, awaits in a loop -> `'pop.store' op failed to verify that pointer element type` (envelope rule 12 without `raises`). `tools/proto_to_mojo.py` keeps the message on the heap for that. Builds on the patched toolchain; the handler written this way serves the Kitchen checks there. |
| c16_loop_step_zero | (Mojo 1.2.0, found 2026-11-21.) A counting `while` whose step is a constant zero (`i += step`, `step = 0`), synchronous code -> compiler crash (a segmentation fault): the loop's passes are counted as the distance to its bound divided by its step (upstream report 11). Builds on the patched toolchain with patch 0035 and prints `c16 0`. |
| c17_hot_child_try_raise_after_suspension | (Found 2026-11-29 with generated programs, as c18 to c23.) An awaited child whose `try` awaits first and then calls something that may raise -> the compiler stops (`DenseMap::at failed due to a missing key`): the `except` clause, which nothing reaches before the first suspension, had no block in the child's hot ramp (toolchain patch 0050) |
| c18_hot_child_suspends_in_both_arms_of_a_loop | An awaited child with a loop whose `if` awaits in both arms -> the compiler stops (`mightHaveTerminator()`): the loop's body was left without an end in the hot ramp (patch 0050) |
| c19_two_suspensions_awaited_and_called | A coroutine with two awaits that is awaited in one place and called in another -> `Terminator found in the middle of a basic block!`: its sliced ramp kept the return of a suspension it had dropped (patch 0049) |
| c20_await_in_a_try_that_always_raises | An awaited child whose `try` awaits an inlined child that always raises -> `operation destroyed but still has uses` at `-O1` and above: code no path reaches was counted into the first state (patch 0051) |
| c21_finally_awaits_after_a_try_that_always_raises | The same unreached code in a coroutine that starts cold: a `try` whose body always raises, a `finally` that awaits, code after it -> `Cannot destroy a value that still has uses!` at `-O1` and `-O2` (patch 0051) |
| c22_try_after_a_loop_that_returns | Synchronous: a loop every pass leaves by returning, then a `try` -> compiler crash at `-O1` and above (a segmentation fault in `simplify-cf`, which elided a `try` it had erased with the loop's block; patch 0053). On Modular's 1.2.0 too |
| c23_hot_child_loop_before_first_await | p32's child where the frame's first slot holds a pointer -> `'pop.store' op failed to verify that pointer element type`, at every level (patch 0047) |
| c24_comptime_if_arm_that_ends_in_a_jump | Synchronous: in a `comptime for`, a `comptime if` arm that ends in `continue`, inside a run-time `if`, with another `comptime if ...: continue` after it -> compiler crash at `-O1` and above (a segmentation fault while the loop is expanded: the jump in the code the first arm cut off was rewritten with a value that had gone), on Modular's 1.2.0 and its nightly of 2026-11-30 (patch 0068) |
| c25_comptime_for_in_cut_off_code | Synchronous: c24's `comptime if ...: continue` inside a run-time `if`, followed there by a `comptime for` under another run-time `if` -> compiler crash at `-O1` and above (the loop in the cut-off code was unrolled with a value that had gone), on Modular's 1.2.0 (patch 0068) |

c05 replaces `c05_same_call_both_arms`, which depended on the runtime's first
`Channel.recv` API and stopped compiling for an unrelated reason once that API
changed. The standalone reduction hits the frame-store failure first, so the
original "`List.append` in both `if`/`else` arms: `operand #0 does not
dominate`" report is no longer reproduced by a file here.

Found while building the runtime (reproduced in its history, not reduced
to standalone files):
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

Upstream status the same day: none of the toolchain's patches is in
Modular's open-source compiler; the coroutine frame construction is being
replaced (new code behind an off-by-default option). Independently reported:
#7257 (c03), #7361 (c02 in a raising coroutine), #6527 (`-O0`). With no
upstream issue that day: p14/r01, p04, p08, p16, p17, and the two found on
1.2.0, p18 and c06/c07 (reports 04 and 05 in `docs/upstream-reports/`;
#7249 may be c07).

## Rechecked on Mojo 1.3.0 (2026-12-18)

Modular's 1.3.0 (421b1046), Linux x86-64, every probe and crasher that
imports only the standard library (`pixi run -e stock probes-stock`; the
six crashers that import this library are not shown there, since the
release does not build it). Of the probes' 58 builds (some are built at
several levels), 41 run, and give the right answer but for the lines
below. 1.3.0 worked out anew which
values a coroutine keeps across a suspension, and most of what the tables
above say of awaits in loops is repaired there.

| Probe or crasher | 1.2.0 | 1.3.0 |
|---|---|---|
| p03, p14, p16, p17, p18 (values, fields and stack slots across a suspension in a loop) | wrong values, a second destruction, or no build | correct |
| p04 non-inlined suspending child | about 64 B leaked per await | the same (report 03) |
| p08 nested non-inlined children | runaway loop | correct |
| p20, p21 (field stores after a `mut self` call), p23 to p27, p29, p30 (what a loop's exit keeps) | wrong, no build or no finish, each as its file says | correct |
| p19 a `var` argument's second call | wrong | still wrong |
| p28 a loop that makes no pass | wrong in cases B and C | still wrong in B and C (report 12) |
| p32, p33 (a loop, or an unreached await, before the first await of a child) | no build | correct |
| p34, p35, p36, p38 (awaits through a value; a jump before the first await; a suspension with a branch in it; many awaits each under an `if`) | no build | no build |
| p37 a field stored in a loop and after it | the build never finishes | the build never finishes (report 13) |
| p39 a suspension that ends in a branch | no build | builds; wrong on two paths |
| p40 a jump of an outer `comptime for` from an inner one's `else` | the jump does nothing | no build ("use of uninitialized value") |
| p41 a loop with no way out that stores a field | replaced values destroyed twice | wrong in two of its cases (in six on the nightly; report 34) |
| p42 a `finally` that always jumps, in another `try` | refused | still refused (report 17) |
| c01, c04, c05, c06, c07, c12, c16, c20, c23, c25 | no build | build and are right |
| c02, c08, c10, c17, c19, c21 | no build | no build |
| c18 a child that suspends in both arms of an `if` in a loop | no build | builds, and the child never finishes (report 31) |
| c22, c24 (a `try` after a loop that returns; a `comptime if` arm ending in a jump) | compiler crash at `-O1` and above | the same |

What 1.3.0 still gets wrong is what the toolchain's 49 repairs are for
([toolchain/NOTES.md](../toolchain/NOTES.md#on-mojo-130) lists them and the
28 patches that 1.3.0 made unnecessary). Three faults were found in 1.3.0's
new code on the way (reports 30 to 32 in `docs/upstream-reports/`).

## Candidate compiler lane

On 2026-10-25: the patch series rebased onto the `mojo/v1.2.0` tag
(527d069ee1; compiler `4280c28f...`, frozen as `mojo12-frozen-4280c28f`).
With it all 71 tests pass, and every probe and crasher is correct except c03
(awaited raising helper) and p06 (double free, expected after 0004). The
next build the same day (`owned12-frozen-75bbbb42`) adds raising await,
owned `__async` arguments and closure captures: c03 then runs correctly. The
upstream-report repros 01-04 are all correct on it too. c06 and c07 build and
run correctly on all three of these 1.2 builds; p18 still reads the dead
stack slot under ASAN on every one of them.

Later the same day patch 0017 was added (stack storage whose address
crosses a suspension moves into the frame), with the builds
`lifetime17-mac1-frozen-56bebc73` (macOS) and `lifetime17-linux1-frozen-fcf16559`
(Linux). On both platforms all 71 tests pass normally and under ASAN with
stack-use-after-return checks; p18, the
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

The older tables below are for builds of the series from source of
2026-09-25 (bare `async`/`await` era): upstream revision `4685fc8` plus the
patch series as it then stood (0000 build fix; C++ repairs
0002 hot-resume state, 0004 reclaim hot child frame, 0005 store all spilled
results, 0006 local rematerialization, 0007 live pruning anchors, 0008
preserve hot-ramp site IDs, 0009 map unmarked frame allocations, 0011 order
hot-state pruning by IR, 0012 publish an immediately completing child before
resuming its parent, 0013 match the lifetime pass's dry run to its destructor
insertion; 0003/0010 tests), frozen as `m4-lifetime-frozen-bf8d6ac4`
(compiler SHA-256 `bf8d6ac4...`).

Results on 2026-09-26 (M3 candidate for the `-O0`/`-O2` row; everything
else rechecked on the M4 candidate):

| Probe | Release 1.1.0 | Candidate (M4) |
|---|---|---|
| p02 / p03 `for` loops across suspension | broken | correct (fixed upstream before the patches) |
| p04 non-inlined suspending child | ~64 B leaked per await | 0 (0004) |
| p08 nested non-inlined children | runaway loop | correct (0002) |
| p14 values used after a suspending loop | one reads 0/garbage | correct (0005) |
| repros/r01 struct returned from a retry loop | `gen` field reads 0 | correct (0005) |
| p16 fields read after an await in a loop | `does not dominate` | correct (0006) |
| p17 field read in a loop condition, value reassigned in the loop | destroyed twice (7 drops for 4 copies) | correct (0013) |
| c01 destructible before the first suspension | compiler crash | correct (102, 1) at `-O0`, `-O2`, `-O3`. On the M2 candidate it built at `-O3` in 33 of 34 tries and one build segfaulted; that was traced to hot-state pruning erasing an operation before its nested operations (0011; it crashed reliably at `-O0`/`-O2`) |
| c04 nested `@no_inline` awaits | compiler crash | correct (3, 3) |
| c05 Optional result from a wait-loop awaitable | frame-store verifier error | correct |
| c02 `@no_inline` child that can finish without suspending | `musttail` return-type mismatch | correct (42; 0012) |
| c03 awaited raising helper | `pop.cast_from_builtin` bool | same (general raising await was outside the series then) |
| p06 park pattern (frees the child frame itself) | works | crashes: double free, since the parent now frees it (expected) |
| Whole test suite at `-O0` and at `-O2` | compiler crash | all 70 tests pass |

All 70 tests pass under both compilers at the default optimization level.
`-O0`/`-O2` are not fixed in general: the toolchain's own M0 lifetime suite
still fails at those levels (an empty struct stored through a
`scalar<index>` pointer).

Rechecked 2026-10-26 on the 20-patch candidate
(`tail20-mac2-frozen-c7bf1d7e`): all 16 test files (157 tests) pass at the
default level; every probe is correct except p06 (the double free above) and
p20 (broken on the release too); crashers c01-c09 all build, and run by
hand each prints its expected result. At `-O0`, 14 of 16 test files pass:
both HTTP/2 files abort freeing a pointer that was never allocated, in
`HpackTables.__init__`. `repros/r02_init_nested_loop_O0.mojo` reduces it
(every patched 1.2 snapshot of the time fails it at `-O0`, the release
doesn't).

And on the 23-patch candidate (`c17c18-mac3-frozen-f40ea9cf`, patches
0021-0023 for p20's fault and r02's), the same evening: all 16 test files
(158 tests) pass at the default level and at `-O0`; every probe is correct
except p06, p20 and p21 included (p21 also at `-O0`, `-O3`; its IR scans
clean); c01-c09 run by hand each print their expected result. A p07 for
patched compilers (resume the parked child instead of freeing it) is right
there, but on the release that version leaks every park frame (peak RSS
654 MB against 12 MB), so p07 stays as it is for the release lane. Its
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
was rejected at the outset (~42 ns per park, still broken in `for`). On
compilers that free completed children themselves (the patched toolchain,
since patch 0004) the frame is freed twice, so the probe crashed there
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
pixi run probes > toolchain.log
diff <(grep -E "OK|BROKEN|BUILT|failed as expected" toolchain.log) \
     <(grep -E "OK|BROKEN|BUILT|failed as expected" nightly.log)
```

`run.sh` prints a crasher's expected message, not what the compiler said: read
`c*.log` in the output directory for that. The same with `tests/run.sh` shows
how far the code is from building on that nightly. The last check is the table
at the top of [the async envelope](../docs/ASYNC-ENVELOPE.md).
