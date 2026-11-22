# The async envelope (Mojo 1.2.0)

Mojo's async support is experimental, and the release compiler lowers some
coroutine shapes wrongly. This is the subset of the language that mojo-http
stays inside on the stock release, and the rules that follow from it. The
probes in [`probes/`](../probes/README.md) keep each claim executable: rerun
them (`pixi run probes`) on every toolchain change. Code contributed here
must stay inside this envelope, and `pixi run lint` and `pixi run tail-scan`
check part of it.

**The lint, for an application's code too.** Most of the rules below fail
a build with an error: tiresome, but nothing wrong gets built. The ones
that matter most are the ones that build and then misbehave, or never
finish building, and those are what the lint reports
(`tools/lint.mojo`; `mojo-http-lint PATH...` from the conda package,
`pixi run lint PATH...` in a checkout):

| | Reports | Rule | On the patched toolchain |
|---|---|---|---|
| E1 | `__await` inside a `for` loop | 1 | fixed (p03) |
| E2 | `@no_inline` on an `__async def` | 3 | fixed (p04, p08, c01, c02, c04, c10) |
| E3 | `__await` of an `__async def` that isn't `@always_inline` | 3 | fixed (the same) |
| E4 | two or more values changed in a `while` loop that awaits and read after it | 7 | fixed (p14) |
| E5 | a local's address taken where the local is last mentioned, when the address outlives the statement or is the value's own | 8 | **applies** (p31) |
| E6 | a `while` whose condition reads a field of a value its body replaces | 9, 13 | fixed (p17, c14) |
| E7 | a `while True:` that does something, then leaves by its one `break` under a `<` or `>` test of a counter it steps | 14 | fixed (p23, p24) |
| E8 | an iterator whose `__next__` stops on `==` | 15 | fixed (p25) |
| E9 | a `for` over a `range(...)` with an `else:` clause | 16 | fixed (p26) |
| E10 | an `if` that leaves, in an arm of an `if`/`elif` chain, a block of a `try` or a `comptime if`: by `break` or `continue` (or `return`, in an `@always_inline` function) on a test of what the optimizer can know, or by `break` on one side and `continue` on the other in a loop it follows to its end | 17 | fixed (p27) |

It reads lines and indentation, not types, so E3 to E10 are judgements by
name (E3 takes a call through a dot for a method and a bare one for a
function, so a handler named `get` says nothing about `redis.get`): a
line that is right as it stands is silenced with `# lint: ok`. On
the probes it reports the shapes they were written to show (p01 to p04,
p08, p14, p17, p23, p25 to p27, p31).

**Which rules, for which toolchain.** Nine of the ten are faults of the
stock compiler, and the patched toolchain's compiler has repaired each:
the probes named in the table give a wrong answer, or don't build, on the
stock release and are right on the patched toolchain, where `pixi run
test-candidate` runs them. For code that only the patched toolchain
builds, those rules say nothing, and `--toolchain patched` leaves them
out. E5 holds on both: a value ends where it is last mentioned on every
compiler, and an address kept as an `Int` does not extend it (p31 shows
the same read on both). The lint's default is the toolchain it was built
for: the stock one for `pixi run lint` and the package's `mojo-http-lint`,
the patched one for the patched package's `mojo-http-patched-lint`. Code
meant for both compilers, as this repository's is, is linted for the
stock one. An application that writes only synchronous handlers, or
`mojo_http.api` routes with a plain `def handle`, never meets rules 1 to
7 at all.

The patched toolchain ([toolchain/](../toolchain/README.md)) fixes most of
these defects (the status sections below say which); the default build
doesn't depend on it.

**Three toolchains, the same probes and tests (17 November 2026).** The stock
release is this project's default; the patched 1.2 is a second build of the
same code (`pixi run test-candidate`), unchanged; a nightly is checked now and
then to see what upstream has fixed (`probes/README.md`).

