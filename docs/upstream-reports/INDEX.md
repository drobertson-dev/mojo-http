# Index: the patches, the faults they repair, and what is written up

As of 2026-11-22, from the working tree. Nothing here has been filed upstream, and no program was
built or run to make this index: every cell is taken from the documents and files named below.

## Summary

The toolchain carries 47 patches: 46 to Mojo 1.2.0's compiler and standard library, applied in
`series` order, and one to the Linux driver. Three of them only add or adjust tests (0003, 0010,
0046) and two widen a pass that an earlier patch repaired (0036, 0037). By the grouping below the
patches repair 42 distinct faults; two more faults have a drafted report and no patch of their own
(report 04, which the series repairs without the patch having been isolated, and report 07, which
nothing here patches), which makes 44. The twelve drafted reports cover 20 of the 44 and the six
comments on existing issues cover 5 more, so 25 are written up and 19 are not. Of those 19, 18
have a reproduction file in this repository (14 Mojo programs, 4 IR tests) and 1 has neither a
report nor a reproduction file (the fault that patch 0040 repairs). The grouping into faults is a
judgement, not something the sources state: one fault is counted for each defect that the notes, a
report or the diff describe as one cause, so several symptoms or patches for one cause are one
fault, and a patch or report that corrects several causes counts once for each.

What the counts leave out:

- Three crashers (c04, c13, c14) fail on the release and build with the patched toolchain, and no
  source says which patch repairs them. They are listed in the last table and not counted: each
  may be a symptom of a fault already counted, or a fault of its own (44 could be up to 47).
- Not every counted fault is one the stock release shows from Mojo source. The stock release
  does not show F19 (finding C18). F34 is reached from Mojo source only through this project's
  own patch 0035. F33, F39 and F41 are reached only from hand-written IR. F16 is a feature
  upstream has not written yet. For F06, F08, F13 and F14 there is only an IR test, and what a
  Mojo program shows is unclear.
- "Covered" means that a report or comment describes the fault. Notes 1 to 5 say where a report
  or comment covers a fault without naming the patch.

Sources: [toolchain/NOTES.md](../../toolchain/NOTES.md),
[toolchain/README.md](../../toolchain/README.md), [probes/README.md](../../probes/README.md),
[ASYNC-ENVELOPE.md](../ASYNC-ENVELOPE.md) (its "rules"),
[findings/compiler.md](../findings/compiler.md) (findings C1 to C20), the reports'
[README.md](README.md), [comments-on-existing-issues.md](comments-on-existing-issues.md), reports
01 to 12 in this directory, and the diffs under `toolchain/patches/`.

## How to read the tables

Paths are from the repository's root. The marks after a file name:

- no mark: a Mojo program that imports only the standard library (c01 and c05 also import
  `probes/crashers/_common.mojo`, which sits beside them);
- (lib): a Mojo program that needs this repository's library on the include path;
- (bridge): a Mojo program that imports the lab's `runtime.coroutine_bridge`, kept under
  `toolchain/fixtures/`;
- (IR): an MLIR test for `kgen-opt`, not a Mojo program;
- (matched): no document ties this file, or this patch, to the row; the link was made for this
  index by comparing the patch's diff with the file's own header or with the fault's message.

`unclear` means the sources do not say. "The release" is Modular's Mojo 1.2.0; "the lab" is
mojo-native-http, where patches 0001 to 0034 were written.

## Patches

