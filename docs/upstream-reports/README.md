# Faults found in Mojo, written up for Modular

mojo-http is built with Mojo's own source plus a series of patches
([toolchain/](../../toolchain/README.md)). This directory says what each
patch is for, in a form Modular can use: one directory a fault, with

- `README.md`, the report, in the form of Modular's bug template;
- a reproduction that imports only the standard library and says what the
  right answer is;
- the patch this project builds with, where there is one. It applies to
  the `mojo/v1.3.0` source and carries its tests.

The reports are sorted by what Modular's latest nightly does with each
reproduction, since that is what decides whether a report is still of use:

1. **Present on the nightly, not on Modular's tracker.** The ones that
   matter.
2. **Present on the nightly, on Modular's tracker.** Somebody has reported
   them; the reproduction and the patch here may still help.
3. **Ours by design.** What this project changed to build the way it is
   built, the async lowering above all. Mojo's async is being rebuilt and
   Modular may go another way: these are for reference.
4. **Fixed on the nightly.** Kept for reference, and because the toolchain
   still carries a patch for the release it is built on.

A report keeps its number and its directory when it moves from one group
to another, so a link to one stays good.

## Where these came from

Most were met while writing the server: a program that gave a wrong answer
or would not build, cut down until only the standard library was left.
Reports 33 to 42, and the second half of the page on issue #7241, came out
of a security audit of this project, which Anthropic's Claude Mythos model
ran in an isolated environment under Anthropic's Cyber Verification Program
from 28 November to 1 December 2026. Nearly everything it found was in this
project's own code; these are what it found in Mojo's compiler and standard
library (report 34 turned up in this project's own testing). Modular was
told of them before they were put here, and they are given as the audit
reported them.

<!-- index:begin -->
Checked with Modular's release 1.3.0 on 19 December 2026 and its nightly 1.4.0.dev2026122109 on 21 December 2026, on Linux x86-64.

## Present on the nightly, not on Modular's tracker

Each has a reproduction that uses only the standard library, and the patch this project builds with.

| Report | Fault | Release | Nightly | Patch |
|---|---|---|---|---|
| | **Compiler** | | | |
| [12](12-optimizer-drops-code-after-an-exit-it-knows/README.md) | An inlined counted loop that makes no pass gives the value of a pass it did not make | present in part | present in part | 0044 |
| [15](15-comptime-for-jump-from-an-inner-loops-else-does-nothing/README.md) | A `break` or `continue` of an outer `comptime for`, in the `else` clause of an inner `comptime for`, does nothing | present | present | 0068 |
| [16](16-comptime-if-arm-ending-in-a-jump-crashes-the-compiler/README.md) | A `comptime if` arm that ends in `continue`, inside a run-time `if` in a `comptime for`, crashes the compiler | present | present | 0068 |
| [17](17-finally-that-always-jumps-inside-another-try-is-refused/README.md) | A `try` whose `finally` always jumps, inside another `try`, is refused | present | present | 0074 |
| [18](18-conditional-expression-of-two-string-literals-crashes-the-compiler/README.md) | A conditional expression of two string literals, for a `StringSpan`, crashes the compiler | present | present | 0032 |
| [19](19-loop-that-cannot-end-is-removed/README.md) | A loop that can never end is removed at `-O1` and above, and the program goes on past it | present | present | 0040 |
| [20](20-try-after-a-loop-that-always-returns-crashes-the-compiler/README.md) | A `try` after a loop that every pass leaves by returning crashes the compiler at `-O1` and above | present | present | 0053 |
| [21](21-comptime-for-continue-in-a-run-time-loops-else/README.md) | A `continue` of a `comptime for`, in the `else` clause of a run-time loop of its body, does nothing at `-O0` and is refused above | present | present | 0061 |
| [30](30-loop-else-takes-the-outer-loops-variable-and-reads-back-wrong/README.md) | A variable set in a loop's `else` clause from the loop around it reads back wrong after the loops (found on 1.3.0; 1.2.0 has it too) | present | present | 0079 |
| [32](32-loop-unrolled-by-a-factor-repeats-passes-when-its-test-includes-the-bound/README.md) | A counted loop unrolled by a factor repeats passes when its test includes the bound (reached from IR) | present (by reading) | present (by reading) | 0035 |
| [33](33-break-in-a-loops-else-destroys-a-value-before-its-last-use/README.md) | A `break` in a loop's `else` clause destroys a value before its last use | present | present | 0056 |
| [34](34-loop-with-no-way-out-destroys-replaced-values-twice/README.md) | A loop with no way out that stores a field destroys the replaced values twice (on 1.3.0: never) | present | present | 0069 |
| | **Standard library and runtime** | | | |
| [07](07-listdir-reads-past-readdir-buffer/README.md) | `os.listdir` copies a whole `struct dirent` out of each record, past the end of readdir's buffer | present (by reading) | present (by reading) | 0055 |
| [09](09-global-joined-name-allocates-per-lookup/README.md) | A `_Global` named by joining a parameter allocates on every lookup | present | present | 0029 |
| [14](14-splitroot-aborts-on-a-path-that-begins-with-a-non-ascii-character/README.md) | `os.path.splitroot` ends the process on a path that begins with a character longer than one byte | present | present | 0064 |
| [22](22-indexed-global-is-gone-while-its-finalizer-runs/README.md) | An indexed `_Global` is taken out of its table before its finalizer is called | present | present | 0030 |
| [29](29-memcmp-of-four-byte-elements-orders-by-the-last-differing-byte/README.md) | `unsafe_memcmp` of four-byte elements orders by the last differing byte of a word (a case the fix for the closed issue #6859 did not cover) | present | present | 0033 |
| [36](36-swap-elements-and-copy-from-take-any-index-or-length/README.md) | `swap_elements` and `copy_from` take an index or a length out of range in a default build | present | present | 0058 |
| [37](37-list-extend-by-a-vector-takes-any-count/README.md) | `List.extend(vector, count=)` takes any count | present | present | 0071 |
| [38](38-string-repeat-with-a-product-that-wraps/README.md) | `String * n` with a product that wraps writes past an inline string | present | present | 0072 |

## Present on the nightly, on Modular's tracker

Somebody has reported these. The reproduction and the patch here may still be of use.

| Report | Fault | Issue | Release | Nightly | Patch |
|---|---|---|---|---|---|
| [02](02-destructor-runs-twice-in-loop/README.md) | A value reassigned in a `while` loop is destroyed twice | [#7759](https://github.com/modular/modular/issues/7759), closed | fixed | present | none now |
| [08](08-global-teardown-skips-the-destructor/README.md) | `_Global`'s teardown frees its value without destroying it (the same fault as issue #7109) | [#7109](https://github.com/modular/modular/issues/7109), open | present | present | 0028 |
| [23](23-atof-reads-past-a-one-character-text/README.md) | `atof` reads one byte past a text that is only a sign, white space or one letter | [#8056](https://github.com/modular/modular/issues/8056), open | present | present | 0054 |
| [35](35-list-capacity-overflow-and-chr-of-a-negative-number/README.md) | `List` capacity overflow (`reserve`, `List(capacity=)`, `unsafe_alloc`), and `chr` of a negative number | [#7860](https://github.com/modular/modular/issues/7860), open | present | present | 0059, 0073 |
| [issue-7241](issue-7241-stack-pointer-passed-in-a-tail-call/README.md) | A pointer to a caller's stack slot is passed in a call marked `tail` | [#7241](https://github.com/modular/modular/issues/7241), open | present | present in part | 0020 |

## Ours by design

What this project changed to build the way it is built. Mojo's async is being rebuilt, and Modular may take any of these another way or not at all: they are here for reference, not as requests.

| Report | What the release does | Issue | Release | Nightly | Patch |
|---|---|---|---|---|---|
| [03](03-awaited-child-frame-leak/README.md) | Each await of a child that is not inlined leaks its frame | none | present | its program does not build there | 0004 |
| [24](24-owned-argument-of-an-awaited-coroutine-does-not-build/README.md) | An owned `String` or `List` argument of an awaited coroutine does not build | none | present | its program does not build there | 0014 |
| [25](25-coroutine-awaited-and-called-does-not-build/README.md) | A coroutine with two suspensions that is awaited in one place and called in another does not build | none | present | its program does not build there | 0049 |
| [26](26-child-coroutine-with-a-try-or-match-crashes-the-compiler/README.md) | A child coroutine with a `try` or a `match` around its awaits crashes the compiler | none | present | its program does not build there | 0050, 0060 |
| [27](27-child-whose-first-await-is-under-an-if-never-finishes/README.md) | A child coroutine whose first suspension is under an `if` never finishes | none | present | its program does not build there | 0050 |
| [28](28-suspension-that-branches-in-a-coroutine-awaited-and-called/README.md) | An awaitable whose suspension holds an `if`, in a coroutine that is awaited and also called, crashes the compiler | none | present | its program does not build there | 0062 |
| [31](31-coroutine-that-suspends-in-a-loop-and-again-after-it-goes-back-into-the-loop/README.md) | A child coroutine that suspends in a loop and once more after it goes back into the loop (found on 1.3.0; 1.2.0 has it too at `-O3`) | none | present | its program does not build there | 0002 |
| [39](39-default-hasher-has-one-fixed-key/README.md) | The default hasher has one fixed key: chosen `Dict` keys cost quadratic time | none | present | present | 0075 |
| [40](40-tempfile-names-repeat-in-every-process/README.md) | `std.tempfile` names repeat in every process, and `gettempdir` probes through a link | [#6849](https://github.com/modular/modular/issues/6849), open | present | present | 0057 |
| [41](41-named-temporary-file-opens-a-given-name-through-a-link/README.md) | `NamedTemporaryFile(name=...)` opens the name through a link | none | present | present | 0070 |
| [42](42-temporary-directory-cleanup-walks-the-tree-by-name/README.md) | `TemporaryDirectory` cleanup walks the tree by name | [#7778](https://github.com/modular/modular/issues/7778), closed | present (by reading) | present (by reading) | 0070 |
| [comment](comments-on-existing-issues.md) | A child coroutine that can return before its first suspension does not build | [#7361](https://github.com/modular/modular/issues/7361), open | present | present | 0012 |

Changes with no report, because nothing in Mojo is at fault:

| Patch | What it adds |
|---|---|
| 0019 | Calling an async function through a function value (Modular's compiler says "TODO: indirect calls to async functions not yet supported") |
| 0052 | The tail transfer of an ordinary await, which such calls need |
| 0024 | Python bindings that work under a free-threaded CPython |
| 0077 | The `--align-functions` build option |
| 0078 | `async` and `await` written plainly, without the experimental warning |
| 0080 | Keep constant aggregates and temporaries used only on exit out of coroutine frames |
| 0081 | Pass large aggregate arguments in memory to avoid copying a whole record across a call |
| 0082 | Use LLVM memcpy for host copies so fixed sizes can be inlined and variable sizes can use the platform implementation |
| linux-0001 | Linux: an external sanitizer runtime is linked first |

## Fixed on the nightly

Kept for reference. A patch named here is still in the toolchain because the release it is built on has the fault.

| Report | Fault | Release | Nightly | Patch |
|---|---|---|---|---|
| [01](01-loop-values-after-suspending-loop/README.md) | Values changed in a loop that awaits read back wrong | fixed | its program does not build there | none now |
| [04](04-optional-before-first-await-crashes/README.md) | An `Optional` before the first `__await` crashes the compiler | fixed | its program does not build there | none now |
| [05](05-stack-temporary-read-after-resume/README.md) | A resumed coroutine reads a stack temporary of an earlier resume | fixed | its program does not build there | none now |
| [06](06-float-written-reads-back-as-another-double/README.md) | Some doubles are written with a neighbour's digits | fixed | fixed | none now |
| [10](10-asan-while-len-pop/README.md) | `while len(list) > 0:` around `list.pop(i)` does not build with AddressSanitizer | fixed | fixed | none now |
| [11](11-loop-loses-what-runs-before-its-exit-test/README.md) | A loop raised to a counted loop loses what runs before its exit test | fixed | fixed | none now |
| [13](13-loop-with-field-store-never-finishes-compiling/README.md) | A loop with a field store never finishes compiling | present | fixed | 0063, 0067 |
| [comment](comments-on-existing-issues.md) | `--no-optimization` crashes on a `for` with an `await` (our program, `probes/crashers/c05`, builds and is right on both) (issue #6527, open) | fixed | fixed | none now |
| [comment](comments-on-existing-issues.md) | `enqueue_copy` directly inside an `async def` crashes the compiler (the form our comment adds, an `Optional` before the first await, is report 04 and is fixed) (issue #7249, open) | fixed | fixed | none now |
| [comment](comments-on-existing-issues.md) | An awaited coroutine that suspends twice resumes at its first suspension for ever (issue #7368, closed) | fixed | fixed | none now |
| [comment](comments-on-existing-issues.md) | A raising coroutine that awaits a small raising coroutine crashes the compiler (issue #7257, closed) | not run | not run | none now |
| | At `-O0` an initializer that fills a field from a nested loop frees a pointer that was never allocated (new in 1.3.0) | present | fixed | 0022 |
| | The same fault's other half: where the storage of an initializer's fields starts | present | fixed | 0023 |

## Patches with no report

Repairs that no Mojo program shows on Modular's builds, or that are reached only through another patch here ([the toolchain's notes](../../toolchain/NOTES.md) describe each).

| Patch | What it repairs |
|---|---|
| 0016 | Loads and stores of zero bytes are not emitted |
| 0025 | The owned inputs of an awaited call are captured before the await is folded into a direct call |
| 0038 | A counted loop keeps the passes that an early exit can leave: its trip count, its canonicalizer and the unroller |
| 0039 | mem2reg in a loop that leaves early |
| 0043 | A counted loop's own test decides which of its branches is taken |
| 0045 | simplify-cf keeps the `try` that a raise goes to |
| 0051 | The async lowering erases unreached code before it splits a coroutine (raising async functions showed it; the nightly no longer has them) |
<!-- index:end -->

## Running the reproductions

Each report gives the command for its own program and the output to
expect. The commands are written to be run in the report's directory with
Modular's `mojo`. In this repository the plain `mojo` is the patched
compiler, which shows no fault; Modular's release is in an environment of
its own:

```sh
cd docs/upstream-reports/19-loop-that-cannot-end-is-removed
pixi run -e stock sh -c '$CONDA_PREFIX/bin/mojo build -O3 loop_that_cannot_end.mojo'
```

All of them at once:

```sh
pixi run upstream-reports                           # this project's compiler: every one must be right
pixi run -e stock upstream-reports-release          # Modular's release: which faults it shows
pixi update -e nightly mojo                         # move to the latest nightly, then
pixi run -e nightly upstream-reports-nightly        # which faults it still shows
```

The last two write what they saw to `status.json` and rewrite the tables
above and the status lines of every report ([check.py](check.py) says how
a reproduction is judged; each report's `report.toml` holds what its
program must print). A program that no longer builds on a nightly for a
reason of its own, a standard-library name that moved, is listed as such
and wants a look by hand.

Before each release of this project the nightly run is repeated: what the
nightly has fixed moves to the last group, and its patch goes when the
toolchain moves to a release that has the fix.

[Comments for existing issues](comments-on-existing-issues.md) holds what
our programs add to issues that other people opened.