| | Stock 1.2.0 | Nightly 1.3.0.dev2026111705 | Patched 1.2 (mojo-native-http) |
|---|---|---|---|
| This project's test files building and passing | 70 of 70 | 39 of 70 | 70 of 70 |
| Probe cases with a wrong answer | 13 | 9 | 0 |
| Crashers that build (of 13) | 0 | 7 | 13 |
| `await` in a `for` loop (rule 1) | wrong | fixed | fixed |
| Values read after a suspending loop (rule 7) | wrong | fixed | fixed |
| A destructor run twice in a loop | wrong | wrong | fixed |
| Field stores lost after a mutating call | wrong | wrong | fixed |
| An awaited child's frame given back | leaks | leaks | fixed |
| Awaiting a raising helper (rule 2) | fails to build | fails to build | builds |
| Calling an `async def` through a value | fails to build | fails to build | builds |

The nightly's failing test files don't fail on the compiler: its standard
library has renamed or changed what they call (`String.find` returns an
`Optional`, `Layout(count=)` is `Layout(length=)`, a raising call may not be
written as another call's argument). The rules below stay in force for code
here until the pin moves to a release that fixes them.

Milestone 0 established what the 1.1.0 compiler lowers correctly; every rule
was rechecked on 1.2.0. Details and reproductions: `probes/README.md`.

**Works (verified):**
- Root coroutines created by calling an `async def` and driven by us: result
  slot, completion callback, resume, destroy. Including `raises` roots: an
  error raised after a suspension is delivered to our error slot.
- Inline awaitables: a struct with `@always_inline def __await__` calling
  `_suspend_async`. ~1.9 ns suspend+resume. May return a value, may raise
  after resuming, may suspend conditionally or in a `while` loop.
- `String`/`List`/struct locals, `mut` struct params, `if`/`else`, nested
  `while` loops across suspension points in root coroutines.
- `@always_inline async def` helpers (non-raising), including helpers with
  destructible locals and conditional suspension: they inline into the root
  frame, so there are no child frames and no per-await allocation.
- Running and resuming coroutines on native pthreads, including resuming on a
  different thread than the one that created the coroutine.

**Broken (avoid):**
1. `await` inside a `for` loop body: loop state is silently corrupted after
   resumption. Use `while`. Enforced by `pixi run lint` (`tools/lint.mojo`).
2. Awaiting an `async def ... raises` (even inlined): fails to lower. Raising
   is fine in roots and in awaitables' `__await__`, not in awaited helpers.
3. Awaiting a non-inlined child coroutine (`@no_inline async def`, or a helper
   the compiler declines to inline): compiler crashes if the child creates
   destructible values or awaits before its first suspension, verifier error
   if any path completes without suspending, infinite loop when it awaits
   another non-inlined child after a suspension, and its frame leaks after it
   completes. Compose with `@always_inline async def`, or `spawn` + `join`.
4. `-O0` builds crash the compiler (1.1.0: stdlib bytecode use-list error;
   1.2.0: a segfault).
5. Keeping a generic/union value (e.g. an `Optional` returned by an
   awaitable) in the coroutine frame across a later suspension: compiler
   crash or `'pop.union.bitcast' op operand #0 must be pointer to a
   parameterized union type`, or a frame-store verifier error
   (crashers/c05). Awaitables return `Status`/plain values;
   generic data moves through synchronous calls (`push`/`pop`).
6. Control-flow shapes around inlined suspension points that fail to lower
   ("operand does not dominate this use"): a wait loop followed by a
   conditional early `return`; the same call in both arms of an `if`/`else`
   after an `await`; fields of a `String` local or of `self` read after an
   `await` in a loop ("Instruction does not dominate all uses!", probe p16;
   capture addresses and lengths before the first await). Awaitables use one canonical shape:
   optional budget yield, then a `while True` wait loop whose exits are all
   inside the loop, then straight-line code with a single return.
7. Silent miscompile (probe p14): in a `while` loop that suspends, if two
   or more variables modified in the loop are used after the loop exits,
   one of them is read from a frame slot that was never written (0 or
   garbage). One live-out value is fine. Leave such loops with a `return`
   from inside the loop (or store results to memory inside it). This is
   probably the same bug as rule 1, and it is why every runtime awaitable
   exits from inside its loop. A related shape: a branch after the
   suspension that passes two loop-carried values to a call and then
   reassigns both corrupts them on the other paths.
8. Pointers turned into `Int` for FFI do not keep the pointee alive: Mojo
   ends a local's lifetime at its last *typed* use, so the stores that filled
   it can be dropped before the call reads them. Keep such locals alive
   explicitly (`_ = local^` after the call). Seen with `kevent` change lists.
   This is the language's rule, the same on the patched toolchain (probe
   p31, part A). On the stock release, keeping the local alive is not
   enough when it is the address of a value on the stack and a Mojo
   function that isn't inlined reads it: the call is emitted as one that
   cannot reach the caller's stack, and the callee reads something else
   however the value is kept (p31, part B; finding C16; `pixi run
   tail-scan` finds such calls in a build). There the value goes in heap
   memory, or the function is inlined.
   For a trivial register type such as `UInt64`, the transfer draws a "has
   no effect" warning; a plain read (`_ = local`) keeps it alive as well
   (the WebSocket unmask's `_xor8`, checked by a control build). Or pass
   the owner itself, which the call then borrows: `sys_bind_unix` takes the
   `sockaddr_un` bytes as a `List` (an `Int` address of one bound to a
   freed path, ENOENT).
9. Silent double destruction (probe p17, synchronous code): a value with a
   non-trivial destructor, reassigned inside a `while` loop, whose field is
   read directly earlier in the same iteration (typically the loop condition,
   `while not chunk.done:`) is destroyed twice per iteration. Read the field
   through a method (`chunk.is_done()`) or keep it in a local (`done`).
   Found by mojo-native-http's compiler work; this code base has no such loop (the
   loop conditions that read fields go through pointers).
