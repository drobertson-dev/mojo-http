# Bug reports for upstream Mojo

Draft reports of Mojo compiler (and four standard library) bugs this project found, kept here for anyone
exploring the compiler's async lowering. **They have not been filed
upstream.** Each has a small reproducer that uses only the standard library;
[the record](../ASYNC-ENVELOPE.md) has each fault as it shows in code, and
this project's toolchain ([toolchain/](../../toolchain/README.md)) the patch
that repairs it.

[INDEX.md](INDEX.md) lists every patch the toolchain carries, the fault it
repairs, its reproduction here and whether a report below covers it: about
44 distinct faults, 25 of them written up in the twelve reports and the
comments, 19 not yet.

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

| Report | Symptom | Repro | On Mojo 1.2.0 | With this project's toolchain (the patch) |
|---|---|---|---|---|
| [01](01-loop-values-after-suspending-loop.md) | values modified in a loop that awaits read back wrong; `for` over `range(a, b)` hangs | [loop_values.mojo](repros/loop_values.mojo) | 5000 instead of 5005; hang | 5005, 50, 36 (patch 0005) |
| [02](02-destructor-runs-twice-in-loop.md) | value destroyed twice; a variant hangs the compiler | [destroyed_twice.mojo](repros/destroyed_twice.mojo), [lifetime_hang.mojo](repros/lifetime_hang.mojo) | 8 drops for 4 copies; build never finishes | 5 drops; builds in 1 s (patch 0013) |
| [03](03-awaited-child-frame-leak.md) | each await of a non-inlined suspending child leaks its frame | [frame_leak.mojo](repros/frame_leak.mojo) | 80 bytes per await | no growth (patch 0004) |
| [04](04-optional-before-first-await-crashes.md) | an `Optional` (or bounds-checked `List` indexing) before the first `__await` crashes the compiler | [optional_before_await.mojo](repros/optional_before_await.mojo) | build fails (message varies) | builds, prints 3 |
| [05](05-stack-temporary-read-after-resume.md) | a resumed coroutine reads a stack temporary of an earlier resume (List bounds checks) | [list_index_stale_stack.mojo](repros/list_index_stale_stack.mojo) | correct output; ASAN stack-use-after-return | ASAN clean (patch 0017) |
| [06](06-float-written-reads-back-as-another-double.md) | (standard library) some doubles from 1e15 to 1e39 are written with a neighbour's digits, and read back as it; some ties take the odd last digit | [float_repr.mojo](repros/float_repr.mojo) | 4 lines `round-trips: False`, 2 with another last digit | every line unchanged (patch 0026) |
| [07](07-listdir-reads-past-readdir-buffer.md) | (standard library) `os.listdir` copies a whole `struct dirent` out of each record, past the end of readdir's buffer | [listdir_overread.mojo](repros/listdir_overread.mojo) | ASAN heap-buffer-overflow on macOS; "300 entries" without ASAN | not checked |
| [08](08-global-teardown-skips-the-destructor.md) | (standard library) `_Global`'s teardown frees its value without destroying it | [global_teardown.mojo](repros/global_teardown.mojo) | never prints "destroyed" | patch 28 (mojo-native-http) |
| [09](09-global-joined-name-allocates-per-lookup.md) | (standard library or compiler) a `_Global` named by joining a parameter allocates on every lookup | [global_joined_name.mojo](repros/global_joined_name.mojo) | 64 bytes a lookup | patch 29 (mojo-native-http) |
| [10](10-asan-while-len-pop.md) | (compiler, AddressSanitizer builds) `while len(list) > 0:` around `list.pop(i)` fails to build with `--sanitize address` | [asan_while_len_pop.mojo](repros/asan_while_len_pop.mojo) | builds without the sanitizer; with it, "operand #0 does not dominate this use" on linux-64 | builds, 4950 (patch 0035, this project's) |
| [11](11-loop-loses-what-runs-before-its-exit-test.md) | (compiler) a `while True:` that counts runs what comes before its exit test one time fewer; an iterator of one's own that stops on equality is cut short; the exit test inside another `if` fails the build; a step of zero crashes the compiler; the `else` clause of a `for` over a range never runs | [loop_exit_effect.mojo](repros/loop_exit_effect.mojo), [iterator_stops_on_equal.mojo](repros/iterator_stops_on_equal.mojo), [loop_nested_exit_test.mojo](repros/loop_nested_exit_test.mojo), [loop_step_zero.mojo](repros/loop_step_zero.mojo), [for_else_over_range.mojo](repros/for_else_over_range.mojo) | "sends: 4" for 5; 0 passes for 10; "'sccp' can only be run on operations with all single block regions"; a segmentation fault; the `else` clause never runs | sends: 5; 10; builds, 10; builds, 0; the clause runs (patch 0035) |
| [12](12-optimizer-drops-code-after-an-exit-it-knows.md) | (compiler) an `if` that leaves under a condition the optimizer knows makes it drop live code: an `if`/`elif` in a loop, an `except` block or a `comptime if` gives one pass's answer for every input; a variable set before such a `return` fails the build now and then; an inlined counted loop that makes no pass gives the value of the passes it did not make | [exit_under_known_condition.mojo](repros/exit_under_known_condition.mojo), [set_before_known_return.mojo](repros/set_before_known_return.mojo), [loop_makes_no_pass.mojo](repros/loop_makes_no_pass.mojo) | 1 for 0 and for 2, the loop left though nothing was raised; 12 of 18 builds fail, each differently; 1 for 0 | 0 and 2, not left; builds every time; 0 (patches 0041, 0042, 0044, this project's) |

[Comments for existing issues](comments-on-existing-issues.md): #7368 (same
bug as probe p08, with patch 0002), #7257 (smaller variant), #7361 (the
non-raising variant, with patch 0012), #6527 (the same store error at `-O3`),
#7249 (probably report 04), #7241 (`tail` calls passing caller allocas,
reached here through a `var` argument with no unsafe code; repro
[var_arg_tail_call.mojo](repros/var_arg_tail_call.mojo)).

The repros use only the standard library (01 and 03 run on the stdlib AsyncRT
via `_run`/`create_task`); they are not part of any test lane, and
`lifetime_hang.mojo` deliberately never finishes compiling on 1.2.0. Before
posting, replace `<this repo>` and `<mojo-native-http repo URL>` with public links.
