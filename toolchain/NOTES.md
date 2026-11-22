# Notes on the patches and their checks

What each patch repairs and why each check exists. Patches 1 to 34 and the
notes on them are the lab's (mojo-native-http, where they were written;
[the README](README.md) says what moved and how); the loop passes, patches
35 to 46, are this project's. Paths are this repository's. Where a note
points at the lab's own records (`docs/provenance/` and `bench/reference/`
there), those stayed in the lab.

The changes repair raising-await representation, hot-resume state, child-frame
ownership, result spills, owned inputs and captures, projected stack lifetimes,
pointer aliases, indirect async calls, unsafe tail annotations and partial
aggregate/initializer storage lifetimes. They include Mojo standard-library
changes as well as C++ compiler changes.

Patch 24 also repairs Python module definitions, wrapped Mojo values and type
lookup when the dynamically loaded CPython uses a free-threaded object layout.
Native applications still have no Python dependency. The optional
[ASGI adapter](../docs/ASGI.md) of the lab used the repaired boundary. See [Python ABI tests](PYTHON-ABI.md)
for the separate interpreter matrix and its thread-safety limits.

Patch 25 delays the await-to-hot-call fold until owned memory inputs have been
captured at coroutine creation. This prevents moving their loads beyond the
caller storage lifetime. The capture-order IR checks fail on patch 24 and pass
with the repair; standalone HTTP/HTTPS requests cover the default-argument path.