10. No `Optional` and no bounds-checked indexing before a coroutine's first
   suspension (found 2026-10-25). An `Optional[Int]` there crashes the 1.2.0
   compiler (crasher c07; fixed by mojo-native-http's patches), and `List` indexing
   builds one inside `check_bounds`. Where the indexing builds, on both sides
   of a suspending loop, the coroutine saves the address of that stack
   temporary in its frame and reads it on a later resume (probe p18, found by
   the ASAN lane's stack-use-after-return check; silent without ASAN; fixed
   by mojo-native-http's patch 0017, not yet in a release). Do such work in
   `@no_inline` synchronous helpers, as `tests/net/test_workers.mojo` does.
11. No owned memory-only arguments to an awaited coroutine (found
   2026-11-01): a `var String` or `var List` parameter, passed a
   temporary, a local moved in with `^` or a default, doesn't build ("use
   of uninitialized value"; crasher c10), inlined or not. Pass it borrowed,
   or as an address and a length, as the runtime's awaitables do.
   mojo-native-http's patches make owned `__async` arguments build. Its
   patch 0025 then fixes the lifetime bug that came with that: the await
   fold moved the callee's start, and so its reads of the argument, past
   the end of the caller's storage. A release that builds c10 has to be
   checked for that too.

12. No register value from a raising call live across a suspension, in a
   raising coroutine (found 2026-11-01). A raising call has two results,
   its error flag and its value, and the release spills only the first
   into the value's frame slot. An `Int` kept from such a call past a later
   `__await` doesn't build (`'pop.store' op failed to verify that pointer
   element type`, crasher c11); bound in a `try` that re-raises, it builds,
   but a struct's field can come back wrong (probe p22: a `Bool` reads
   False). Memory values (`String`, `List`) are right. Make the call after
   the last suspension, or through a non-raising helper. This binds an
   `AsyncRoute.handle` and an `AsyncDependency.resolve` too.
   mojo-native-http's patch 0005 (store-all-spilled-results) fixes it.
   The same happens without `raises` (found 2026-11-19): a call that
   changes a struct of plain values (`mut self`, a `mut` argument) hands
   every field back as a result of its own, and those kept across a later
   suspension get the first one's slot (the same `'pop.store'` failure:
   a message of three `Int`s parsed, then read after an `__await`; crasher
   c15, which the patched toolchain builds). Keep
   such a struct on the heap and hold its address, as the handlers
   `tools/proto_to_mojo.py` generates do, or do the reading in a
   `@no_inline` helper. (A loop's counter reassigned under an `if` whose
   condition was awaited, `if __await send(...) != 0: i = last`, was
   blamed with it at first. That was this same failure: with the struct
   on the heap the loop builds and runs as written.)

13. No loop whose condition reads a field of a struct an await returned
   (found 2026-11-19): `var st = __await box.next()` then `while st.code
   == 0: ...; st = __await box.next()` never finishes compiling (the
   compiler runs until it is killed, with no message; crasher c14). Read the field
   where the value is made and loop on a plain one:

       var more = True
       while more:
           var st = __await box.next()
           more = st.code == 0
           if more:
               ...

   An awaitable that returns an `Int` (`stream.next()`, `call.recv()`)
   has no such trouble. The lint reports the shape (E6).

14. Nothing with an effect before a counting loop's exit test (found
   2026-11-21; synchronous code, probe p23). In a `while True:` whose only
   `break` is under a `<` or `>` test of a counter the loop steps,

       while True:
           link.send(probe)
           if tries > 3:
               break
           tries += 1

   what comes before the test runs one time fewer than written: five sends
   become four, with no diagnostic, at any optimization level. The compiler
   turns such a loop into a counted loop, which tests first, and the work
   of the pass that leaves goes with the change. The counter may be a
   variable, a field or a tuple's element, may count down, and the test may
   be written `if i < n: ... else: break`; a `return` elsewhere in the loop
   changes nothing. A test with `>=`, `<=`, `==` or `not (a < b)`, a second
   `break`, or a `continue` leaves the loop as written: so test with `>=` or
   `<=`, or put the test first. The same pass fails the build when the test
   sits inside another `if` (probe p24: "'sccp' can only be run on
   operations with all single block regions"), and under `--sanitize
   address` when a value destroyed at the loop's exit reads the counter
   (upstream report 10), and the compiler crashes on a counting loop whose
   step is a constant zero (crasher c16). Upstream report 11 has the cause.
   The lint reports the shape (E7).

15. An iterator's `__next__` stops with `>=`, not `==` (found 2026-11-21;
   synchronous code, probe p25). An iterator written as the standard range
   is, a counter from 0 and `if curr == self.end: raise StopIteration()`,
   is taken for a range, and its loop rewritten to stop when the counter is
   not below the end. `range` clamps its end at 0 and counts by one; an
   iterator that doesn't (an end below 0, a step of two that passes its end)
   then stops where the program as written goes on: `for _ in UpTo(-3)` makes
   no pass at all. No diagnostic. With `>=` in `__next__` the loop is left
   as written. This code base has no iterator of its own. The lint reports
   the shape (E8).

16. No `else` clause on a `for` over a range (found 2026-11-21; synchronous
   code, probe p26). The `else` clause of a `for` runs once, when the
   iterator ends, and not after a `break`:

       for i in range(len(xs)):
           if xs[i] == target:
               break
       else:
           missed.append(target)

   Over `range(n)` or `range(0, n)` what the clause does never runs: the
   append above is dropped, with no diagnostic. The same pass as rules 14
   and 15 rewrites the loop's StopIteration handler, where the clause
   stands, and erases what is in it. A value the clause only assigns
   survives, and so does the clause over a start that isn't 0, over a list,
   or of a `while`; none of that is worth relying on. Set a flag where the
   loop breaks and test it after the loop. This code base has no such
   clause. The lint reports the shape (E9).

17. No exit the optimizer can tell is taken, in a place that may not run
   (found 2026-11-21; synchronous code, probe p27). The optimizer
   follows a loop a few passes at a time with the values it knows. Where it
   knows the condition of an `if` that leaves (`if k == 0: break` on the
   first pass, `k` having started at 0), it stops following what comes
   after. Inside an arm of an `if`/`elif` chain, a `try`, `except` or
   try-`else` block, or a `comptime if` (straight in it, or in a `with`
   block in it), that is wrong: the arm or block may not run, and the code
   after it is then dropped as dead.

       while k < 3:
           if a:
               if k == 0:
                   r = 1
                   break
           elif b:
               r = 2
           k += 1
       return r            # 1, whatever a and b are

   No diagnostic; `-O0` is right. What it takes is a counter or flag that
   starts as a constant and is tested for that value, with a `break` or
   `continue` under the test (or a `return`, in a function that gets
   inlined). An `if`/`else` that breaks on one side and continues on the
   other does it with no such test, in a loop short enough for the
   optimizer to follow to its end (`for i in range(3):`): both sides
   leave, so it knows the `if` does. Safe: a plain `if`/`else` without
   `elif` around the exit; an exit after the chain or block, under a flag
   set in it; a test of something the optimizer cannot know. The lint
   reports both shapes (E10), taking for known a local that starts as a
   literal and is given nothing but literals and arithmetic on such locals
   before the test. Upstream report 12.

18. No counted loop whose passes all set the same value and one of which
   leaves, in an inlined function, where the loop may make no pass (found
   2026-11-21; synchronous code, probe p28).

       @always_inline
       def seen(n: Int) -> Int:
           var found = 0
           for i in range(n):
               found = 1
               if i == 2:
                   return found
           return found    # 1 for n <= 0, where no pass was made

   The optimizer takes the value after the loop from the passes it
   followed, and forgets that the loop may make none. It needs every way
   round the loop it follows to end by leaving, which is what the `return`
   under a test of the counter does. No diagnostic; `-O0` is right, and so
   is the function when it is not inlined. The lint does not report this
   one. Upstream report 12.

19. A variable set just before a `return` under such a known condition can
   fail the build (found 2026-11-21; probe p29): `if k == 0: v += 1; return
   0` on the first pass of a loop, with `v` read after the `if`. The
   optimizer walks on past the `return` and reads a value nothing gave it,
   from memory that was never written; the build then crashes or reports
   an error that names something from elsewhere in the program, more often
   than not and differently each time. When it builds the program is
   right. If a build fails that way, run it again, or move the assignment.
   Upstream report 12.

None of rules 17 to 19 is in this code base as it stands: all 131 programs
of this repository (tests, examples, benchmarks, tools) were compiled on
the patched toolchain before and after its fixes for them, and every one
gives the same code.

**Status on Mojo 1.2.0** (every probe and crasher rerun on 2026-10-25): rule
1 is partly fixed (`for i in range(n)` around an `__await` now works;
`range(a, b)` and iterating a `List` are still miscompiled, so the rule
stands); rules 2-7 and 9 are unchanged, with p14 now reading garbage instead
of 0 in one case. 1.2.0 also inlines fewer awaited children by itself:
probes/p00 now hits crashers/c01 unless its child is `@always_inline`.
Upstream has started replacing the coroutine frame construction (behind an
off-by-default pass option as of October); none of mojo-native-http's patches has
landed.

**Status on mojo-native-http's patched compiler** (not a release yet, so the rules
above still apply to this code base): rules 1, 6 (field addresses after a
suspension, p16) and 7 are fixed, and the c05 reduction of rule 5 builds; for
rule 3 the frame leak, the nested-child loop and the crash on destructibles
before the first suspension (0011) and a child that can finish without
suspending (0012, crashers/c02) are fixed. Rule 9 is fixed (0013). Rule 4:
this whole suite builds and passes at `-O0` and `-O2`, but its own
lifetime suite still fails at those levels, so it is not fixed in general.
Rule 2 (raising helpers) is fixed by its later build of 2026-10-25
(`owned12-frozen-75bbbb42`, which also accepts owned `__async` arguments).
Rule 10 is fixed by its patch 0017 (builds `lifetime17-*`, 2026-10-25).
Rule 12 is fixed by its patch 0005, in its series since the first build.

On linux-64 (the same recipe, 46 patches and the Linux one, built and
validated on the WSL machine on 2026-11-22): 84 of 84 test files build and
pass; every probe gives the right answer, p16, p21 and p23 to p30
included; all 16 crashers build, and the 15 whose output is fixed print it
(`probes/run.sh` checks). So rule 13 (c14, the build that never ends) and
c13 are fixed there too. Rules 14 to 16 are fixed by patch 0035 (this
project's first), and with them upstream report 10 (`while len(list) > 0:`
around `list.pop(i)` under `--sanitize address`) and the zero-step crash
(c16): one pass, upstream report 11. Patch 0036 then has the pass count
the loops 0035 could only leave alone for what stands on their way out, a
`for` with an `else` clause among them, and patch 0037 has it count loops
whose test is `<=` or `>=`. Patch 0038 keeps a `return` that a counted
loop turns out to take on its first pass: three later passes dropped it or
crashed on it, which patch 0035 by itself had made reachable from source.
A fourth pass still mishandled such a loop, and patch 0039 corrects it
(probe p30; a build with patches 1 to 35, or 1 to 38, is wrong there at
`-O1` and above; no release of this project used one). Patch 0040 has an
empty loop removed only when it is sure to end: `while i <= n:` with `n`
the largest `Int` never ends, and 0037 by itself had it removed. Rules 17
to 19 are fixed by patches 0041, 0044 and 0042, in the optimizer's SCCP
pass (upstream report 12), and patches 0043 and 0045 close two holes
beside them that only hand-written IR reaches. Upstream's own test suites
(903 tests) now run in the toolchain's validation. Rule 12's half without
`raises` has its reduction now (c15) and builds there; the patches before
0035 already fixed it.

**Runtime rules that follow:**
- Tasks are always root coroutines owned by an executor.
- Raising async code that a task must wait for (rule 2) runs as a task of
  its own: `spawn_raising`, then `join_linked`, which also passes the
  joiner's cancellation on. The API layer's `AsyncRoute.handle` runs so.
- Every runtime operation that can wait is an inline awaitable built from a
  `@no_inline` synchronous *step* function (pattern adopted from the parallel
  mojo-native-http runtime). The step makes one attempt and, if it would block,
  registers the wait and returns `IO_PENDING`; the awaitable body is only
  `code = step(); while code == IO_PENDING: suspend; code = step()`. One Int
  is the only value live across the suspension; operation progress lives in
  runtime-owned records (`IoSource`, a heap op record for connect).
- Awaitable results are plain values/status structs; cancellation is observed
  as a status (and as a raise only where the caller is a raising root).
- Coroutine bodies stay thin: parsing and buffer work live in ordinary `def`s
  over runtime-owned state; frames mostly hold pointers and integers.
- Never hold a `mut` borrow of runtime state across a call that resumes
  coroutines. `mut` arguments (including `mut self`) lower to `noalias`, and
  resumed tasks reach the same state through raw pointers; LLVM then drops
  or caches stores (observed: `current` was never set). The run loop is a free
  function over `ExecPtr` for this reason.
- Values that hold raw runtime addresses (join handles) do not keep the
  `Runtime` alive under ASAP destruction; collect results via `block_on`.
- `spawn` only accepts `Coroutine[T, NoOrigins]`: coroutines that borrow
  nothing. An `imm` `String` argument is a reference into the spawner's frame
  and would dangle once the task outlives it; the origin set makes that a
  compile error. Owned (`var`) arguments to `async def` do not compile in
  1.1.0 at all, so tasks take `Int`s, pointers and trivially copyable handles;
  resources are handed over as handles with explicit close/free.
