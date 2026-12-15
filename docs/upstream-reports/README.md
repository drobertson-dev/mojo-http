# Bug reports for upstream Mojo

Reports of faults this project found in Mojo 1.2.0 (the compiler, its
runtime and the standard library), each with a small reproducer and the
toolchain patch that repairs it. The reproducers use only the standard library;
[the record](../ASYNC-ENVELOPE.md) has each fault as it shows in code, and
this project's toolchain ([toolchain/](../../toolchain/README.md)) the
patches.

[INDEX.md](INDEX.md) lists every patch the toolchain carried as of
2026-11-22, the fault it repairs, its reproduction here and whether a report
below covers it: about 44 distinct faults, 25 of them written up in reports
01 to 12 and the comments, 19 not yet. Reports 13 to 17 were added on
2026-11-30 and 2026-12-01, and reports 18 to 29 on 2026-12-14 and
2026-12-15: they write up the faults that until then had a patch and a test
program and no report.

**Which are fixed upstream.** Every reproduction was run on 2026-12-14 with
Modular's nightly 1.4.0.dev2026121417, Linux x86-64 (the column below).
Fixed there: 01, 04, 05, 06, 10, 11 and 13, and most of 12. Still there: the
rest. Reports 18 to 29 were written then and hold only faults that
nightly still shows.

That nightly no longer has `_asyncrt._run`, which the reproductions of
reports 01, 03, 04 and 05 use, so those four do not build there as written.
Their cells give what a program that drives the coroutine itself shows on
that nightly, or what the nightly of 2026-12-04 showed.

Reports 01 to 12 had no upstream issue as of 2026-10-25 (all open and closed
modular/modular issues mentioning async, coroutines or `await` were checked,
plus targeted searches). They are written in the format of Modular's Mojo bug
template, with comments for issues that already exist.

To run a reproducer with Modular's release, which shows the fault, and
with this project's compiler, which does not:

```sh
pixi run -e stock sh -c '$CONDA_PREFIX/bin/mojo run docs/upstream-reports/repros/loop_values.mojo'
pixi run mojo run docs/upstream-reports/repros/loop_values.mojo
```

