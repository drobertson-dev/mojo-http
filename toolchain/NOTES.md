# Notes on the patches and their checks

What each patch repairs and why each check exists
([the README](README.md) has the recipe and the checks). Paths are this
repository's.

## On Mojo 1.3.0

The series moved from Mojo 1.2.0 to 1.3.0 on 18 December 2026. The notes
below this section were written on 1.2.0 and describe each patch as it was
made there; this section says what the move changed. A patch keeps its
number.

**How each patch was judged.** A patch was dropped when Modular's 1.3.0
does what the patch did: its reproductions (`probes/`, the top-level
`probes/`, the reports' programs) give the right answer on the release, or
the code it repaired is no longer there. A patch of several parts was
judged part by part. Then the fuzzers were run on the new series: the loop
fuzzers (`fuzz/loops/`, `fuzz/mojo/`) and the generators of coroutine
shapes. They put back two patches that the reproductions alone had
dropped (0002, and the unrolling part of 0035) and found the fault that
0079 repairs: a report's one program can pass where the fault is still
there.

**Dropped, 28.**

| Patches | Why |
|---|---|
| 0005, 0006, 0007, 0008, 0009, 0011, 0015, 0017, 0018, 0047, 0048, 0065, 0066 | 1.3.0 replaced what they repaired: which values a coroutine keeps in its frame is now worked out from liveness (`FrameAnalysis`, `FrameEvaluation`), an allocation without lifetime marks always goes to the frame, and a suspension carries its state's number. Their IR probes pass on it; three were rewritten for its one frame layout and for the lifetime marks it goes by (`lower-multiple-frame-results`, `shared-frame-argument-prefix`, `stack-escape-frame`) |
| 0001, 0013, 0021, 0026, 0027, 0031, 0034, 0041, 0042, 0076 | fixed in 1.3.0: the error flag's type where the standard library awaits a raising coroutine, three faults of the lifetime check, the float formatter's rounding, the target OS predicates, the alignment of masked loads and stores, two faults of SCCP, and the capacity of a `String` given its own buffer |
| 0036, 0037 | they widened what 1.2.0's `RaiseForLoops` raised; 1.3.0 rewrote the pass |
| 0003, 0010, 0046 | tests only: their tests are now in the patches they test (0002, 0020) or went with the patches above |

**Carried, 50.** Most apply to 1.3.0 with the changes its code asks for
and nothing else. The ones that changed in substance:

- **0002** is rewritten. 1.3.0 stores a coroutine's state before each
  suspension of its resume function but those the hot ramp can reach first,
  whose state the ramp has stored. The resume function can reach one of
  those again with another state's number in the frame (a suspension in a
  loop and one after it, when the loop may make no pass: both are first),
  and the coroutine resumed after the loop goes back into it. The patch
  stores the state before every suspension of the resume function
  ([report 31](../docs/upstream-reports/31-coroutine-that-suspends-in-a-loop-and-again-after-it-goes-back-into-the-loop/README.md)).
- **0035** keeps one part: a loop unrolled by a factor stops before the
  first value of the passes left over, also when the loop's own test
  includes its bound
  ([report 32](../docs/upstream-reports/32-loop-unrolled-by-a-factor-repeats-passes-when-its-test-includes-the-bound/README.md)).
  What it repaired in `RaiseForLoops` went with 1.2.0's pass.
- **0038** keeps its parts in the loop's trip count, its canonicalizer and
  the unroller; 1.3.0 has its part in `LowerLoops`.
- **0012, 0019, 0050, 0052, 0060** follow 1.3.0's frame interface and its
  function addresses (a function's address is a generator keyed by its
  symbol; the ramp of a function whose address is taken is found by that
  symbol).
- **0016** works where 1.3.0 lowers memory operations to LLVM (a pass of
  its own now).
- **0020** removes the front end's two tail marks; the tests that expected
  them are in the patch.
- **0057, 0070** give `FileHandle` a hidden initializer from a descriptor
  that is already open (1.3.0's `FileHandle` owns a `FileDescriptor` and
  had no way in for one made by `mkostemp` or `openat`).
- **0068** replaces 1.3.0's own handling of the code after a `comptime if`
  whose arm jumped.
- **0075** hashes through 1.3.0's `HasherBuilder`: the process's key is in
  the default hasher, and a table hashed while compiling is rekeyed when
  the program first uses it.
- **0077** reads its option where 1.3.0 keeps the target's options.

