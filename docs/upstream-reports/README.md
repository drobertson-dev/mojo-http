# Bug reports for upstream Mojo

Reports of faults this project found in Mojo 1.2.0 (the compiler, and four
in the standard library), each with a small reproducer and the toolchain
patch that repairs it. The reproducers use only the standard library;
[the record](../ASYNC-ENVELOPE.md) has each fault as it shows in code, and
this project's toolchain ([toolchain/](../../toolchain/README.md)) the
patches.

[INDEX.md](INDEX.md) lists every patch the toolchain carried as of
2026-11-22, the fault it repairs, its reproduction here and whether a report
below covers it: about 44 distinct faults, 25 of them written up in reports
01 to 12 and the comments, 19 not yet. Reports 13 to 17 were added on
2026-11-30 and 2026-12-01; their patches come with this project's next
release.

**Which are fixed upstream.** Every reproduction was run on 2026-12-04 with
Modular's nightly 1.3.0.dev2026120405, Linux x86-64 (the column below).
Fixed there: 01, 04, 05, 06 and 10, most of 11 and 12. Still there: the
rest. When Modular releases 1.3, the reports still showing are what is left
to look at.

None had an upstream issue as of 2026-10-25 (all open and closed
modular/modular issues mentioning async, coroutines or `await` were checked,
plus targeted searches). They are written in the format of Modular's Mojo bug
template, with comments for issues that already exist.

To run a reproducer with Modular's release, which shows the fault, and
with this project's compiler, which does not:

```sh
pixi run -e stock sh -c '$CONDA_PREFIX/bin/mojo run docs/upstream-reports/repros/loop_values.mojo'
pixi run mojo run docs/upstream-reports/repros/loop_values.mojo
```