| Report | Symptom | Repro | On Mojo 1.2.0 | On the nightly 1.4.0.dev2026121417 | With this project's toolchain (the patch) |
|---|---|---|---|---|---|
| [01](01-loop-values-after-suspending-loop.md) | values modified in a loop that awaits read back wrong; `for` over `range(a, b)` hangs | [loop_values.mojo](repros/loop_values.mojo) | 5000 instead of 5005; hang | fixed (on the nightly of 2026-12-04; see above) | 5005, 50, 36 (patch 0005) |
| [02](02-destructor-runs-twice-in-loop.md) | value destroyed twice; a variant hangs the compiler | [destroyed_twice.mojo](repros/destroyed_twice.mojo), [lifetime_hang.mojo](repros/lifetime_hang.mojo) | 8 drops for 4 copies; build never finishes | still: 8 drops for 4 copies; the build never finishes | 5 drops; builds in 1 s (patch 0013) |
| [03](03-awaited-child-frame-leak.md) | each await of a non-inlined suspending child leaks its frame | [frame_leak.mojo](repros/frame_leak.mojo) | 80 bytes per await | still: 64 bytes per await (measured with a program that drives the coroutine itself; see above) | no growth (patch 0004) |
| [04](04-optional-before-first-await-crashes.md) | an `Optional` (or bounds-checked `List` indexing) before the first `__await` crashes the compiler | [optional_before_await.mojo](repros/optional_before_await.mojo) | build fails (message varies) | fixed (on the nightly of 2026-12-04; see above) | builds, prints 3 |
| [05](05-stack-temporary-read-after-resume.md) | a resumed coroutine reads a stack temporary of an earlier resume (List bounds checks) | [list_index_stale_stack.mojo](repros/list_index_stale_stack.mojo) | correct output; ASAN stack-use-after-return | fixed: no report, with a program that drives the coroutine itself (see above) | ASAN clean (patch 0017) |
| [06](06-float-written-reads-back-as-another-double.md) | (standard library) some doubles from 1e15 to 1e39 are written with a neighbour's digits, and read back as it; some ties take the odd last digit | [float_repr.mojo](repros/float_repr.mojo) | 4 lines `round-trips: False`, 2 with another last digit | fixed | every line unchanged (patch 0026) |
| [07](07-listdir-reads-past-readdir-buffer.md) | (standard library) `os.listdir` copies a whole `struct dirent` out of each record, past the end of readdir's buffer | [listdir_overread.mojo](repros/listdir_overread.mojo) | ASAN heap-buffer-overflow on macOS; "300 entries" without ASAN | still, by reading its source (each `dirent` is copied whole); not run on macOS | not checked |
| [08](08-global-teardown-skips-the-destructor.md) | (standard library) `_Global`'s teardown frees its value without destroying it | [global_teardown.mojo](repros/global_teardown.mojo) | never prints "destroyed" | still: never prints "destroyed" (upstream issue #7109) | patch 0028 |
| [09](09-global-joined-name-allocates-per-lookup.md) | (standard library or compiler) a `_Global` named by joining a parameter allocates on every lookup | [global_joined_name.mojo](repros/global_joined_name.mojo) | 64 bytes a lookup | still: 124 MiB on Linux | patch 0029 |
| [10](10-asan-while-len-pop.md) | (compiler, AddressSanitizer builds) `while len(list) > 0:` around `list.pop(i)` fails to build with `--sanitize address` | [asan_while_len_pop.mojo](repros/asan_while_len_pop.mojo) | builds without the sanitizer; with it, "operand #0 does not dominate this use" on linux-64 | fixed | builds, 4950 (patch 0035) |
| [11](11-loop-loses-what-runs-before-its-exit-test.md) | (compiler) a `while True:` that counts runs what comes before its exit test one time fewer; an iterator of one's own that stops on equality is cut short; the exit test inside another `if` fails the build; a step of zero crashes the compiler; the `else` clause of a `for` over a range never runs | [loop_exit_effect.mojo](repros/loop_exit_effect.mojo), [iterator_stops_on_equal.mojo](repros/iterator_stops_on_equal.mojo), [loop_nested_exit_test.mojo](repros/loop_nested_exit_test.mojo), [loop_step_zero.mojo](repros/loop_step_zero.mojo), [for_else_over_range.mojo](repros/for_else_over_range.mojo) | "sends: 4" for 5; 0 passes for 10; "'sccp' can only be run on operations with all single block regions"; a segmentation fault; the `else` clause never runs | fixed, the step of zero too | sends: 5; 10; builds, 10; builds, 0; the clause runs (patch 0035) |
| [12](12-optimizer-drops-code-after-an-exit-it-knows.md) | (compiler) an `if` that leaves under a condition the optimizer knows makes it drop live code: an `if`/`elif` in a loop, an `except` block or a `comptime if` gives one pass's answer for every input; a variable set before such a `return` fails the build now and then; an inlined counted loop that makes no pass gives the value of the passes it did not make | [exit_under_known_condition.mojo](repros/exit_under_known_condition.mojo), [set_before_known_return.mojo](repros/set_before_known_return.mojo), [loop_makes_no_pass.mojo](repros/loop_makes_no_pass.mojo) | 1 for 0 and for 2, the loop left though nothing was raised; 12 of 18 builds fail, each differently; 1 for 0 | in part: `loop_makes_no_pass` gives 1 for 0 in its cases B and C; the rest is fixed (6 of 6 builds) | 0 and 2, not left; builds every time; 0 (patches 0041, 0042, 0044) |
| [13](13-loop-with-field-store-never-finishes-compiling.md) | (compiler) a loop that stores a field of a value after a nested `for`, with the field stored again after the loop, never finishes compiling; a loop that moves the field out before two nested `for`s is refused | [loop_field_store_hang.mojo](repros/loop_field_store_hang.mojo), [loop_move_then_nested_for.mojo](repros/loop_move_then_nested_for.mojo) | build never finishes; "cannot be consumed, because 's' is used later" | fixed: both build, `f 1` and `f 9` | builds, `f 1` (patch 0063); builds, `f 9` (patch 0067) |
| [14](14-splitroot-aborts-on-a-path-that-begins-with-a-non-ascii-character.md) | (standard library) `os.path.splitroot` ends the process on a path that begins with a character longer than one byte | [splitroot_non_ascii.mojo](repros/splitroot_non_ascii.mojo) | `Assert Error: String span ends on, 1 which is not a codepoint boundary` | still | the path's parts (patch 0064) |
| [15](15-comptime-for-jump-from-an-inner-loops-else-does-nothing.md) | (compiler) a `break` or `continue` of an outer `comptime for`, written in the `else` clause of an inner `comptime for`, does nothing | [comptime_for_nested_else.mojo](repros/comptime_for_nested_else.mojo) | 306 for every argument | still: 306 for every argument | 206 206 206 306 and 2 104 206 306 (patch 0068) |
| [16](16-comptime-if-arm-ending-in-a-jump-crashes-the-compiler.md) | (compiler) a `comptime if` arm that ends in `continue`, inside a run-time `if` in a `comptime for`, with another such arm after it, crashes the compiler at `-O1` and above; in a method of a parametric struct the same fault is a build error at `-O0` in some builds and not in others | [comptime_if_jump_crash.mojo](repros/comptime_if_jump_crash.mojo), [comptime_if_jump_build_error.mojo](repros/comptime_if_jump_build_error.mojo) | segmentation fault at the default level; the second fails in about one build in three | still: segmentation fault; the second fails in 3 of 12 builds | builds, `11 207`; the second builds every time, `112` (patch 0068) |
| [17](17-finally-that-always-jumps-inside-another-try-is-refused.md) | (compiler) a `try` whose `finally` clause always ends in `continue`, `break` or `return`, inside another `try`, is refused | [finally_always_jumps.mojo](repros/finally_always_jumps.mojo) | "use of uninitialized value" for a value that is set | still | 2 2 2 3 and 23 23 23 24 (patch 0074) |
| [18](18-conditional-expression-of-two-string-literals-crashes-the-compiler.md) | (compiler) a conditional expression of two string literals, for a variable declared `StringSpan`, crashes the compiler | [conditional_string_literals.mojo](repros/conditional_string_literals.mojo) | the compiler aborts at every level | still: the compiler aborts | builds, `10 0` and `1 4 0` (patch 0032) |
| [19](19-loop-that-cannot-end-is-removed.md) | (compiler) a loop that can never end is removed at `-O1` and above, and the program goes on past it | [loop_that_cannot_end.mojo](repros/loop_that_cannot_end.mojo) | "went on past a loop that cannot end: 7" at `-O1`, `-O2`, `-O3` | still: the same | runs until it is stopped, at every level (patch 0040) |
| [20](20-try-after-a-loop-that-always-returns-crashes-the-compiler.md) | (compiler) a `try` after a loop that every pass leaves by returning crashes the compiler at `-O1` and above | [try_after_loop_that_returns.mojo](repros/try_after_loop_that_returns.mojo) | segmentation fault at `-O1`, `-O2`, `-O3` | still: segmentation fault | builds, `2 2` (patch 0053) |
| [21](21-comptime-for-continue-in-a-run-time-loops-else.md) | (compiler) a `continue` of a `comptime for`, written in the `else` clause of a run-time loop of its body, does nothing at `-O0` and is refused above | [comptime_for_continue_in_else.mojo](repros/comptime_for_continue_in_else.mojo) | `33 33 33 33` at `-O0`; "'hlcf.break' op specifies 1 branch inputs but target expected 0" above | still: the same | `22 22 22 33` at every level (patch 0061) |
| [22](22-indexed-global-is-gone-while-its-finalizer-runs.md) | (runtime) an indexed `_Global` is taken out of its table before its finalizer is called, so a finalizer that looks it up makes a second value | [global_indexed_finalizer.mojo](repros/global_indexed_finalizer.mojo) | not shown by a program: the finalizer runs no destructor (report 08) | still, by reading its source (`AtomicGlobalEntry::destroy` is unchanged) | "finalized, and found itself" (patches 0028 and 0030) |
| [23](23-atof-reads-past-a-one-character-text.md) | (standard library) `atof` reads one byte past a text that is only a sign, white space or one letter | [atof_short_text.mojo](repros/atof_short_text.mojo) | ASAN heap-buffer-overflow, a read of 1 byte in `_is_inf` | still: the same report | ASAN clean (patch 0054) |
| [24](24-owned-argument-of-an-awaited-coroutine-does-not-build.md) | (async) an owned `String` or `List` argument of an awaited coroutine does not build | [owned_argument_await.mojo](repros/owned_argument_await.mojo) | "use of uninitialized value '(expression temporary)'" | still: the same error | builds, `17 133` (patch 0014) |
| [25](25-coroutine-awaited-and-called-does-not-build.md) | (async) a coroutine with two suspensions that is awaited in one place and called in another does not build | [awaited_and_called.mojo](repros/awaited_and_called.mojo) | "Terminator found in the middle of a basic block!" at `-O3` | still: the same error, at `-O0` and `-O3` | builds, `1 1` (patch 0049) |
| [26](26-child-coroutine-with-a-try-or-match-crashes-the-compiler.md) | (async) a child coroutine with a `try` or a `match` around its awaits crashes the compiler | [child_try_or_match.mojo](repros/child_try_or_match.mojo) | segmentation fault | still: segmentation fault | builds, `2` and `12101 12101 12125` (patches 0050 and 0060) |
| [27](27-child-whose-first-await-is-under-an-if-never-finishes.md) | (async) a child coroutine whose first suspension is under an `if` never finishes | [first_await_under_an_if.mojo](repros/first_await_under_an_if.mojo) | segmentation fault; one of the two alone builds at `-O3` and never finishes | still: builds, and neither ever returns (`-1 -1`) | `1026 971089` (patch 0050) |
| [28](28-suspension-that-branches-in-a-coroutine-awaited-and-called.md) | (async) an awaitable whose suspension holds an `if`, in a coroutine that is awaited and also called, crashes the compiler | [suspension_body_branches.mojo](repros/suspension_body_branches.mojo) | segmentation fault, or a build that never finishes | still: the same | builds, `16 12011 102` (patch 0062) |
| [29](29-memcmp-of-four-byte-elements-orders-by-the-last-differing-byte.md) | (standard library) `unsafe_memcmp` of elements whose size is a multiple of four orders by the last differing byte of a word, not the first (the case of upstream issue #6859 is fixed; this one is not) | [memcmp_word_order.mojo](repros/memcmp_word_order.mojo) | `-1 1` for the same bytes compared as `UInt32` and as bytes | still: the same | `1 1` (patch 0033) |

[Comments for existing issues](comments-on-existing-issues.md) (#7368 and
#7257 have been closed upstream since): #7368 (same
bug as probe p08, with patch 0002), #7257 (smaller variant), #7361 (the
non-raising variant, with patch 0012), #6527 (the same store error at `-O3`),
#7249 (probably report 04), #7241 (`tail` calls passing caller allocas,
reached here through a `var` argument with no unsafe code; repro
[var_arg_tail_call.mojo](repros/var_arg_tail_call.mojo)).

The repros use only the standard library (01 and 03 run on the stdlib AsyncRT
via `_run`/`create_task`; 24 to 28 drive their coroutines by hand through
`std.builtin._coroutine`, so they also build on a nightly without `_run`).
They are not part of any test lane. `lifetime_hang.mojo` never finishes
compiling on 1.2.0 or on the nightly, `loop_field_store_hang.mojo` and
sometimes `suspension_body_branches.mojo` on 1.2.0, and
`loop_that_cannot_end.mojo` is a program that is meant never to end.

Two of this project's async patches have no report, because main has
replaced the frame evaluation they repair. Patch 0066: an awaitable whose
suspension ends in a branch, awaited where two paths meet that have
suspended a different number of times. A program for it does not build on
1.2.0 and is right on the nightly. Patch 0065: the walk that numbered a
coroutine's states gave up after 20,000 turns, whatever the function; main's
analysis has no such walk.