**New, 1.** **0079**: `RaiseForLoops`, as 1.3.0 rewrote it, takes what a
loop's `break` carries for arguments of that loop, by number. A value from
outside the loop (an argument of the loop around it, as a `while` loop's
`else` clause stores one) became some argument of the loop; two arguments
carried in another order came back in the loop's order; an exit test whose
`if` yields values to the rest of the pass was erased while they were in
use; and a counter stepped from another argument was taken for a counted
loop. The patch makes the counted loop give what the `break` carried
([report 30](../docs/upstream-reports/30-loop-else-takes-the-outer-loops-variable-and-reads-back-wrong/README.md)).
The loop fuzzer found it: of 120 generated programs, 20 gave different
answers at different levels on Modular's 1.3.0 and one crashed the
compiler; with the patch none does.

**Seen and not patched.** `sccp` run over a whole module (not the
compiler's own pipeline, which runs it function by function) stops at the
first function whose body leaves on every path, and folds nothing after
it. This project's tests of the pass that showed it are in a file of their
own (`sccp-for-loops.mlir`).

**What the library had to follow.** `String.find` returns an `Optional`;
`guard` and `union` are keywords; `Coroutine`'s parameter is `T`;
`StringSlice` is `StringSpan`, `Layout(count=)` is `Layout(length=)`,
`Int.MAX` is `Int.max`; a view of a `List` field takes the origin of its
span; `Dict` takes a hasher builder. One change is of behaviour:
`Pointer(unsafe_from_address=0)` ends the program in 1.3.0, so the five
places that made a pointer of address 0 beside a length of 0 no longer do.
A built program loads four libraries, not three (`libLLVMSupport.so` is
the fourth).

The changes repair raising-await representation, hot-resume state, child-frame
ownership, result spills, owned inputs and captures, projected stack lifetimes,
pointer aliases, indirect async calls, unsafe tail annotations and partial
aggregate/initializer storage lifetimes, the shapes of
coroutines whose children start in a hot ramp, suspension-point numbering,
and jumps out of a loop's `else` clause. They include Mojo standard-library
changes as well as C++ compiler changes.

Patch 24 also repairs Python module definitions, wrapped Mojo values and type
lookup when the dynamically loaded CPython uses a free-threaded object layout.
Native applications still have no Python dependency. See
[Python ABI tests](PYTHON-ABI.md) for the separate interpreter matrix and
its thread-safety limits.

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
No application workaround or installed compiler edit is required.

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
documentation generator's, 903 tests).

Patches 47 to 52 are in the coroutine lowering (`lower-async-functions`,
`lower-suspension-points`). The code they repair is upstream's, and most of
it is reached from Mojo source only since this project's earlier patches
let such programs build: a child that is awaited by name, is not inlined
and always suspends before it returns starts in a "hot ramp", a copy of
what it does before its first suspension, and Modular's 1.2.0 refuses most
such children earlier. Two of the six built wrong programs without a word.

Patch 47: the ramp's copy took each value's frame slot from the original's
table with `DenseMap::operator[]`, which makes an entry, slot 0, for a
value that has none. Every variable of a loop before the first suspension
was thereby given the frame's first slot and stored there on each pass,
over what the frame keeps in it: a local read after the suspension came
back as the loop's last sum (`probes/p32`), or the build was refused where
the types differ (`crashers/c23`). A slot is now copied only where there is
one.

Patch 48: a suspension point's number says where a resume goes on. It was
counted three times: when the frame was evaluated, again in each resume
function, and a third time, several passes later, over the suspension
points still there, to build the switch at the resume function's start. A
suspension point in code no path reaches is erased between the second
count and the third, and every one after it then stored a number one
higher than its case: a resume began the coroutine again from its first
line, or went on one await too far, past lines that had never run
(`probes/p33`). The number is now decided once, by frame evaluation; the
resume functions read it there and write it on the operation
(`co.suspend {...} state N`), and the switch is built from what is
written. An operation that reaches that pass without a number is an
error, not a reason to count.

Patch 49: a coroutine that is awaited in one place and called in another
gets its ramp by slicing the first state out of a copy. The slice made a
`return` for each suspension it came to and kept them all, the one of a
second suspension too, which is not part of the ramp: two terminators in a
row, refused when LLVM IR is made (`crashers/c19`). A return now stays only
with its suspension.

Patch 50: the ramp holds the first state only, so a region no path enters
before the first suspension (the `except` clause of a `try` that awaits
before anything in it can raise) was left with no block, and a block whose
end no such path reaches (a loop's body, when an `if` in it suspends in
both arms) with no terminator. Upstream repaired the one block it expected
to lose its end, the function's own. Now every such region has its block
and every such block ends in `hlcf.unreachable`, before the frame's loads
and stores are placed (`crashers/c17`, `c18`).

Patch 51: code that nothing reaches was still in a coroutine when its
frame was evaluated. It belongs to no state, was counted into the first,
and went on using first-state values with no place in the frame, which the
resume function no longer holds (`crashers/c20`, `c21`: "operation
destroyed but still has uses"). It has no behaviour to keep, so it is
erased first; a region it was in keeps a block that ends there, and what
the pass knows of the dominance of an erased region is dropped with it.
With patch 48 this is also what such code did to the numbering.

Patch 52: `__await child(k)` by name is a tail transfer into the child and
back. `__await h(k)` through a value of an async function type (patch 19)
was left a plain call: a child that finished at once then resumed its
awaiter on top of that call, one native frame for every such await until
the awaiter next really suspended, and a handler dispatching through a
table over operations that finish at once ran out of stack (`probes/p34`:
two million awaits). Every function that holds such an await is created
cold only, which is the condition the direct form states for its own tail
transfer, so the same mark is put on the call, where it has exactly the
shape the await was written in and nowhere else.

Patch 53: `simplify-cf` removes a loop that every pass leaves by
returning, and the rest of its block with it. A `lit.try` in that rest
stayed on the list of those to elide afterwards, and the pass then worked
on the operation it had erased: a crash at `-O1` and above
(`crashers/c22`). Unlike the six before it this one is reached on
Modular's own 1.2.0.

Patches 54, 55 and 57 to 59 change the standard library, and 56 (with 61,
below) the lifetime check. `toolchain/checks/library-regressions.py` builds
and runs the source tree's test files for what they change. The tests
written for patches 56 to 59 and 69 to 73, and two of patch 75's, are not
in the patch files yet: they come when Modular has looked at what those
patches repair.

Patch 54: `atof` looked at the first two bytes of what was left of a text
before it looked at its length, so a text that is only a sign, white space
or one letter was read one byte past its end. The length is now looked at
first.

Patch 55: `os.listdir` copied a whole `dirent` (280 bytes on Linux, 1048 on
macOS) out of each record `readdir` returned. A record is only as long as
its name needs, so one at the end of readdir's buffer was read past the
buffer (upstream report 07; under the sanitizer a directory of 1,200
entries shows it on Linux too). Each name is now read where it is and no
further than its record goes. The macOS half is written from the layout of
its `dirent` and has not been run.

Patch 56: a `break` or a `continue` in a loop's `else` clause belongs to
the loop around it, and is lowered into the inner loop's body carrying the
outer loop's label. Both lifetime scans gave any jump the sets of the
innermost loop being scanned, so what was alive after the inner loop
decided which destructors ran at a jump out of the outer one: a value
destroyed twice, or never, at every level, in plain synchronous code. A
jump now takes the sets of the loop it goes to.

Patch 57: `std.tempfile` named its files from `std.random`, whose seed is
the same in every process, tested a name with `exists` and then opened it
with neither `O_EXCL` nor a mode of its own; `gettempdir` runs that probe
on every call. Names now come from the system (`getentropy`), a file is
made new or not at all, readable by its owner only, and a
`NamedTemporaryFile` is opened once, as it is created, never again by its
name.

Patch 58: `Span.reverse` left the middle of most lengths in the wrong
order and, for one element, exchanged that element's two neighbours.
`Span.swap_elements` took an index equal to the length and any negative
one; `List.swap_elements` and `Span.copy_from` checked with a plain
`assert`, which a build without `-D ASSERT=all` does not hold. The reverse
handles what its vector loops leave a pair at a time, and the three checks
are of the kind indexing has.

Patch 59: a `List` resized or shrunk to a negative length kept that length,
after which every index passed the bounds check (it compares as unsigned
numbers). A capacity whose bytes pass the largest `Int` wrapped to a small
allocation that claimed the whole capacity. `chr` of a negative number
gave a byte that is no character by itself. Each now ends the program with
a message, as the checks beside them do.

Patch 60: a child that starts in a hot ramp is resumed in a function made
from its body with the first state taken out. Control flow of the first
state that holds no suspension was taken out whole, and a jump inside it
went with it: the `if` on a call's error flag and its raise, the `if`
around a `break` of an outer loop. Where that jump was the only way into
code the child is resumed in (an `except` clause that awaits; the await
after a `try` that only its handler reaches), nothing led there any more,
the lowering to a control-flow graph erased the code as unreached, its
suspension points with it, and a resume at one of them found no case and
began the function again (`probes/p35`). The fault is upstream's and as old
as the hot ramp; patches 47 and 50 are what let such children build, and
until then they were refused. Now the nodes between such a jump and the
node it goes to stay in the resume function, emptied like the ones on a
suspension's own path.

Patch 62: a coroutine that is awaited in one place and called in another
gets its ramp by slicing (patch 49). The slice follows the paths up to each
first suspension and keeps what they reach, but it does not go into a
suspension's body, and it marked only the operations directly in it. What
an `if` in the body held was dropped, each arm ended in a trap (patch 50
ends an emptied block), and the first await that took the ramp stopped the
program (`probes/p36`: an awaitable that parks its handle under an `if`).
The whole body is now kept.

Patch 61 goes with patch 56. Each pass of a `comptime for` becomes a loop
of its own, and a `continue` of the comptime loop a break of that loop;
but the loop had no label, so the break left the innermost loop, and for a
`continue` written in the `else` clause of a run-time loop of the body that
is the run-time loop: the rest of the pass ran. With patch 56 the lifetime
check rightly took the jump for one that ends the pass, destroyed the
pass's values at it, and the rest of the pass then used and destroyed them
again. Each pass's loop now has a label, and the break names it.

Patch 63: the lifetime check finds what a loop's body needs on entry by
scanning the body until that is what was assumed at its `continue`, and it
only ever added to the assumption. The meet of two demands is not a plain
union: where one side needs part of a value and the other none of it, the
whole value is asked for. The first scan runs before the continue point is
known, and a loop nested in the body then reports that nothing is needed
at its own entry; met with the loop's exit, which needs the rest of a value
whose field is stored again after the loop, that asks for the whole value,
and every later scan finds the field's demand taken out again by the body's
own store. The assumption then covers what the body needs and is never
equal to it: the search did not end (an assertion here, "Loop should
converge in a couple iterations"; a compile that never finishes on
Modular's 1.2.0 and on its nightly of 2026-11-30). When the assumption
already covers the body's demand the search now steps down to that demand,
and ends at a set the body gives back unchanged. That step is taken only
where the search could not end before, so no program that built is changed
(`probes/p37`; the two generated programs that showed it now give their
models' answers).

The same patch has only the scan that inserts the destructors report a
value "consumed" while it "is used later". The scans before it measure:
they run with sets that are not the loop's own yet (and, since the search
steps down, may ask for more than the loop's own do), and what such a scan
took for a use after a move need not be one. Two things followed from
their reporting it. A loop of the shape above that also moves the stored
field out in its body was refused with that error once the search ended.
And a loop with no nested loop at all, which stores one field, moves it
out and then stores another, was refused by this project's toolchain as
released with 0.0.5, though Modular's 1.2.0 builds it (`probes/p37`, shape
J). A use after a move that is one is still reported, by the same words at
the same place: the last scan sees it with the loop's own sets.

Patch 64: `os.path.splitroot` looked at a path's first one, two and three
bytes by slicing them as text, and a slice of text must end between
characters: a path that begins with a character longer than one byte
(`éa/b`, `/éa`) ended the process. It now looks at those bytes as bytes.
(A path whose bytes are not UTF-8 at all is another matter: `String` is
UTF-8 by its own contract, and a file name that is not is outside what the
standard library's path functions take. That wants a path type upstream,
not a repair here; `mojo_http` reads such names itself.)

Patches 65 and 66 are in the walk that numbers a coroutine's states (frame
evaluation). The walk follows every path and goes over a block again when
a path reaches it having passed more suspensions. Patch 65: it gave up
after 20,000 turns, whatever the function, and called that an endless
walk; a coroutine with about ninety awaits, each under its own `if`, needs
more. The limit is now what a walk that ends cannot pass: a block is walked
at most once for each state, and each walk adds at most one path for each
block (`probes/p38`). Patch 66: a path is dropped when it reaches a block
in no later a state than one already walked from there, and the state kept
for a block is that of its first operation; the operation that ends a
suspension is in the state after it. Where that operation begins a block
(the closure given to `_suspend_async` ends in an `if`, a loop or a
`match`, or is empty), a path that had passed one suspension more was
dropped, the code after the await kept the earlier state, and what was
computed before the await was used without being read back from the frame:
the compiler crashed further on (`probes/p39`). The comparison is now made
with the state before the suspension.

Patch 67 is the cause behind patch 63. A loop that is scanned while the
loop around it is scanned for the first time has nowhere known to leave
for: the outer loop's continue point is not known yet, and so neither is
the code after the inner loop from which only that point is reached. The
inner loop's entry then came out unreachable, and the check took an
unreachable entry for the mark of a loop with no way out, and called it
reached: reached, with nothing demanded. That is a claim that every value
is done with there, made on the word of a scan that knew nothing, and the
meet of it with a loop exit that needs part of a value asked for the whole
value. Where the body's own store took a field back out, the search could
not end (patch 63). Where nothing did, the search ended on a set that
asked for too much: a value was kept through a loop and destroyed at the
loop's exit, where its last use was before the loop; and a field moved out
in the body, before a loop nested in a loop, was reported as used later,
in a valid program (Modular's 1.2.0 says so of a loop left by `break`, and
never finishes compiling one left by its condition; `probes/p37`, shapes K
and L). Now a scan notes each jump that leaves a loop for somewhere
unreachable (the loop's own `break`, a jump of a loop further out, a raise
to a handler outside it), and a loop whose entry is unreachable and which
has such a way out says nothing of its entry yet; the loop around scans it
again once it has a continue point. A loop with no way out is called
reached, as before. This is the one patch of these that changes programs
which built: a value, or a field, that the old sets kept alive through a
loop for no use may now end after its last use, as the language says it
does. Of 16,558 generated functions with nested loops that can end, each
built before and after, 346 destroy a value earlier than before and none
before a later read, twice, or never.

Patch 69: for a loop with no way out (no `break`, no `return`: a server's
loop), the search of patch 63 ended sooner than for other loops, on any
assumption that covered what the body needs on entry, since it had no way
to take a demand back. A field which that assumption kept at the continue
point, and which the body's entry had done with (the body stores it), was
then destroyed by neither: the value a store replaced was lost, one a
pass. This toolchain did that, as released with 0.0.5, where the store
is followed by a read or comes after a nested loop; with patch 67 and
without this one, wherever a nested loop stood in the body.
The search now ends, for every loop, only on a set the body gives back
unchanged; the step down of patch 63 is what lets it get there. Of 5,352
generated functions with a loop that has no way out, the 4,419 that build
keep the same few values alive however many passes they make, and read
none after it is destroyed.

Patch 68: a `break` or `continue` written in the `else` clause of a
`comptime for` belongs to the loop around it, as it does for any loop.
Where that loop is a `comptime for` too, the jump is one of the two
operations that name no loop and belong to the nearest `comptime for`
around them; and the `else` clause is moved into the inner loop's body
before the loops are expanded, where the nearest one is the inner loop.
The jump was then taken for the inner loop's: a break of its last pass,
which is where control already was, so it did nothing. `comptime for ...:
... else: continue` went on with the rest of the outer pass, without a
word, on Modular's 1.2.0 and its nightly of 2026-11-30 (`probes/p40`). The
two operations now carry a count, `outward`: how many `comptime for`
loops around the nearest one the jump passes over. The move of the `else`
clause adds one to each jump that leaves the clause; the lookup of a
jump's loop, which the lifetime check, the control-flow graph and the
`finally` routing all use, honours it; the expansion takes the jumps that
are its own, leaves the others one loop fewer to pass, and names its loops
apart from those of a `comptime for` around it, since the break a jump
becomes names the outer loop's from inside the inner loop's; and the
compile-time interpreter leaves each loop passed over for good.

Two things went with it, both on Modular's 1.2.0 as well. A `finally`
clause is copied to every jump that leaves its `try`, and a `break` or
`continue` written in the clause named no loop either: where the copy
stood inside a `comptime for` that the `try` holds (at a `return` in such a
loop; at a jump in such a loop's `else` clause, now that it is seen to
leave the `try`), it went to that inner loop. The copy's jumps now pass
over the loops between the copy and the `try`. And the code after a
`comptime for` that nothing falls through, one with no `break` whose `else`
clause always leaves, was kept though no path led to it, and the lifetime
check then refused it as using values nothing had set. It is cut off, with
the warning an `if` that does not fall through gets.

And one crash, which that cut would have let more programs reach. When a
`comptime if` arm ends in a jump, the code after the `comptime if` is not
reached. The expansion kept it, in a block of its own, until the function
was finished, without the values the `comptime if` gave it; but what the
block held was still on the list of operations to expand. A jump of the
`comptime for` around it, a `comptime for` or a `comptime if` in it under
a run-time statement, was then worked on with a value that was no longer
there: a segmentation fault at `-O1` and above, where loops carry values
(`comptime if ...: continue` inside a run-time `if`, with more code after
it: `probes/crashers/c24` and `c25`; Modular's 1.2.0 and its nightly crash
on both). Where the code cut off stood in a method of a parametric struct,
the same fault was a build error at `-O0` that came in some builds and not
in others ("'kgen.param.apply' op cannot reference generator with input
parameters from within a concrete 'kgen.func'"): about one build in three
of `docs/upstream-reports/16-comptime-if-arm-ending-in-a-jump-crashes-the-compiler/comptime_if_jump_build_error.mojo` on
Modular's 1.2.0 and its nightly, each started with an empty cache, and none
in twelve here. The code now goes when it is cut off: from the lists of
operations still to do, from the parameter graph, and from the block.

Patch 70: `std.tempfile` again, in two places patch 57 did not reach. The
removal of a temporary directory's tree (what leaving a
`TemporaryDirectory` runs) asked of each name whether it was a file or a
directory, following links, and then removed it by its whole path. A
subdirectory exchanged for a symbolic link while the walk went on had the
files of the directory the link leads to removed in its place; a link to
a directory inside the tree stopped the cleanup; and a link named with a
slash after it was walked through. The tree is now walked through
descriptors: a directory is opened below its parent's descriptor without
following a link, and what it holds is removed relative to that
descriptor, a link as the link it is. The walk takes a call and a
descriptor for each level, and a tree more than 256 directories deep is
refused with an error (before, with the descriptor limit high, the stack
ended first). And `NamedTemporaryFile(name=...)`
opened the name it was given as any file is opened, through a link and
over what was there, with the mode the umask leaves, and `close()` removed
the name every time it was called. A given name is now made as a made
name is, new or not at all and its owner's alone (a name in use is
refused, and a directory that is not there is no longer made for it), and
the name is removed once.

Patch 71: `List.extend` by a vector and a `count` held the count with a
plain `assert`, which a build without `-D ASSERT=all` does not keep, and
only from above. A count past the vector's width copied what lay after
the vector into the list, and a count below zero took the list's length
down, for some counts below zero, after which every index passes the
bounds check. The count is checked in every build. A count of nothing on
a full list, which is a count like any other, ended the program where
every assertion is on (`-D ASSERT=all`): it asked for the address of a
next element the list has no room for. It returns at once.

Patch 72: `String * n` and `StringSlice * n` did not check the product of
the count and the length. One that wraps below zero made a string whose
inline form kept the low five bits of that number as its length, up to 31
bytes where 23 are, and the copies were written past it before a slice
check ended the program. The product is checked, and
`String(unsafe_uninit_length=)` refuses a length below zero.

Patch 73: the check patch 59 gave `unsafe_alloc` let a count below zero
through, and the byte count of some wraps to a small one that was then
allocated. Those are refused too.

Patch 74: a `finally` clause is copied to every jump that leaves its
`try`, and a clause that always ends in a jump of its own (`continue`,
`break`, `return`) takes the place of each of them: a raise in the body
never leaves the `try`, and a `break` there never breaks. By then the
lowering had told the code around the `try` what its body, its `except`
clause and its `else` clause do. A `try` around that one kept its
`except` clause, or the error path of its own `finally`, for a raise that
could not come; the clause had no way in, and the lifetime check refused
each value used there as one nothing had set ("use of uninitialized
value", on Modular's 1.2.0 and its nightly of 2026-11-30 as well;
`probes/p42`). What the body and the two clauses do now reaches the code
around the `try` only where the `finally` clause falls through, and the
outer `try` is told, as is true, that its `except` clause cannot be
reached.

Patch 75: a `Dict`, a `Set` or a `Counter` that names no hasher hashed
with one fixed key, the same in every process of every program, and the
table probes forward from the low bits of the hash. Keys chosen beforehand
to start in one small window of the table made n inserts cost n squared:
80,000 such names took 404 ms to insert, and 5 ms once the key is the
process's own. The default hasher is now AHash seeded with four random
words that the runtime draws once in each process
(`KGEN_CompilerRT_HashKey`, from `getentropy`; a process the system gives
none to stops, it does not go on with a key anybody could know). `hash()`
and `hash_bytes()` follow, since their default is the same name: a value
is the same for the life of a process and different in the next, and a
hasher that names its key, `hash_seeded()` and `hash_seeded_bytes()` give
the values they gave. The compiler has no process key, so in a `comptime`
expression the default hasher keeps the fixed key. A table filled there
comes into the program with the hashes it was filled with: it carries a
mark, is probed under the fixed key while the program only reads it, and
is given the program's hashes at its first insert (without the mark such
a table lost every entry, without an error). Two tables exchange stored
hashes only where both carry the mark or neither does. A key may make
hashers of its own for its parts: a `Set` or a `Dict` used as a key does,
and so does a `__hash__` that calls `hash()`. So while a thread hashes a
key for a table that carries the mark, the runtime gives every default
hasher that thread makes the compiler's key
(`KGEN_CompilerRT_HashKeyCompileTime`, a count kept for each thread);
with the fixed key given to the one hasher of the probe alone, such a key
was in the table and was not found. A `__hash__` may also use a table
that the running program filled (a memo, a count), and that table holds
the process's hashes: whatever hashes a key for such a table looks whether
the hasher it has just made got the compiler's key, and if so leaves the
count for the time of that one hash and takes it up again after
(`hash_now`; `KGEN_CompilerRT_HashKeySuspendCompileTime` and
`...ResumeCompileTime`). A lookup costs about forty instructions more
than with the fixed key (206 against 167 for a `String` key, 106 against
60 for an `Int`). What is left: a `__hash__` that calls `hash()` itself
and compares the value with one it kept from earlier sees the compiler's
value while its key is hashed for a compile-time table; and a hasher of
one's own that keeps a default hasher made earlier has to go back to the
compile-time key itself (`_use_compile_time_key`).