| Patch | What it repairs | Kind | Reproductions | Upstream report |
|---|---|---|---|---|
| `0001-align-raising-await-error-flag-type.patch` | The standard library's await of a raising coroutine asks `co.await` for its error flag as the compiler's `scalar<bool>`, not `i1` (the old line carried "TODO: co.await should return scalar<bool>"). | standard library | `probes/crashers/c03_await_raising_helper.mojo` (lib, matched); `toolchain/probes/raising_await_basic.mojo` (bridge, matched) | no report names it; the comment on #7257 is about the fault (note 1) |
| `0002-save-hot-resume-state.patch` | The resume function of an awaited child that is not inlined stores the next state at each suspension; without it a child that suspends twice resumes at its first suspension forever. | compiler: async lowering | `probes/p08_nested_noinline_loop.mojo`; `toolchain/probes/lower-hot-resume-state.mlir` (IR, matched) | comment on #7368 |
| `0003-hot-resume-state-test.patch` | IR test cases for the state stores of 0002. | tests only (for 0002) | none (it is the test) | comment on #7368 (named there as the test) |
| `0004-reclaim-hot-child-frame.patch` | The frame of a completed child that was not inlined is freed once its result has been read; before, every such await leaked the frame. | compiler: async lowering | `docs/upstream-reports/repros/frame_leak.mojo`; `probes/p04_frame_reclaim.mojo`; `probes/p01_leak.mojo` | report 03 |
| `0005-store-all-spilled-results.patch` | Every result of an operation that survives a suspension is stored in its own frame slot; before, only the first was stored and the others were read from slots never written. | compiler: async lowering | `docs/upstream-reports/repros/loop_values.mojo`; `probes/p14_loop_reassign.mojo`; `probes/p22_raising_result_across_suspend.mojo`; `probes/crashers/c11_raising_result_across_wait.mojo` (lib); `probes/crashers/c05_optional_result_wait_loop.mojo`; `probes/repros/r01_connect_retry_gen.mojo` (lib) | report 01; comment on #6527 |
| `0006-local-rematerialization.patch` | An address recomputed after a resume is cloned beside each use, not hoisted to a place that some resume paths do not pass ("Instruction does not dominate all uses!"). | compiler: async lowering | `probes/p16_field_after_suspend.mojo`; `toolchain/probes/lower-local-rematerialization.mlir` (IR, matched) | no report yet |
| `0007-live-pruning-anchors.patch` | Pruning of the hot resume function no longer keeps a pointer to an operation that frame insertion has deleted (a frame allocation or lifetime marker at the start of a first-state block). What a Mojo program shows without it: unclear. | compiler: async lowering | `toolchain/probes/lower-hot-first-state-lifetime.mlir` (IR, matched) | no report yet |
| `0008-preserve-hot-ramp-site-ids.patch` | A hot ramp that keeps only the first suspension of each branch stores the whole function's suspension numbers, not its own count; otherwise a branch can resume at the wrong site. | compiler: async lowering | `toolchain/probes/lower-hot-ramp-site-ids.mlir` (IR, matched); `toolchain/probes/await_state_branch_min.mojo` (bridge, matched) | comment on #7368 (named there as a follow-up) |
| `0009-map-unmarked-frame-allocations.patch` | A stack allocation without lifetime markers that is moved into the frame is mapped there at once, so the uses in its own state are rewritten before the allocation is deleted. What a Mojo program shows without it: unclear. | compiler: async lowering | `toolchain/probes/lower-unmarked-frame-allocation.mlir` (IR, matched) | no report yet |
| `0010-m2-ir-regressions.patch` | One IR test case each for 0006, 0007, 0008 and 0009, and two existing expectations adjusted. | tests only (for 0006, 0007, 0008, 0009) | none (it is the tests) | as the patches it tests: the comment on #7368 for 0008, none for the others |
| `0011-order-hot-pruning-by-ir.patch` | Operations pruned from the hot resume function are erased in reverse IR order; the old order could erase an enclosing operation before the ones nested in it, a use after free inside the compiler. | compiler: async lowering | `probes/crashers/c01_destructible_before_first_suspend.mojo`; `toolchain/probes/lower-hot-pruning-order.mlir` (IR, matched) | no report yet (report 04 names it only as a resemblance: note 3) |
| `0012-publish-immediate-child-before-resume.patch` | A child that can return before its first suspension, and its callers, are started by create-then-resume, so the child's handle is stored before it can resume its parent; before, the build failed ("cannot guarantee tail call due to mismatched return types"). | compiler: async lowering | `probes/crashers/c02_noinline_child_sync_path.mojo`; `toolchain/probes/lower-immediate-child-handoff.mlir` (IR, matched) | comment on #7361 |
| `0013-match-lifetime-dry-run-aggregate-demand.patch` | The lifetime pass's loop fixed point records the same whole-value demand as destructor insertion; before, a value reassigned in a loop whose condition reads one of its fields was destroyed twice, and a variant never finished compiling. | compiler: other | `docs/upstream-reports/repros/destroyed_twice.mojo`; `docs/upstream-reports/repros/lifetime_hang.mojo`; `probes/p17_loop_field_condition_dtor.mojo`; `toolchain/probes/copyable_while_condition.mojo` (matched) | report 02 |
| `0014-transfer-owned-async-arguments.patch` | Owned memory-only arguments (`var String`, `var List`) of an async call are passed into the coroutine by value and no longer counted as borrows of the caller's storage; before, such a call did not build ("use of uninitialized value"). | compiler: async lowering | `probes/crashers/c10_owned_arg_await.mojo` (matched); `toolchain/probes/owned-async-arguments.mlir` (IR, matched) | no report yet |
| `0015-preserve-shared-frame-argument-prefix.patch` | A coroutine's cold frame keeps the arguments used after a suspension in the hot frame's order, because one shared resume function reads the hot frame as a prefix of the cold one. What a Mojo program shows without it: unclear. | compiler: async lowering | `toolchain/probes/shared-frame-argument-prefix.mlir` (IR, matched) | no report yet |
| `0016-elide-zero-byte-memory-access.patch` | Loads and stores of empty (zero-byte) values are dropped when lowering to LLVM; at `-O0` AddressSanitizer checked the byte before the pointer for them. | compiler: other | `toolchain/probes/zero-byte-memory-access.mlir` (IR, matched) | no report yet |
| `0017-retain-projected-stack-across-suspension.patch` | A stack allocation whose address is used in another state (through field, array and cast projections) or stored anywhere is kept in the coroutine frame; before, a resumed coroutine read a stack slot of an earlier resume. | compiler: async lowering | `docs/upstream-reports/repros/list_index_stale_stack.mojo`; `probes/p18_stack_slot_after_resume.mojo`; `toolchain/probes/stack-projection-frame.mlir` (IR, matched); `toolchain/probes/stack-escape-frame.mlir` (IR, matched) | report 05 |
| `0018-track-pointer-result-and-loop-aliases.patch` | The analysis of 0017 also follows the address through loop arguments, yields and breaks, any pointer-typed result and pointer-to-integer casts. | compiler: async lowering | `toolchain/probes/stack-select-alias-frame.mlir` (IR; its header names 0017 as not enough); `toolchain/probes/stack-block-alias-frame.mlir`, `toolchain/probes/stack-call-alias-frame.mlir`, `toolchain/probes/stack-if-alias-frame.mlir` (IR, matched) | no report names it; it extends 0017, whose fault is report 05's |
| `0019-support-indirect-async-calls.patch` | An `__async def` can be called through a runtime function value; the release refuses it ("TODO: indirect calls to async functions not yet supported"). | compiler: async lowering | `probes/crashers/c08_indirect_async_call.mojo`; `probes/crashers/c09_indirect_async_handler_table.mojo` (lib); `toolchain/probes/indirect-async-calls.mlir` (IR, matched) | no report yet |
| `0020-stop-unsafe-frontend-tail-markers.patch` | The front end no longer marks ordinary calls `tail`; its check let a call that receives the address of a caller's stack slot be marked, and LLVM then dropped or forwarded the stores. With the parser tests' expectations. | compiler: other | `docs/upstream-reports/repros/var_arg_tail_call.mojo`; `probes/p19_var_arg_second_call.mojo`; `probes/p31_stack_value_address.mojo`; `toolchain/probes/argument-lifetimes/stack_allocation_tail_call.mojo` | comment on #7241 (note 2) |
| `0021-retain-trivial-aggregate-storage-lifetimes.patch` | The storage of a trivial aggregate ends only when every field is dead; before, a later field store that replaced part of it ended the whole stack slot, and later reads folded to anything. | compiler: other | `probes/p20_field_store_after_mutating_call.mojo`; `probes/p21_field_store_variants.mojo` | no report yet |
| `0022-limit-partial-initializer-field-demand.patch` | In an initializer a use of one field of `self` no longer demands its sibling fields; in a loop that made the compiler destroy a field not yet initialized (at `-O0`; lab builds only, per finding C18). | compiler: other | `probes/repros/r02_init_nested_loop_O0.mojo`; `toolchain/probes/aggregate-lifetimes/init_nested_loop_o0.mojo` | no report yet |
| `0023-start-fieldwise-initializer-storage.patch` | The local `self` of a register-passable initializer has its storage lifetime started before its first field store, which `-O0` IR lacked (the second half of finding C18's repair). | compiler: other | as 0022 | no report yet |
| `0024-use-runtime-python-object-layout.patch` | The Python bindings ask the loaded CPython for its object header size and its types; a layout assumed at build time is wrong for a free-threaded CPython (module definitions, wrapped Mojo values, type lookup). | standard library | `toolchain/probes/python_abi.mojo`; `toolchain/probes/python_abi_extension.mojo` (both need CPython interpreters) | no report yet |
| `0025-capture-owned-inputs-before-await-fold.patch` | The fold of an await into a direct call waits until owned memory inputs have been captured at coroutine creation; folded earlier, their loads moved past the end of the caller's storage. | compiler: async lowering | `toolchain/probes/owned-async-lifetime.mlir` (IR); `probes/crashers/c10_owned_arg_await.mojo` | no report yet |
| `0026-correct-float-format-rounding.patch` | Float formatting (the Dragonbox conversion): midpoints for odd significands, nearest-even ties, the Float32 carrier; before, some doubles were written with a neighbour's digits. | standard library | `docs/upstream-reports/repros/float_repr.mojo`; `toolchain/probes/float-format.mojo` | report 06 |
| `0027-resolve-associated-field-lifetimes.patch` | Lifetime analysis resolves a field typed by a trait's associated type (`T.Out`) to its concrete type; before, such a field read as never initialized. | compiler: other | `toolchain/probes/associated-field-lifetime.mojo`; `probes/crashers/c12_associated_type_field.mojo` (matched) | no report yet |
| `0028-destroy-global-payloads.patch` | `_Global` destroys its value before freeing its allocation, at process teardown and for an initializer that lost a race; before, nested owners and destructors were skipped. | standard library | `docs/upstream-reports/repros/global_teardown.mojo`; `toolchain/probes/global-drop.mojo`; `toolchain/probes/global-process-drop.mojo` | report 08 |
| `0029-static-global-keys.patch` | A `_Global` name built by joining a parameter is lowered to static bytes; before, each lookup allocated the name and never released it. | standard library | `docs/upstream-reports/repros/global_joined_name.mojo`; `toolchain/probes/global-key.mojo` | report 09 |
| `0030-retain-indexed-global-during-finalization.patch` | An indexed global stays findable while its finalizer runs, and finalizing it again from inside is guarded; before, a finalizer that looked it up (a Python object's destructor at interpreter shutdown) found it gone. | compiler: other (the runtime library: note 6) | `toolchain/probes/global-indexed.mojo` | no report yet |
| `0031-string-free-target-os-predicates.patch` | The target-OS predicates compare string literals, not `String`s; the `String` path allocated, and made a recursive declaration when a package with generic byte-span helpers was precompiled. | standard library | `toolchain/probes/target-os.mojo` (with `toolchain/probes/target_os_package/__init__.mojo`) | no report yet |
| `0032-infer-contextual-conditional-types.patch` | A conditional expression whose destination type is only partly bound (two string literals for a `StringSpan`, nested ones too) gets concrete types and origins for each branch before they are merged. What the release does with one: unclear. | compiler: other | `toolchain/probes/contextual-conditional.mojo`; `toolchain/probes/contextual-conditional-incompatible.mojo` | no report yet |
| `0033-memcmp-byte-order.patch` | Typed `unsafe_memcmp` compares byte by byte; its four-byte shortcut could give the reverse order on little-endian hosts. | standard library | `toolchain/probes/typed-memory-order.mojo` (matched) | no report yet |
| `0034-masked-memory-alignment.patch` | Masked loads, stores, gathers and scatters pass their alignment as an operand of its own, so that LLVM lowering sees it at `-O0`. What the release does without it: unclear. | standard library | `toolchain/probes/masked-memory.mojo` (matched) | no report yet |
| `0035-keep-loop-exit-effects.patch` | The raise-for-loops pass turns a loop into a counted for-loop only when the for-loop can express it, and keeps what the exit carries; the range rewrite applies only to a real range; the trip count reads which way the test points (a zero step crashed the compiler); unrolling by a factor stops in time. | compiler: optimizer | `docs/upstream-reports/repros/loop_exit_effect.mojo`; `docs/upstream-reports/repros/loop_nested_exit_test.mojo`; `docs/upstream-reports/repros/iterator_stops_on_equal.mojo`; `docs/upstream-reports/repros/loop_step_zero.mojo`; `docs/upstream-reports/repros/for_else_over_range.mojo`; `docs/upstream-reports/repros/asan_while_len_pop.mojo`; `probes/p23_effect_before_exit_test.mojo`; `probes/p24_nested_exit_test.mojo`; `probes/p25_iterator_stops_on_equal.mojo`; `probes/p26_for_else_over_range.mojo`; `probes/crashers/c16_loop_step_zero.mojo` | report 10; report 11 |
| `0036-carry-loop-exit-path.patch` | The pass also raises a loop whose exit path reads the loop's values or holds a `lit.try` (a `for` with an `else` clause among them), carrying the exit path after the for-loop; the range rewrite finds its raise exactly. It widens 0035; the release's fault here is the one 0035 repairs. | compiler: optimizer | `toolchain/probes/loop-exit.mojo` | report 11 (as its "second patch": note 4) |
| `0037-read-inclusive-loop-bounds.patch` | The pass reads a loop's bounds from `<=` and `>=` exit tests too; such loops were compiled correctly and never counted (a missed optimization, not a fault). | compiler: optimizer | `toolchain/probes/loop-bounds.mojo` | report 11 (as "a third": note 4) |
| `0038-keep-counted-loop-early-exits.patch` | Three later passes (the remover of loops without effect, unrolling, the lowering of for-loops) no longer assume that a for-loop's body ends by yielding: they dropped a `return` or crashed once 0035 had made such loops reachable. The trip count is also worked out without overflow. | compiler: optimizer | `toolchain/probes/loop-exit.mojo` (matched) | report 11 (as "a fourth": note 4) |
| `0039-mem2reg-loops-that-leave-early.patch` | `mem-2-reg` gives a loop that control can pass straight over the value from before it as its starting value; before, a for-loop whose body leaves on its first pass lost what its stack slot held (from Mojo source only with patches 0035 to 0038; the release is right). | compiler: optimizer | `probes/p30_slot_in_loop_that_returns.mojo`; `toolchain/probes/known-exits.mojo` | report 12 |
| `0040-erase-only-loops-that-end.patch` | A loop without effect is erased only if it is sure to end; the release erases `while i < n: i += 2`, which can wrap and never end. | compiler: optimizer | none as a file (`toolchain/checks/loop-removal-check.py` writes IR loops and checks them) | no report describes it (report 12 names it only inside a range: note 5) |
| `0041-sccp-regions-that-may-not-run.patch` | SCCP follows each region of an operation it does not model (`lit.try`, an `if` with `elif` arms, `match`, `comptime if`) from the operation's own start; before, an exit known to be taken in one region made the code after the operation dead. | compiler: optimizer | `docs/upstream-reports/repros/exit_under_known_condition.mojo`; `probes/p27_exit_under_known_condition.mojo`; `toolchain/probes/known-exits.mojo` | report 12 |
| `0042-sccp-exits-by-return-and-raise.patch` | SCCP counts a `return` or a raise as leaving; before, it walked on past one and read a value nothing had given it, so builds failed now and then. | compiler: optimizer | `docs/upstream-reports/repros/set_before_known_return.mojo`; `probes/p29_set_before_known_return.mojo`; `toolchain/probes/known-exits.mojo` | report 12 |
| `0043-for-loop-test-decides-its-branches.patch` | The for-loop's own test, not the sign of its step, decides where control goes from its start and from its yield (hand-written IR only: loops over the builtin `index` type). | compiler: optimizer | none as a file (IR cases in the patch itself) | report 12 |
| `0044-sccp-for-loop-that-makes-no-pass.patch` | SCCP counts the way past a for-loop among its ways out; before, an inlined counted loop gave the value of its passes when it made none. | compiler: optimizer | `docs/upstream-reports/repros/loop_makes_no_pass.mojo`; `probes/p28_loop_that_makes_no_pass.mojo`; `toolchain/probes/known-exits.mojo` | report 12 |
| `0045-simplify-cf-keeps-the-try-raised-to.patch` | `simplify-cf` keeps a `lit.try` that a raise names from inside an inner `lit.try`; before, it counted the raise against the nearest one and removed the outer (hand-written IR only). | compiler: optimizer | none as a file (IR cases in the patch itself) | report 12 |
| `0046-tests-follow-front-end-tail-markers.patch` | Three `mojo-integration` test files that still expected the `tail` marker 0020 took off calls. | tests only (for 0020) | none | as 0020 |
| Linux `0001-link-external-asan-first.patch` | On Linux the driver puts an external ASAN runtime (`--external-libasan`) first on the link line, under `--no-as-needed`, so that it comes before the compiler's runtime among the program's libraries. What fails without it: unclear. | driver | `toolchain/probes/asan_allocation.mojo`; `toolchain/probes/asan_negative.mojo` | no report yet |

By kind: 15 `compiler: async lowering`, 11 `compiler: optimizer`, 9 `compiler: other`, 8 `standard
library`, 3 `tests only`, 1 `driver`.

## Faults

"Rule" is a rule of ASYNC-ENVELOPE.md and "finding" a finding of findings/compiler.md. The third
and fourth columns say `none` where there is no drafted report or no reproduction file.

| | Fault | Patches | Drafted report | Reproduction |
|---|---|---|---|---|
| F01 | Awaiting an `async def ... raises` fails to build (`'pop.cast_from_builtin' op cannot convert to scalar dtype bool`): the standard library asks `co.await` for its error flag as `i1` (rule 2, finding C9). | 0001 (matched: note 1) | comment on #7257 | `probes/crashers/c03_await_raising_helper.mojo` (lib); `toolchain/probes/raising_await_basic.mojo` (bridge, matched) |
| F02 | The resume function of an awaited child that is not inlined never stores the next state, so a child that suspends twice resumes at its first suspension forever (rule 3, finding C5). | 0002; test 0003 | comment on #7368 | `probes/p08_nested_noinline_loop.mojo`; `toolchain/probes/lower-hot-resume-state.mlir` (IR) |
| F03 | The frame of a completed awaited child that is not inlined is never freed: 64 to 80 bytes leak per await (rule 3, finding C5). | 0004 | report 03 | `docs/upstream-reports/repros/frame_leak.mojo`; `probes/p04_frame_reclaim.mojo` |
| F04 | Only the first result of an operation is stored in the coroutine frame, so other values kept across a suspension read back wrong, a `for` over `range(a, b)` hangs, or the build fails (`'pop.store' op failed to verify that pointer element type`) (rules 7 and 12, "probably" rule 1, c05 of rule 5; finding C2). | 0005 | report 01; comment on #6527 (for c05; it says 0005 does not repair every `-O0` case) | `docs/upstream-reports/repros/loop_values.mojo`; `probes/p14_loop_reassign.mojo`; `probes/p22_raising_result_across_suspend.mojo`; `probes/crashers/c05_optional_result_wait_loop.mojo`; `probes/crashers/c11_raising_result_across_wait.mojo` (lib); `probes/crashers/c15_struct_fields_across_wait.mojo` (lib; the envelope files it under rule 12 and names no patch for it) |
| F05 | An address recomputed after a resume is hoisted to a place that not every resume path passes: "Instruction does not dominate all uses!" (rule 6 for p16, finding C4). | 0006; test in 0010 | none | `probes/p16_field_after_suspend.mojo`; `toolchain/probes/lower-local-rematerialization.mlir` (IR) |
| F06 | Pruning of the hot resume function keeps pointers to operations that frame insertion deletes (what a Mojo program shows: unclear). | 0007; test in 0010 | none | `toolchain/probes/lower-hot-first-state-lifetime.mlir` (IR, matched) |
| F07 | A hot ramp that keeps only the first suspension of each branch numbers them by its own count, so a branch can resume at the wrong site. | 0008; test in 0010 | comment on #7368 | `toolchain/probes/lower-hot-ramp-site-ids.mlir` (IR, matched); `toolchain/probes/await_state_branch_min.mojo` (bridge, matched) |
| F08 | A stack allocation without lifetime markers that moves into the frame leaves the uses in its own state unmapped (what a Mojo program shows: unclear). | 0009; test in 0010 | none | `toolchain/probes/lower-unmarked-frame-allocation.mlir` (IR, matched) |
| F09 | Pruning of the hot resume function erases an enclosing operation before the ones nested in it, a use after free in the compiler, seen as a crash on a child that creates destructible values before its first suspension (rule 3, finding C6; note 7). | 0011 | none (note 3) | `probes/crashers/c01_destructible_before_first_suspend.mojo` (with `probes/crashers/_common.mojo`); `toolchain/probes/lower-hot-pruning-order.mlir` (IR, matched) |
| F10 | An awaited child that is not inlined and can finish without suspending fails the build ("cannot guarantee tail call due to mismatched return types") (rule 3, finding C5). | 0012 | comment on #7361 (the non-raising case; the issue's raising case was not tested) | `probes/crashers/c02_noinline_child_sync_path.mojo`; `toolchain/probes/lower-immediate-child-handoff.mlir` (IR, matched) |
| F11 | The lifetime pass's loop fixed point records less demand than destructor insertion uses: a value reassigned in a loop whose condition reads one of its fields is destroyed twice, and a variant never finishes compiling (rule 9, finding C3). | 0013 | report 02 | `docs/upstream-reports/repros/destroyed_twice.mojo`; `docs/upstream-reports/repros/lifetime_hang.mojo`; `probes/p17_loop_field_condition_dtor.mojo` |
| F12 | An owned memory-only argument (`var String`, `var List`) to an awaited coroutine does not build ("use of uninitialized value"); once it builds, the await fold moves its reads past the end of the caller's storage (rule 11, finding C9). | 0014 (matched), 0025 | none | `probes/crashers/c10_owned_arg_await.mojo`; `toolchain/probes/owned-async-arguments.mlir` (IR, matched); `toolchain/probes/owned-async-lifetime.mlir` (IR) |
| F13 | A coroutine that is both driven directly and awaited can have an argument in different slots of its two frame layouts, which one shared resume function reads (what a Mojo program shows: unclear). | 0015 | none | `toolchain/probes/shared-frame-argument-prefix.mlir` (IR, matched) |
| F14 | At `-O0` a load or store of an empty value reaches AddressSanitizer as a zero-byte access, and it checks the byte before the pointer. | 0016 | none | `toolchain/probes/zero-byte-memory-access.mlir` (IR, matched) |
| F15 | A stack slot whose address is used after a suspension stays on the resume function's stack, so a resumed coroutine reads a slot of an earlier resume; silent without AddressSanitizer (rule 10, finding C14). | 0017, 0018 | report 05 (it names 0017) | `docs/upstream-reports/repros/list_index_stale_stack.mojo`; `probes/p18_stack_slot_after_resume.mojo`; `toolchain/probes/stack-projection-frame.mlir` (IR, matched) |
| F16 | An `__async def` cannot be called through a runtime function value ("TODO: indirect calls to async functions not yet supported"): a feature upstream has not written (its MOCO-788), more than a fault (finding C8). | 0019 | none | `probes/crashers/c08_indirect_async_call.mojo`; `probes/crashers/c09_indirect_async_handler_table.mojo` (lib) |
| F17 | The front end marks ordinary calls `tail` though they may receive the address of a caller's stack slot, and LLVM then drops or forwards the stores: a `var` argument's second method call works on a stale copy (rule 8's second half, finding C16). | 0020; tests 0046 | comment on #7241 (note 2) | `docs/upstream-reports/repros/var_arg_tail_call.mojo`; `probes/p19_var_arg_second_call.mojo`; `probes/p31_stack_value_address.mojo` |
| F18 | A field store into a trivial aggregate after a `mut self` call ends the whole stack slot's lifetime, and later reads fold to anything (finding C17). | 0021 | none | `probes/p20_field_store_after_mutating_call.mojo`; `probes/p21_field_store_variants.mojo` |
| F19 | At `-O0` an initializer that fills a field in a nested loop frees a pointer that was never allocated; finding C18 says only the lab's builds showed it, not the stock release (which of the lab's patches brought it: unclear). | 0022, 0023 | none | `probes/repros/r02_init_nested_loop_O0.mojo`; `toolchain/probes/aggregate-lifetimes/init_nested_loop_o0.mojo` |
| F20 | The Python bindings assume CPython's object header layout at build time, which is wrong for a free-threaded CPython (a crash building a `PythonModuleBuilder`, per toolchain/PYTHON-ABI.md). | 0024 | none | `toolchain/probes/python_abi.mojo`; `toolchain/probes/python_abi_extension.mojo` (both need CPython interpreters) |
| F21 | Float formatting writes some doubles with a neighbour's digits, which then read back as the neighbour, and takes the odd last digit at some ties. | 0026 | report 06 | `docs/upstream-reports/repros/float_repr.mojo`; `toolchain/probes/float-format.mojo` |
| F22 | A field typed by a trait's associated type (`T.Out`) reads as never initialized ("use of uninitialized value"). | 0027 | none | `probes/crashers/c12_associated_type_field.mojo` (matched; note 9); `toolchain/probes/associated-field-lifetime.mojo` |
| F23 | `_Global` frees its value at teardown without destroying it. | 0028 | report 08 | `docs/upstream-reports/repros/global_teardown.mojo`; `toolchain/probes/global-drop.mojo` |
| F24 | A `_Global` named by joining a parameter allocates its name on every lookup and never frees it. | 0029 | report 09 | `docs/upstream-reports/repros/global_joined_name.mojo`; `toolchain/probes/global-key.mojo` |
| F25 | An indexed global is hidden while its own finalizer runs, so a finalizer that looks it up again (a Python object's destructor at interpreter shutdown) does not find it. | 0030 | none | `toolchain/probes/global-indexed.mojo` |
| F26 | The target-OS predicates go through `String`, which makes a recursive declaration when a package with generic byte-span helpers is precompiled. | 0031 | none | `toolchain/probes/target-os.mojo` (with `toolchain/probes/target_os_package/__init__.mojo`) |
| F27 | A conditional expression whose destination type is only partly bound is not given concrete types and origins for its branches (what the release does with one: unclear). | 0032 | none | `toolchain/probes/contextual-conditional.mojo` |
| F28 | Typed `unsafe_memcmp` compares four bytes at a time and can give the reverse order on little-endian hosts. | 0033 | none | `toolchain/probes/typed-memory-order.mojo` (matched) |
| F29 | Masked loads, stores, gathers and scatters do not show their alignment to LLVM lowering at `-O0` (what the release does then: unclear). | 0034 | none | `toolchain/probes/masked-memory.mojo` (matched) |
| F30 | The raise-for-loops pass turns a loop into a counted for-loop without checking that a for-loop can express it: work before the exit test loses its last run, an exit test under another `if` fails the build, and uses nested on the exit path fail the build under AddressSanitizer (rule 14). | 0035 (0036 and 0037 then widen what the pass takes) | report 11; report 10 (the AddressSanitizer symptom) | `docs/upstream-reports/repros/loop_exit_effect.mojo`; `docs/upstream-reports/repros/loop_nested_exit_test.mojo`; `docs/upstream-reports/repros/asan_while_len_pop.mojo`; `probes/p23_effect_before_exit_test.mojo`; `probes/p24_nested_exit_test.mojo` |
| F31 | The range rewrite in the same file takes any iterator that stops on equality for a range, and erases the `else` clause of a `for` over a range (rules 15 and 16). | 0035, 0036 | report 11 | `docs/upstream-reports/repros/iterator_stops_on_equal.mojo`; `docs/upstream-reports/repros/for_else_over_range.mojo`; `probes/p25_iterator_stops_on_equal.mojo`; `probes/p26_for_else_over_range.mojo` |
| F32 | `ForOp::getTripCount` divides by the step without reading which way the loop's test points: a constant zero step crashes the compiler (rule 14). | 0035 | report 11 | `docs/upstream-reports/repros/loop_step_zero.mojo`; `probes/crashers/c16_loop_step_zero.mojo` |
| F33 | Unrolling by a factor makes one unrolled pass too many for a loop that runs up to and including its bound (hand-written IR only). | 0035 | report 11 | none as a file (an IR case in the patch itself) |
| F34 | Four passes assume that a for-loop's body ends by yielding (the remover of loops without effect, unrolling, the lowering of for-loops, `mem-2-reg`) and drop a `return` or crash; Mojo source reaches this only through patch 0035. | 0038, 0039 | report 11 (three passes); report 12 (`mem-2-reg`) | `probes/p30_slot_in_loop_that_returns.mojo`; `toolchain/probes/known-exits.mojo`; `toolchain/probes/loop-exit.mojo` (matched). All are right on the release. |
| F35 | `ForOp::getTripCount` overflows for a loop whose variable wraps before the loop ends, and unrolling then erases a loop that leaves only by a `return` (whether Mojo source reaches it on the release: unclear). | 0038 | report 11 | none as a file (IR cases in the patch itself) |
| F36 | A loop without effect is erased though it may never end (`while i < n: i += 2`), and the program goes on where it should hang. | 0040 | none (note 5) | none as a file (`toolchain/checks/loop-removal-check.py` writes IR loops and checks them) |
| F37 | SCCP: an exit known to be taken inside a region that may not run (an `elif` arm, a `try` or `except` block, a `comptime if`) makes the code after that region dead, so a function gives one pass's answer for every input (rule 17). | 0041 | report 12 | `docs/upstream-reports/repros/exit_under_known_condition.mojo`; `probes/p27_exit_under_known_condition.mojo` |
| F38 | SCCP: a `return` or a raise does not count as leaving, so the pass walks on and reads a value nothing gave it; the build fails now and then, differently each time (rule 19). | 0042 | report 12 | `docs/upstream-reports/repros/set_before_known_return.mojo`; `probes/p29_set_before_known_return.mojo` |
| F39 | The for-loop's branch targets are decided by the sign of its step, not by its test (hand-written IR only). | 0043 | report 12 | none as a file (IR cases in the patch itself) |
| F40 | SCCP: the way past a for-loop that makes no pass is not among its ways out, so an inlined counted loop gives the value of its passes when it made none (rule 18). | 0044 | report 12 | `docs/upstream-reports/repros/loop_makes_no_pass.mojo`; `probes/p28_loop_that_makes_no_pass.mojo` |
| F41 | `simplify-cf` counts a raise against the nearest `lit.try`, not the one it names, and removes a `lit.try` that is still raised to (hand-written IR only). | 0045 | report 12 | none as a file (IR cases in the patch itself) |
| F42 | On Linux the driver does not put an external ASAN runtime (`--external-libasan`) first among the program's libraries (what fails then: unclear). | Linux 0001 | none | `toolchain/probes/asan_allocation.mojo`; `toolchain/probes/asan_negative.mojo` |
| F43 | An `Optional`, or bounds-checked `List` indexing, before a coroutine's first `__await` crashes the compiler, with a message that varies (rule 10, finding C13). | unclear: the series repairs it and the patch has not been isolated (report 04 and finding C13 say so) | report 04; comment on #7249 ("possibly" the same bug) | `docs/upstream-reports/repros/optional_before_await.mojo`; `probes/crashers/c06_asyncrt_list_index_loop.mojo`; `probes/crashers/c07_optional_before_first_await.mojo` |
| F44 | `os.listdir` copies a whole `struct dirent` out of each record, past the end of readdir's buffer. | none (the reports' README has "not checked" for the patched toolchain) | report 07 | `docs/upstream-reports/repros/listdir_overread.mojo` |

Written up (25): by a report F03, F04, F11, F15, F21, F23, F24, F30 to F35, F37 to F41, F43 and
F44 (20); by a comment only F01, F02, F07, F10 and F17 (5). The comments on #6527 and #7249 add to
F04 and F43, which reports 01 and 04 already cover.

Not written up (19): with a Mojo program F05, F09, F12, F16, F18, F19, F20, F22, F25, F26, F27,
F28, F29 and F42 (14); with an IR test only F06, F08, F13 and F14 (4); with no file F36 (1).

How the reports map onto faults: reports 01 to 09 describe one fault each. Report 10 is one
symptom of F30. Report 11 describes F30 to F33, F35 and three of the four passes of F34; its
faults are grouped here by the function at fault, as its own "Cause" section is. Report 12
describes F37, F38 and F40 as its three faults, and F39, F41 and the fourth pass of F34 as
"related places".

## Reproductions that no source ties to a patch

These fail on the release and build with the patched toolchain (ASYNC-ENVELOPE.md: "all 16
crashers build"), but no document says which patch repairs them, and none has a report. They are
not counted above.

| File | What the release does | Patch | Report |
|---|---|---|---|
| `probes/crashers/c04_nested_noinline_after_suspend.mojo` | Nested `@no_inline` awaits with a capturing suspension body crash the compiler. | unclear | none |
| `probes/crashers/c13_async_witness_register_arg.mojo` (lib) | An `__async` trait method that takes the trait's associated type, called from generic code with a register-passable type, crashes the compiler or fails with a tail-call or dominance error (finding C19). | unclear | none |
| `probes/crashers/c14_loop_on_awaited_status_field.mojo` (lib) | A loop whose condition reads a field of a struct an await returned, reassigned in the loop, never finishes compiling (rule 13). Its outline is that of F11's hang, but no source says it is the same fault. | unclear | none |

Also without a file, and so not counted: the compiler crashing at `-O0` on this project's programs
(rule 4; note 10), the shapes of rule 6 other than p16, and the unreduced shapes listed under
"Found while building Milestone 1" in probes/README.md.

## Notes: links that are not stated outright, and sources that disagree

1. Patch 0001 and the comment on #7257. The comment names crasher c03 and no patch, and no
   document names patch 0001 for rule 2 (ASYNC-ENVELOPE.md gives only the lab's build of
   2026-10-25). The link is by the diff: the patch replaces the `i1` that the failure's message
   complains about, NOTES.md lists "raising-await representation" first among what the series
   repairs, and finding C9 says the lab had "a stdlib-side correction in progress".
2. Patch 0020 and the comment on #7241. The comment names no patch. Finding C16 says that the
   fault is #7241 and that patch 0020 repairs it, probes/README.md gives patch 0020 for p31, and
   `toolchain/probes/argument-lifetimes/stack_allocation_tail_call.mojo` is adapted from the
   issue's own program.
3. Patch 0011 and report 04. Report 04 names the patch, but as a crash its fault "resembles", and
   says that which patch repairs its own fault "has not been isolated". So 0011 is not counted as
   covered by report 04, and F43 has no patch.
4. Patches 0036 to 0038 and report 11. The report describes them in order as "a second patch", "a
   third" and "a fourth", without numbers; the reports' README names only patch 0035 in its row.
   ASYNC-ENVELOPE.md gives the numbers in the same order.
5. Patch 0040 and report 12. Report 12 says the toolchain repairs its faults with "patches 0039 to
   0045", a range that includes 0040, but neither it nor report 11 describes the erased loop that
   may never end. F36 is counted as not written up.
6. Patch 0030 changes `Mojo/lib/CompilerRT/Globals.cpp`, the runtime library that compiled
   programs link, which is none of the six kinds; it is filed under `compiler: other`.
7. Crasher c01 and patch 0011. ASYNC-ENVELOPE.md gives 0011 for the crash on destructible values
   before the first suspension. probes/README.md and finding C6 say that an earlier build of the
   lab's, without 0011, already built c01 in 33 tries of 34, and that 0011 repaired the crash that
   was left. So other patches bear on c01 as the release fails it; which ones: unclear.
8. The reports' README and report 12 disagree on the patches: the README's row has "patches 0041,
   0042, 0044", the report's text "patches 0039 to 0045".
9. Crasher c12. probes/README.md and the crasher's own header say that the lab's toolchain fails
   it too and "plans a repair". NOTES.md describes patch 0027 with the crasher's own shape
   (`Holder[T].value: T.Out`), and ASYNC-ENVELOPE.md says all 16 crashers build. The first two
   look out of date.
10. Rule 4 (`-O0`). The head of ASYNC-ENVELOPE.md says that the toolchain repairs every fault
    listed and that rules 1 to 7 no longer bind; its older paragraph on the lab's compiler says
    rule 4 "is not fixed in general", and the comment on #6527 says patch 0005 "does not fix every
    `-O0` case".
11. NOTES.md says of patches 0039 to 0046 that "all but the first two are faults of Mojo 1.2.0
    itself". Its own note on patch 0040, and CHANGELOG.md, say that the stock compiler already
    erases `while i < n: i += 2`; report 12 lists the `mem-2-reg` fault of patch 0039 as one in a
    file upstream has not changed, reached only from hand-written IR.
12. probes/README.md (the row for p30) calls patches 0035 to 0038 "the lab's". NOTES.md and
    toolchain/README.md say that patches 0035 to 0046 are this project's.
13. The checks of async closure captures (`toolchain/probes/async-capture-arguments.mlir` and the
    programs in `toolchain/probes/async-capture-origins/`) are tied to no patch by any document.
    By its diff 0014 is the likeliest; they are left out of the tables as unclear.
