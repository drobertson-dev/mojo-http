# Bug reports for upstream Mojo

Faults this project found in Mojo 1.2.0, each written up in the format of
Modular's bug template with a small reproduction that uses only the standard
library. Each is repaired by a patch in this project's toolchain
([toolchain/patches/mojo-1.2](../../toolchain/patches/mojo-1.2); what each
patch does is in [the toolchain's notes](../../toolchain/NOTES.md)).

Every reproduction was run on 14 and 15 December 2026, on Linux x86-64, with
Mojo 1.2.0, the release candidate 1.3.0rc1 and the nightly
1.4.0.dev2026121417. A fault that either of the last two fixes is listed
under [Fixed upstream](#fixed-upstream). Each report has a status line at its
head.

## Still present in 1.3.0rc1 and the nightly

### Compiler

| Report | Fault | Patch |
|---|---|---|
| [12](12-optimizer-drops-code-after-an-exit-it-knows.md) | An inlined counted loop that makes no pass gives the value of a pass it did not make (cases B and C of [loop_makes_no_pass.mojo](repros/loop_makes_no_pass.mojo); the rest of the report is fixed) | 0044 |
| [15](15-comptime-for-jump-from-an-inner-loops-else-does-nothing.md) | A `break` or `continue` of an outer `comptime for`, in the `else` clause of an inner `comptime for`, does nothing | 0068 |
| [16](16-comptime-if-arm-ending-in-a-jump-crashes-the-compiler.md) | A `comptime if` arm that ends in `continue`, inside a run-time `if` in a `comptime for`, crashes the compiler | 0068 |
| [17](17-finally-that-always-jumps-inside-another-try-is-refused.md) | A `try` whose `finally` always jumps, inside another `try`, is refused | 0074 |
| [18](18-conditional-expression-of-two-string-literals-crashes-the-compiler.md) | A conditional expression of two string literals, for a `StringSpan`, crashes the compiler | 0032 |
| [19](19-loop-that-cannot-end-is-removed.md) | A loop that can never end is removed at `-O1` and above, and the program goes on past it | 0040 |
| [20](20-try-after-a-loop-that-always-returns-crashes-the-compiler.md) | A `try` after a loop that every pass leaves by returning crashes the compiler at `-O1` and above | 0053 |
| [21](21-comptime-for-continue-in-a-run-time-loops-else.md) | A `continue` of a `comptime for`, in the `else` clause of a run-time loop of its body, does nothing at `-O0` and is refused above | 0061 |

### Standard library and runtime

| Report | Fault | Patch |
|---|---|---|
| [07](07-listdir-reads-past-readdir-buffer.md) | `os.listdir` copies a whole `struct dirent` out of each record, past the end of readdir's buffer | 0055 |
| [08](08-global-teardown-skips-the-destructor.md) | `_Global`'s teardown frees its value without destroying it (the same fault as issue #7109) | 0028 |
| [09](09-global-joined-name-allocates-per-lookup.md) | A `_Global` named by joining a parameter allocates on every lookup | 0029 |
| [14](14-splitroot-aborts-on-a-path-that-begins-with-a-non-ascii-character.md) | `os.path.splitroot` ends the process on a path that begins with a character longer than one byte | 0064 |
| [22](22-indexed-global-is-gone-while-its-finalizer-runs.md) | An indexed `_Global` is taken out of its table before its finalizer is called | 0030 |
| [23](23-atof-reads-past-a-one-character-text.md) | `atof` reads one byte past a text that is only a sign, white space or one letter | 0054 |
| [29](29-memcmp-of-four-byte-elements-orders-by-the-last-differing-byte.md) | `unsafe_memcmp` of four-byte elements orders by the last differing byte of a word (a case the fix for the closed issue #6859 did not cover) | 0033 |

### Async

Mojo's async is being rebuilt, so these are for reference.

| Report | Fault | Patch |
|---|---|---|
| [03](03-awaited-child-frame-leak.md) | Each await of a child that is not inlined leaks its frame | 0004 |
| [Comment on #7361](comments-on-existing-issues.md#modularmodular7361-crash-when-a-raising-coroutine-awaits-one-that-can-raise-or-return-before-its-first-suspend) | A child that can return before its first suspension does not build | 0012 |
| [24](24-owned-argument-of-an-awaited-coroutine-does-not-build.md) | An owned `String` or `List` argument of an awaited coroutine does not build | 0014 |
| [25](25-coroutine-awaited-and-called-does-not-build.md) | A coroutine with two suspensions that is awaited in one place and called in another does not build | 0049 |
| [26](26-child-coroutine-with-a-try-or-match-crashes-the-compiler.md) | A child coroutine with a `try` or a `match` around its awaits crashes the compiler | 0050, 0060 |
| [27](27-child-whose-first-await-is-under-an-if-never-finishes.md) | A child coroutine whose first suspension is under an `if` never finishes | 0050 |
| [28](28-suspension-that-branches-in-a-coroutine-awaited-and-called.md) | An awaitable whose suspension holds an `if`, in a coroutine that is awaited and also called, crashes the compiler | 0062 |

## Fixed upstream

| Report | Fault | Fixed in |
|---|---|---|
| [01](01-loop-values-after-suspending-loop.md) | Values changed in a loop that awaits read back wrong | 1.3.0rc1 |
| [02](02-destructor-runs-twice-in-loop.md) | A value reassigned in a `while` loop is destroyed twice | 1.3.0rc1 (issue #7759; reverted on main, so the nightly still shows it) |
| [04](04-optional-before-first-await-crashes.md) | An `Optional` before the first `__await` crashes the compiler | 1.3.0rc1 and the nightly |
| [05](05-stack-temporary-read-after-resume.md) | A resumed coroutine reads a stack temporary of an earlier resume | 1.3.0rc1 and the nightly |
| [06](06-float-written-reads-back-as-another-double.md) | Some doubles are written with a neighbour's digits | 1.3.0rc1 and the nightly |
| [10](10-asan-while-len-pop.md) | `while len(list) > 0:` around `list.pop(i)` does not build with AddressSanitizer | 1.3.0rc1 and the nightly |
| [11](11-loop-loses-what-runs-before-its-exit-test.md) | A loop raised to a counted loop loses what runs before its exit test | 1.3.0rc1 and the nightly |
| [12](12-optimizer-drops-code-after-an-exit-it-knows.md) | The rest of report 12 | 1.3.0rc1 and the nightly |
| [13](13-loop-with-field-store-never-finishes-compiling.md) | A loop with a field store never finishes compiling | the nightly (main, 12 December) |

## Running a reproduction

With Modular's 1.2.0, which shows the fault, and with this project's
toolchain, which does not:

```sh
pixi run -e stock sh -c '$CONDA_PREFIX/bin/mojo run docs/upstream-reports/repros/loop_that_cannot_end.mojo'
pixi run mojo run docs/upstream-reports/repros/loop_that_cannot_end.mojo
```

Each report gives its own command and the output to expect. The
reproductions are not part of any test lane. `loop_that_cannot_end.mojo` is
meant never to end; `lifetime_hang.mojo` and `loop_field_store_hang.mojo`
never finish compiling on 1.2.0. Reports 01 and 03 use `_asyncrt._run`,
which the nightly no longer has; reports 24 to 28 drive their coroutines by
hand through `std.builtin._coroutine`.

[Comments for existing issues](comments-on-existing-issues.md) adds
reproductions and patches to issues already on Modular's tracker.
[INDEX.md](INDEX.md) is an older index of the toolchain's first 47 patches,
as of 2026-11-22.