Patch 76: a `String` that shares its buffer with a copy gets a buffer of
its own at its first change, and got one of twice the capacity whatever
its length: a copy of a copy of a copy, each changed, held 2^n times the
first one's bytes (twenty generations of a path with a name added: 71
bytes in a buffer of 64 MiB; about forty end the process). A walk that
copies its path and adds a name at each level does exactly that. The
capacity now doubles only when the string has to grow.

Patch 77 is not a repair: it adds a build option. `--align-functions=BYTES`
(`mojo build`, `mojo run` and `kgen`) starts every function of the program
at a multiple of BYTES, a power of two up to 4096, as Clang's
`-falign-functions` does. Without it a function starts on the boundary its
target prefers (16 bytes on x86-64, less for a function smaller than that),
so where it lies within a 64-byte cache line follows the size of everything
placed before it, and two builds of one source run at different speeds:
`Deflater.compress`, the same 1,180 instructions byte for byte, gave 301k,
295k, 288k and 284k requests a second on HttpArena's compressed-JSON load
as its start moved from offset 0 of a line to 16, 32 and 48
(`bench/README.md`). Neither Mojo's source nor the linker can ask for an
alignment (the compiler emits one code section). The option sets the
alignment on each function of the LLVM module, when the module is made
(`translateModuleToLLVMIR`, where the sanitizers' attributes are attached)
and again after the LLVM passes, by which time bitcode libraries have been
linked in and a sanitizer has added functions of its own. So it is in the
IR, in every kind of output and under the JIT; a function that already has
a greater alignment keeps it, and a module for a GPU target is left as it
is. What it does not reach is code not compiled here: the objects the
linker adds to a program (four of 1,228 functions in the HttpArena server:
`_start`, `_fini`, `deregister_tm_clones` and the 128-bit division
`__udivti3`). The limit is a page because the JIT's linker refuses a section
aligned to more ("Segment alignment greater than page size"), which a
greater value would have met only under `mojo run`. The value is part of
the text the compile cache's keys are made from
(`CompilationOptions::print`); without that a build with the option was
handed the object of an earlier build without it, which the patch's test
shows by building without, with and without again. One cache holds no
compile option at all, upstream's of code compiled while a program is
elaborated (`std.compile`; a sanitizer is not in its key either): nothing
here uses it. With the option absent the compiler's output is unchanged:
the HttpArena server's assembly, 10.9 MB, is byte for byte what the
toolchain before this patch gives, and with the option it differs in one
line a function. Its two tests are in upstream's suites
(`kgen-tool/kgen-align-functions.mlir`,
`mojo-integration/mojo_build_align_functions.mojo`), x86-64 Linux only so
far. A build without the option is the same program placed as it falls, so
the patch can be dropped at any port; it is carried while this project's
shipped builds use it (64) and Modular's compiler has no equivalent.

Patch 78 is not a repair either: it removes a warning. Mojo 1.2 reads
`async` and `await` as the keywords `__async` and `__await` (the lexer gives
both spellings one token) and warns on each use of the plain ones that the
feature is experimental, with a fix-it to the prefixed form. This project's
documentation writes `async def` and `await`, so a reader's first handler
drew that warning on every line that had one. The parser no longer gives it
(`ParserBase::warnIfUnprefixedAsyncSpelling` and its three calls are gone),
and the two messages that named the prefixed spellings name the plain ones:
an unawaited coroutine's "use 'await' to get its result", with its fix-it,
and "remove 'async'" for a defaulted trait method. Nothing a program
compiles to changes: the same tokens reach the same parser. Upstream's
`mojo-parser/decls/decls_errors.mojo` expected the warning in three places
and now holds the three plain uses with no diagnostic, which its `-verify`
run checks; `default_trait_method_errors.mojo` has the new wording. What
this toolchain changes about coroutines themselves is in the patches before
this one, each with its reproduction. The warning speaks of Modular's
release as it shipped; this patch says nothing about that release.

Patch 62 keeps a suspension's body whole but does not follow a jump that
leaves the body; a closure given to `_suspend_async` cannot raise, so Mojo
source has no such jump.

The pin is Mojo 1.2.0, upstream commit
`527d069ee11a41ac5320af1f9402db0a66b2b868`. Setup does not fall back to the
stock compiler when a repaired source shape fails.

## Code generation on Mojo 1.3.0

These three changes leave the result of each program alone. Run
[`checks/codegen-costs.py`](checks/codegen-costs.py) on the compiler
under consideration. Pass `--observe` to see the sizes and signatures
when judging which patches to retire. The script checks the answers in
both modes. The measurements below use Linux x86-64.

* **0080** keeps source locations made of constants out of a coroutine
  frame. A constant structure or pointer cast can be rebuilt where it is
  used if every input is itself constant. It also keeps an allocation
  without lifetime markers on the stack if no suspension is reachable
  from it. Reachability follows the loop back edges and keeps unknown
  blocks conservative. Taking an address before a suspension must still
  work, even if a later iteration is what suspends. The IR tests in
  `lower-async-functions.mlir` cover these cases separately.
  [The three-resume loop](probes/frame_storage.mojo) takes 472 bytes on
  Modular's 1.3.0 and 112 here. Both return 126. Both must abort with the
  pointer diagnostic on address zero. A release that no longer keeps
  the constants or exit temporaries in the frame can drop the respective
  change.
* **0081** restricts promotion of structure and array arguments across
  internal calls to aggregates of at most two pointer widths. Loading
  a whole container at a call site and writing
  it back on return can cost more than the single access the callee
  makes. Native vectors, scalars and error slots keep the old rule.
  The [window](probes/queue_arguments.mojo) is 144 bytes. Check
  `oldest` and `push` in the emitted LLVM. With this patch both take
  the address, returning a single word. `arg-promotion.mlir` also
  checks the boundary for small aggregates and the exception convention.
  Drop the patch when these calls stop copying the window on their own.
* **0082** leaves copies of up to 16 bytes inline and passes larger
  host copies to LLVM's memcpy intrinsic. The previous 32-byte loop
  finished with as many as 31 scalar iterations. The GPU path is
  unchanged. The [variable copy](probes/copy_tail.mojo) checks the
  whole destination at lengths 0 through 257 with varying source
  and destination alignment. Check the intrinsic in the emitted LLVM.
  If the upstream implementation changes, also inspect the generated
  loop before deciding whether the tail still needs this patch.

## Acceptance

Rebuild acceptance checks async-lowering IR, ownership/origins, normal/ASAN
behavior, repeated owned lifetimes, original crash inputs, stack safety and
initializer lifetimes. The frozen build then runs this project's gates (its
tests, probes, crashers, the tests under ASAN) and the IR checks of its
servers. The deliberate invalid-memory control must fail in its prescribed
way; positive cases must pass.

`pixi run test-candidate` is the recurring gate on the selected compiler.
Parser and FileCheck acceptance also runs during setup.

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