| Report | Symptom | Repro | On Mojo 1.2.0 | On the nightly 1.3.0.dev2026120405 | With this project's toolchain (the patch) |
|---|---|---|---|---|---|
| [01](01-loop-values-after-suspending-loop.md) | values modified in a loop that awaits read back wrong; `for` over `range(a, b)` hangs | [loop_values.mojo](repros/loop_values.mojo) | 5000 instead of 5005; hang | fixed | 5005, 50, 36 (patch 0005) |
| [02](02-destructor-runs-twice-in-loop.md) | value destroyed twice; a variant hangs the compiler | [destroyed_twice.mojo](repros/destroyed_twice.mojo), [lifetime_hang.mojo](repros/lifetime_hang.mojo) | 8 drops for 4 copies; build never finishes | still: 8 drops for 4 copies; the build never finishes | 5 drops; builds in 1 s (patch 0013) |
| [03](03-awaited-child-frame-leak.md) | each await of a non-inlined suspending child leaks its frame | [frame_leak.mojo](repros/frame_leak.mojo) | 80 bytes per await | still: 80 bytes per await | no growth (patch 0004) |
| [04](04-optional-before-first-await-crashes.md) | an `Optional` (or bounds-checked `List` indexing) before the first `__await` crashes the compiler | [optional_before_await.mojo](repros/optional_before_await.mojo) | build fails (message varies) | fixed | builds, prints 3 |
| [05](05-stack-temporary-read-after-resume.md) | a resumed coroutine reads a stack temporary of an earlier resume (List bounds checks) | [list_index_stale_stack.mojo](repros/list_index_stale_stack.mojo) | correct output; ASAN stack-use-after-return | fixed: no report (1.2.0 shows it on Linux too, with `ASAN_OPTIONS=detect_stack_use_after_return=1`) | ASAN clean (patch 0017) |
| [06](06-float-written-reads-back-as-another-double.md) | (standard library) some doubles from 1e15 to 1e39 are written with a neighbour's digits, and read back as it; some ties take the odd last digit | [float_repr.mojo](repros/float_repr.mojo) | 4 lines `round-trips: False`, 2 with another last digit | fixed | every line unchanged (patch 0026) |
| [07](07-listdir-reads-past-readdir-buffer.md) | (standard library) `os.listdir` copies a whole `struct dirent` out of each record, past the end of readdir's buffer | [listdir_overread.mojo](repros/listdir_overread.mojo) | ASAN heap-buffer-overflow on macOS; "300 entries" without ASAN | still, by reading its source (each `dirent` is copied whole); not run on macOS | not checked |
| [08](08-global-teardown-skips-the-destructor.md) | (standard library) `_Global`'s teardown frees its value without destroying it | [global_teardown.mojo](repros/global_teardown.mojo) | never prints "destroyed" | still: never prints "destroyed" | patch 0028 |
| [09](09-global-joined-name-allocates-per-lookup.md) | (standard library or compiler) a `_Global` named by joining a parameter allocates on every lookup | [global_joined_name.mojo](repros/global_joined_name.mojo) | 64 bytes a lookup | still: 126 MB on Linux | patch 0029 |
| [10](10-asan-while-len-pop.md) | (compiler, AddressSanitizer builds) `while len(list) > 0:` around `list.pop(i)` fails to build with `--sanitize address` | [asan_while_len_pop.mojo](repros/asan_while_len_pop.mojo) | builds without the sanitizer; with it, "operand #0 does not dominate this use" on linux-64 | fixed | builds, 4950 (patch 0035) |
| [11](11-loop-loses-what-runs-before-its-exit-test.md) | (compiler) a `while True:` that counts runs what comes before its exit test one time fewer; an iterator of one's own that stops on equality is cut short; the exit test inside another `if` fails the build; a step of zero crashes the compiler; the `else` clause of a `for` over a range never runs | [loop_exit_effect.mojo](repros/loop_exit_effect.mojo), [iterator_stops_on_equal.mojo](repros/iterator_stops_on_equal.mojo), [loop_nested_exit_test.mojo](repros/loop_nested_exit_test.mojo), [loop_step_zero.mojo](repros/loop_step_zero.mojo), [for_else_over_range.mojo](repros/for_else_over_range.mojo) | "sends: 4" for 5; 0 passes for 10; "'sccp' can only be run on operations with all single block regions"; a segmentation fault; the `else` clause never runs | in part: the step of zero still crashes the compiler; the rest is fixed | sends: 5; 10; builds, 10; builds, 0; the clause runs (patch 0035) |
| [12](12-optimizer-drops-code-after-an-exit-it-knows.md) | (compiler) an `if` that leaves under a condition the optimizer knows makes it drop live code: an `if`/`elif` in a loop, an `except` block or a `comptime if` gives one pass's answer for every input; a variable set before such a `return` fails the build now and then; an inlined counted loop that makes no pass gives the value of the passes it did not make | [exit_under_known_condition.mojo](repros/exit_under_known_condition.mojo), [set_before_known_return.mojo](repros/set_before_known_return.mojo), [loop_makes_no_pass.mojo](repros/loop_makes_no_pass.mojo) | 1 for 0 and for 2, the loop left though nothing was raised; 12 of 18 builds fail, each differently; 1 for 0 | in part: `loop_makes_no_pass` gives 1 for 0 in its cases B and C; the rest is fixed (6 of 6 builds) | 0 and 2, not left; builds every time; 0 (patches 0041, 0042, 0044) |
| [13](13-loop-with-field-store-never-finishes-compiling.md) | (compiler) a loop that stores a field of a value after a nested `for`, with the field stored again after the loop, never finishes compiling; a loop that moves the field out before two nested `for`s is refused | [loop_field_store_hang.mojo](repros/loop_field_store_hang.mojo), [loop_move_then_nested_for.mojo](repros/loop_move_then_nested_for.mojo) | build never finishes; "cannot be consumed, because 's' is used later" | still: the build never finishes; refused | builds, `f 1` (patch 0063); builds, `f 9` (patch 0067) |
| [14](14-splitroot-aborts-on-a-path-that-begins-with-a-non-ascii-character.md) | (standard library) `os.path.splitroot` ends the process on a path that begins with a character longer than one byte | [splitroot_non_ascii.mojo](repros/splitroot_non_ascii.mojo) | `Assert Error: String span ends on, 1 which is not a codepoint boundary` | still | the path's parts (patch 0064) |
| [15](15-comptime-for-jump-from-an-inner-loops-else-does-nothing.md) | (compiler) a `break` or `continue` of an outer `comptime for`, written in the `else` clause of an inner `comptime for`, does nothing | [comptime_for_nested_else.mojo](repros/comptime_for_nested_else.mojo) | 306 for every argument | still: 306 for every argument | 206 206 206 306 and 2 104 206 306 (patch 0068) |
| [16](16-comptime-if-arm-ending-in-a-jump-crashes-the-compiler.md) | (compiler) a `comptime if` arm that ends in `continue`, inside a run-time `if` in a `comptime for`, with another such arm after it, crashes the compiler at `-O1` and above; in a method of a parametric struct the same fault is a build error at `-O0` in some builds and not in others | [comptime_if_jump_crash.mojo](repros/comptime_if_jump_crash.mojo), [comptime_if_jump_build_error.mojo](repros/comptime_if_jump_build_error.mojo) | segmentation fault at the default level; the second fails in about one build in three | still: segmentation fault; the second fails in 3 of 12 builds | builds, `11 207`; the second builds every time, `112` (patch 0068) |
| [17](17-finally-that-always-jumps-inside-another-try-is-refused.md) | (compiler) a `try` whose `finally` clause always ends in `continue`, `break` or `return`, inside another `try`, is refused | [finally_always_jumps.mojo](repros/finally_always_jumps.mojo) | "use of uninitialized value" for a value that is set | still | 2 2 2 3 and 23 23 23 24 (patch 0074) |

[Comments for existing issues](comments-on-existing-issues.md) (#7368 and
#7257 have been closed upstream since): #7368 (same
bug as probe p08, with patch 0002), #7257 (smaller variant), #7361 (the
non-raising variant, with patch 0012), #6527 (the same store error at `-O3`),
#7249 (probably report 04), #7241 (`tail` calls passing caller allocas,
reached here through a `var` argument with no unsafe code; repro
[var_arg_tail_call.mojo](repros/var_arg_tail_call.mojo)).

The repros use only the standard library (01 and 03 run on the stdlib AsyncRT
via `_run`/`create_task`); they are not part of any test lane, and
`lifetime_hang.mojo` and `loop_field_store_hang.mojo` never finish compiling
on 1.2.0 or on the nightly.