Patch 26 repairs the standard-library Dragonbox conversion: midpoint exclusion
for odd binary significands, nearest-even decimal ties (including shorter
power-of-two intervals), and the correct carrier/cache for Float32 parity.
It changes Mojo source, not C++ lowering. The formatter retains its existing
CPU algorithm and writer interface; there is no new runtime dependency.
The basis is the existing [Dragonbox reference](https://github.com/jk-jeon/dragonbox/blob/1.1.3/include/dragonbox/dragonbox.h).
Direct String/writer/representation checks compare Float64 with CPython repr
and Float32 with independently rounded decimal candidates. Exponent boundaries,
signed zero, subnormals, extreme finite values and non-finite output are covered.
The stdlib suite and the differential probe run during setup, at O0, O3 and
with AddressSanitizer.
A larger repeatable sample against the selected toolchain is available with:

```sh
pixi run python3 toolchain/checks/float-format-regressions.py float-check --iterations 1000000 --lanes O3
```

Use a fresh result label. The runner retains source/build identities, its seed,
raw output and reference comparisons under `build/toolchain/results/`.

Patch 27 resolves associated field types through their conformance witnesses
throughout lifetime analysis. Field layout, access-path tracking, partial-value
destruction and generated field references now agree on the concrete type.
`Holder[T].value: T.Out` therefore works directly without an extra defaulted
type parameter. Regression cases cover nested owned values, field replacement,
moves, raising partial initialization, exact destructor counts, and rejection
of uninitialized or moved fields at O0, O3 and under AddressSanitizer.

Patch 28 destroys the initialized value in `_Global` before releasing its
allocation. This covers both process teardown and losing initializers during
concurrent publication; raw allocation release skipped nested owners and
user deinitializers. Stored values must be `Deinitable`. Direct callback and
process-exit regressions check exact destruction at O0, O3 and under ASAN.

Patch 29 gives computed `_Global` names static storage at the stdlib lookup
boundary. Long concatenated names previously allocated on every lookup without
releasing the materialization. Identity, long-name, Unicode and empty-suffix
regressions run at O0, O3 and under ASAN, including LeakSanitizer on Linux.
Application cache keys keep their existing identities.

Patch 30 keeps indexed globals discoverable while their finalizers run.
Recursive finalization is guarded; globals without a destructor still clear.
This preserves the interpreter identity during CPython shutdown instead of
creating a second interpreter from a finalizer callback. C++ unit regressions
and O0/O3/ASAN Mojo process-exit checks cover the lifetime rule.

Patch 31 uses string-literal comparisons for target-OS predicates. This removes
an allocating String path from C-char type declarations and prevents a recursive
`CStringSpan.__init__` declaration when precompiling generic byte-span helpers.
A precompiled span package and target/ABI checks run at O0, O3 and under ASAN.

Patch 32 infers concrete origins and constructor types for contextual conditional
expressions, including nested string literals. Incompatible parameterized types
remain errors. The reproducer arose in the H2 retained-storage tests; positive
O0/O3/ASAN checks and a negative type mismatch accompany the compiler repair.
No application workaround or installed compiler edit is required. The lab's
acceptance record (`docs/provenance/compiler32-acceptance.json` there) retains
both hosts' regression and application results.

Patch 33 makes typed `unsafe_memcmp` compare the first differing byte in memory.
The old four-byte shortcut could reverse the result on little-endian hosts.
The upstream test covers mismatches in each SIMD lane and the trailing bytes.
The compiler check also compares multi-element UInt64 buffers at O0 and O3.

Patch 34 keeps the alignment of masked loads, stores, gathers and scatters
visible to LLVM lowering at O0. The stdlib passes the alignment as an individual
intrinsic operand. The memory and intrinsic suites exercise masks, passthrough
lanes and indexed addresses.

Patch 35 keeps a loop's behaviour when the loop is raised to a counted
for-loop. The pass moved the exit path after the loop without looking inside
its nested branches, so a value of the loop used there was left behind: with
the address sanitizer on, `while len(xs) > 0: xs.pop(0)` did not build. It
dropped what a loop runs before its exit test on the pass that leaves,
without a diagnostic: `while True: send(); if n > 3: break; n += 1` sent four
times, not five. It took any iterator that stops when its counter equals its
end for a range, rewriting the test as "not below the end": an iterator of
one's own with an end below zero, or a step that passes its end, was cut
short. And a loop with a constant step of zero crashed the compiler, which
divided by that step to count the loop's passes.

Each check the patch adds is a condition the rewrite always needed, not a
way round a case it could handle. A loop is raised only when it is a
counted loop in the form the for-loop has: the exit test is an operation of
the body with nothing that has an effect before it, its other branch only
yields, the step is the tested variable's own, and the body ends with the
loop's own continue. Where the loop is such a loop and the pass merely lost
track of something, the pass now keeps track: the for-loop returns what the
break carries in the break's order (twice if it carries a value twice), a
value the break carries from outside the loop is the loop's result as it
is, and a value the exit test yields to the body is forwarded. The
range-for rewrite applies to what is a range: a step of one, an end known
not to be negative (a range's is `max(end, 0)`), a raise for its own
`lit.try`, and nothing else with an effect in what it erases. The trip
count reads which way the loop's test points: no pass when the first test
fails, unknown when the variable stands still or moves away from its bound.
And a loop unrolled by a factor stops before the value its tail starts at:
one that ran up to and including its bound used to make one unrolled pass
too many (an upstream test had that count written into it).

One limit of the pass was left as upstream designed it: a loop whose exit
path reads the loop's own values was not raised (the existing check now
looks inside nested branches too, which is what the sanitizer build tripped
over). Patch 36 lifts it.

The upstream test files gain a case for each (raise-for-loops and
loop-unrolling), and a probe runs at O0, O3 and under ASAN. All of these
defects are present in stock Mojo 1.2.0.

Patch 36 raises a loop whatever its exit path holds. The exit path is what
a loop does between its exit test and its break; raising the loop moves it
after the for-loop. Upstream raised the loop only when nothing there read a
value of the loop, and patch 35 kept that limit. Now the for-loop returns
the last value of each loop argument the exit path reads, and a value the
loop computes before its exit test is computed again at the head of the
exit path, from those last values: the operation has no effect (the loop
is not raised otherwise), the loop did it on the pass that left, and the
for-loop does not. The loop's results are the break's operands, read that
way, so a break may carry a value the exit path computes. The exit path
may hold a `lit.try`, as the code after any loop may. And the branch of the
exit test that goes on may hold operations: they join the for-loop's body
where the test stood.

The range-for rewrite carries the whole exit path too: the operations
before the raise, then those of the except region, then the break. The
except region is where the front end puts the `else` clause of a `for`.
Stock Mojo 1.2.0 erases it with the `lit.try`, so `for i in range(n): ...
else: log.append(n)` never appends, without a diagnostic; patch 35 left
such a loop as it was; patch 36 raises it, with the clause after the
for-loop. What the except region is given is what the raise carried, and a
value the body computes before the `lit.try` (or the try block before its
guard) is computed again for the exit path, as above. The rewrite now finds
the idiom's raise exactly: the one raise to this `lit.try`, at the end of
the `then` branch of a guard that is an operation of the try block. A raise
to a `lit.try` around the loop among the operations before it no longer
hides it, a second raise to this one (anywhere in the `lit.try`, its except
region included) is another way to the except region and not the idiom, and
a `lit.try` that still has a finally region is left alone (the rewrite
would have erased the region).

What still stops a loop from being raised is what the for-loop cannot
express, not what the pass cannot carry: an effect before the exit test (a
for-loop tests first), an exit test under another operation, an exit test
whose other branch leaves the loop body, a step that is not the tested
variable's own.

Patch 37 reads a loop's bounds from a `<=` or `>=` exit test as well. The
for-loop always had the four tests (below, not above, above, not below), and
the passes after this one handle all four, but the pass that raises a loop
took only `<` and `>`: `while i <= n:`, `while i >= 0:` and `if i >= n:
break` stayed plain loops, compiled correctly and never counted. Now each
test gives its own for-loop test, with the bound on either side and the
break in either branch. An unsigned counter and an "until equal" test are
still left alone: the for-loop's tests are of signed values, and a counter
that starts past its bound or steps over it never equals it.
`toolchain/checks/loop-pass-counts.py` writes every such loop with
constant bounds (1,536 of them), has them raised and fully unrolled, and
counts the passes; `toolchain/probes/loop-bounds.mojo` runs the same
tests from Mojo against the closed form.

Patch 38 keeps a counted loop's early exit, and it repairs a regression
that patch 35 brought. A for-loop's body normally ends by yielding to the
loop, but it need not: when a `return` in the body stands under an `if`
whose condition turns out to be a constant, canonicalization folds the
`if` and the body ends with the `return`. Such a loop makes one pass at
most. Three places took the yield for granted. The canonicalizer that
removes a loop without effect looked at every operation of the body but
its last, and erased the loop with its `return`. Unrolling read a yield
that was not there (a crash), and so did the lowering of for-loops (an
assertion; upstream's main has since fixed that one the same way). Stock
Mojo 1.2.0 does not reach this from source, because there the constant is
known before the loop is raised and the loop is then not raised at all.
Patch 35 made it reachable: it gives a loop that leaves with a value from
outside it that value as its result, so the result of one loop can become
a known constant after a later loop has been raised. With patches 1 to 35
this program returned -1 at -O1 and above where it must return 5:

    var done = False
    while i < n: i += 1
    else: done = True
    while j < m:
        if done: return 5
        j += 1
    return -1

Patches 36 and 37 would have widened it (more loops raised). Now the
canonicalizer leaves a loop whose body does not end by yielding, unrolling
leaves it too (there are no passes to lay out), and the lowering keeps the
body's own terminator. The same patch stops `ForOp::getTripCount` from
counting a loop whose variable wraps before the loop ends: `i <=` the
largest value there is never fails, and the old count overflowed to
nothing, so unrolling erased a loop that only left by a `return` in its
body. The count is now worked out without overflow and is given only when
the value the variable has after the last pass is one it can hold.

These came from an independent review of patches 36 and 37, which compared
the loop before and after the passes on an interpreter of the IR over
generated loops. The generators and the interpreter are kept in
`toolchain/fuzz/loops/` (`drive.py LO HI WORKDIR [gen2,lege,realistic,...]`;
`KGEN_OPT` names the `kgen-opt` to test).

A second review, of patches 36 to 38 as validated, found that they still
left one pass wrong, and found older faults beside it. Patches 39 to 46
are what it led to. All but the first two are faults of Mojo 1.2.0 itself.

Patch 39 is the fourth pass that took a for-loop's yield for granted
(patch 38 has the other three). `mem-2-reg` turns a stack slot written in a
loop into a value the loop carries. For a for-loop whose body leaves on its
first pass it gave the loop a result and no starting value for it, so the
value the slot had before the loop was lost: the for-loop took another
value it carried as that result, or had none and the compiler stopped on an
assertion. With patches 1 to 38 a variable set in a counted loop that
returns on its first pass could have the wrong value after a loop that made
no pass, at `-O1` and above. Now a node that control can pass straight
over, as it does a for-loop that makes no pass, takes the value from before
it as its starting value, whether or not anything branches back to it.

Patch 40 erases a loop without effect only if the loop is sure to end. A
for-loop is lowered to a loop that tests its variable and steps it with
wrapping arithmetic, so it can be a loop that never ends: `i <= n` never
fails when `n` is the largest value, and a variable that steps by two can
step over its bound, wrap, and go round again. The canonicalizer erased
any for-loop whose body had no effect; with patch 37, `while i <= n:` had
become such a loop (stock Mojo 1.2.0 erases `while i < n: i += 2` the same
way, and the program then goes on where it should hang). A loop is sure to
end when it has a count, or when its test is strict and its step odd:
stepping by an odd amount the variable takes every value of its type before
it repeats one, and a strict test fails at the largest or the smallest.
`toolchain/checks/loop-removal-check.py` writes every 8-bit loop with a
constant step, and loops with constant bounds at the edges of 8 and 64
bits, and checks each one the canonicalizer erased against a closed form of
whether it ends; with unknown bounds the loops erased are exactly the ones
that end whatever the bounds are.

Patches 41, 42 and 44 are in SCCP, the pass that follows a function with
what it knows of its values, a few passes of each loop at a time.

Patch 41: where every branch of an `if` it can follow leaves (a `break`, a
`continue`), SCCP stops following the code after the `if`. It kept that
verdict when the `if` stood in a region of an operation it does not model:
a `lit.try`, an `if` with `elif` arms, a `match`, a `comptime if`. Such a
region may not run at all, and the code after the operation was taken for
dead when it is not. From Mojo source, with stock 1.2.0 at `-O1` and above:

    while k < 3:
        if a:
            if k == 0:      # known on the first pass followed
                r = 1
                break
        elif b:
            r = 2
        k += 1
    return r                # 1 for every a and b

The same with the inner `if` in an `except` block, in the `else` clause of
a `try`, or in a `try` block after a call that may raise. Now each region
of such an operation is followed from the operation's own start, and
control that leaves one of them says nothing about the others or about
what comes after.

Patch 42: a `return` or a raise did not count as leaving, only `break`,
`continue` and `unreachable` did. After an `if` whose only branch followed
returns, SCCP went on into the code after it, where the result of the `if`
has no value: a build with assertions stops there ("All operands should
have initialized lattice value"), and a build without them reads memory
that was never written, so the stock compiler fails on such programs now
and then, with a different message each time. The smallest one:

    var v = n
    var k = 0
    while k < 3:
        if k == 0:
            v += 1
            return 0
        k += 1
    return v

Now a terminator leaves when it does not go to the end of the operation its
region belongs to.

Patch 44: a for-loop tests before its first pass, and one that makes no
pass gives the values it was entered with. SCCP followed the body from the
first pass and took the loop's results from its yields alone. When the
passes it follows end by leaving (a `return` in an inlined function is a
`break` of the caller's scope), the results looked settled without the
values from before the loop. With stock 1.2.0 at `-O3` this gives 1 for
`n <= 0`, where no pass was made (written with `while i < n:`, at `-O1`
too):

    @always_inline
    def seen(n: Int) -> Int:
        var found = 0
        for i in range(n):
            found = 1
            if i == 2:
                return found
        return found

Patch 42 by itself would have widened this to functions that are not
inlined. Now the way past the loop is one of its ways out, and a loop whose
first test is known to fail is not followed at all.

Patch 43 makes the for-loop's own test decide where control goes from its
start and from its yield. Both asked the sign of the step, so a loop whose
variable steps away from its bound was taken to end after one pass (patch
35 corrected the same in the trip count); the start also read the last
operand for the variable's first value. Only loops over the builtin `index`
type reach this today.

Patch 45: `simplify-cf` removes a `lit.try` nothing raises to. It counted a
raise against the nearest `lit.try` around it, not the one the raise names,
so a raise from the try region of an inner `lit.try` to an outer one left
the outer one removable and the raise without a target (the verifier then
rejects the function).

Patch 46 corrects three `mojo-integration` test files that still expected
the `tail` marker patch 20 took off calls.

`toolchain/probes/known-exits.mojo` has the shapes of patches 39, 41, 42
and 44 as Mojo functions (stock 1.2.0 gets nine of its answers wrong at
`-O3`, when it builds it). The second review's generators are in
`toolchain/fuzz/loops/` beside the first's (`drive2.py LO HI WORKDIR
GENERATOR PIPELINES`: constant conditions, stack slots, scopes of inlined
calls, for-loops written directly with bounds at the edges, through
pipelines with mem-2-reg, sccp, sroa, cse and simplify-cf), and
`toolchain/fuzz/mojo/` generates whole Mojo programs to compare at
`-O0`, `-O1` and `-O3`. On Linux the validation also runs upstream's own
test suites against the build (`toolchain/checks/upstream-tests.py`:
the IR tests of every pass, the integration programs, the parser's and the
documentation generator's, 903 tests), which neither this lab nor its
earlier validation had run.

The pin is Mojo 1.2.0, upstream commit
`527d069ee11a41ac5320af1f9402db0a66b2b868`. This is a local variant, not a promise
to track future releases. Setup does not fall back to the stock compiler when
a repaired source shape fails.

## Acceptance

Rebuild acceptance checks async-lowering IR, ownership/origins, normal/ASAN
behavior, repeated owned lifetimes, original crash inputs, stack safety and
initializer lifetimes. The frozen build then runs this project's gates (its
tests on both seams, probes, crashers, the tests under ASAN) and the IR
checks of its servers. The deliberate invalid-memory control must fail in
its prescribed way; positive cases must pass.

`pixi run test-candidate` is the recurring gate on the selected compiler.
Parser and FileCheck acceptance also runs during setup. Historical handoff
numbers remain in some fixture/harness names for provenance. The files are
self-contained: the lab's checkout is not needed.

## Changes

Work in a separate compiler source checkout. Update the patch series, record
patch and reconstructed-source hashes in the source lock, then rebuild and
validate. Never patch installed Pixi compiler files. Keep compiler, runtime,
effective stdlib and diagnostic tools from the same build.

Manifests and logs are generated under the ignored `build/toolchain/`.
Their binary hashes identify that host's build.

## Borrowed async register arguments

The selected compiler still rejects a read-only `Optional[Int]` argument on an
async function with `read-only non-trivial register-passable arguments are not
yet supported`. An owned `var deadline: Optional[Int]` is supported and is the
spool close operation's contract: the suspended operation owns its optional
wait deadline. The dependency-cleanup tests exercise that owned input; they do
not establish support for the borrowed form. This compiler limitation remains
outside the repaired shapes listed above.

The same diagnostic rejects `AsyncCleanup.cleanup(value: Optional[Int], ...)`.
A focused dependency-output reproducer is retained in the lab's cleanup
validation evidence (`docs/provenance/native-api-validation.json` there).
The explicit `ref value: Optional[Int]` form is supported and is the public
`AsyncCleanup` signature. Populated and empty optionals are exercised across
suspension in the lifecycle suite. The plain read-only form remains an
unsupported compiler shape, separate from those positive checks and the
semantic compile-time rejection cases.

## Full debug information with the package consumer

On Linux ARM64, the installed-library consumer currently fails to compile with
`-O3 -g2 --sanitize address`, reporting `concretized parameter expression in
attribute is null` while instantiating the spool owner's destructor. The same
consumer is tested with `-g1` in the AddressSanitizer lane. Full `-g2` support
for that composition remains unverified beyond the retained failing probe.
