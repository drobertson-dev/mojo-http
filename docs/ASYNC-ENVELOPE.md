# What Modular's Mojo 1.2.0 gets wrong in async code, and the rule that remains

Until 22 November 2026 this page was "the async envelope": the subset of
Mojo that mojo-http stayed inside, because Modular's 1.2.0 compiler lowers
some coroutine shapes (and a few synchronous ones) wrongly, and the rules
that followed from it. mojo-http is now built with its own toolchain, Mojo
with this project's patches ([toolchain/](../toolchain/README.md): on
1.2.0 then, on 1.3.0 since 18 December 2026),
whose compiler repairs the faults listed here (the status paragraphs at
the end say what was checked for each). So **rules 1 to 7 and 9 to 19
below no longer bind this project's code, nor an application built with
the project's toolchain.** (Rule 4, `-O0` builds, has the one open note:
this project's test programs build and pass at `-O0`, four of them
checked on 22 November 2026, and an older paragraph below records a
lifetime suite that did not at the time.) They are kept for two reasons:
they are the record behind the patches and the reports upstream
([upstream-reports/](upstream-reports/README.md)), and they still hold for
any code built with Modular's own 1.2.0.

Modular's 1.3.0 repairs a good part of what is listed here and keeps the
rest: [the probes' page](../probes/README.md#rechecked-on-mojo-130-2026-12-18)
says which, probe by probe, and
[the reports](upstream-reports/README.md) which reported faults it still
has. The rules below were written on 1.2.0 and are left as they were.

The probes in [`probes/`](../probes/README.md) keep each claim executable:
`pixi run probes` runs them with the project's compiler, where every one
must give the right answer, and `pixi run -e stock probes-stock` runs them
with Modular's, where they show the faults.

## The rule that remains

One rule is the language's own, and holds on every compiler (rule 8
below): **an address held as an `Int` does not keep its value alive.** Mojo
ends a value where it is last mentioned, so the address of a local taken
at that last mention is read after the value is freed, or after the
stores that filled it were dropped. That is so however short the
address's life is:

- kept in a name (`var p = Int(x.unsafe_ptr())`), or given to `spawn`;
- the value's own (`Int(Pointer(to=x))`);
- **inside one statement too**: in `read(Int(owned.unsafe_ptr()),
  owned.byte_length())` the last mention of `owned` is the evaluation of
  the arguments, and it is destroyed before `read` is called. What takes
  such an address is usually a system call or the TLS library, where
  AddressSanitizer does not see the freed bytes read.

Keep the value alive past the read (`_ = x^` after the statement). An
address with an origin is not affected: `f(x.unsafe_ptr(), n)`, an
`external_call` given `x.unsafe_ptr()`, a typed pointer kept in a name
(`var p = x.unsafe_ptr()`) for as long as the name is used, and `Span(x)`
keep `x` alive through the call; only the conversion to `Int` loses it,
and it loses it for the view and the pointer as well (`Int(p)`,
`Int(view.unsafe_ptr())` at their last mention, with `x` not mentioned
after). Nor is the address of a view of what somebody else keeps affected
(`req.header(...)`, a `Span` into a buffer). Probe p31 shows the wrong
read on both compilers.

The lint reports it (`tools/lint.mojo`, rule `last-use-address`; `pixi run
lint PATH...` in a checkout, `mojo-http-lint PATH...` from the conda
package). It reads lines and indentation, not types, so it judges by name;
a statement that is right as it stands is silenced with `# lint: ok`.
Inside a statement it reports only a local it can see is an owner:

- one that its `var` line, or a later plain assignment, builds
  (`String(...)`, `List[...](...)`, a list literal, a `.copy()`, any
  `Type(...)` that is not a view or a pointer) or declares of such a type;
- one that a function or a method returned (`var x = make(n)`), when every
  `def` of that name in the files it was given returns such a type (the
  same file's `def`s first);
- one another owner was moved into, and a parameter taken `var` or
  `owned`;
- and with those, the address of a member of an owner, of a view of one
  (`Span(x)`, `x.as_bytes()`, a slice, a `ref` into it), of a typed pointer
  to one turned into an `Int`, of an owner given to a function that only
  returns its address (`read(addr(x), n)`), and of a temporary
  (`Int(make(n).unsafe_ptr())`).

A local mentioned again in the same statement after the call has closed
(`read(Int(x.unsafe_ptr()), n) + len(x)`) lives through the call and is
not reported, nor is one declared before a loop and used in it; a mention
after a `return`, or in another branch of the `if`, is not a later one.

What it cannot see: an owner from a function whose `def` it was not given
(the library's, when an application's sources are linted alone; the
standard library's, but for `.lower()`, `.upper()` and `.replace(...)`),
from a name that one `def` returns as an owner and another as a view, from
an operator (`a + b`), a tuple or a `for`; an address that went through a
function that does more than return it, or that a method gives as an `Int`
(`buf.ptr()` at the last mention of `buf`). The lint once had ten rules,
E1 to E10: the other nine reported faults in the list below, and went when
the compiler was repaired.

## The record

The rest of this page is as it stood while Modular's release was this
project's compiler, with the status of each fault on the project's
toolchain. "The stock release" is Modular's Mojo 1.2.0; "the patched
toolchain" is the project's own. Where it says the lint reports a shape
(E1 to E10), or that the `tail-scan` task finds one, that was so then: of
the lint's rules only rule 8's is left, and the two IR scans now run in
the toolchain's validation, on its compiler, where they must find nothing.

**Three toolchains, the same probes and tests (17 November 2026).** The stock
release was then this project's default; the patched 1.2 was a second build
of the same code, unchanged; a nightly is checked now and then to see what
upstream has fixed (`probes/README.md`).

| | Stock 1.2.0 | Nightly 1.3.0.dev2026111705 | Patched 1.2 |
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
written as another call's argument).

The first probes established what the 1.1.0 compiler lowers correctly; every
rule was rechecked on 1.2.0. Details and reproductions: `probes/README.md`.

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

**Broken on Modular's 1.2.0:**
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
   however the value is kept (p31, part B; the tail-call scan finds such
   calls in a build). There the value goes in heap memory, or the function
   is inlined.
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
   This code base has no such loop (the loop conditions that read fields go
   through pointers).
10. No `Optional` and no bounds-checked indexing before a coroutine's first
   suspension (found 2026-10-25). An `Optional[Int]` there crashes the 1.2.0
   compiler (crasher c07; fixed by the toolchain's patches), and `List`
   indexing builds one inside `check_bounds`. Where the indexing builds, on
   both sides of a suspending loop, the coroutine saves the address of that
   stack temporary in its frame and reads it on a later resume (probe p18,
   found by the ASAN lane's stack-use-after-return check; silent without
   ASAN; fixed by the toolchain's patch 0017). Do such work in `@no_inline`
   synchronous helpers, as `tests/net/test_workers.mojo` does.
11. No owned memory-only arguments to an awaited coroutine (found
   2026-11-01): a `var String` or `var List` parameter, passed a
   temporary, a local moved in with `^` or a default, doesn't build ("use
   of uninitialized value"; crasher c10), inlined or not. Pass it borrowed,
   or as an address and a length, as the runtime's awaitables do.
   The toolchain's patches make owned `async` arguments build. Patch
   0025 then fixes the lifetime bug that came with that: the await
   fold moved the callee's start, and so its reads of the argument, past
   the end of the caller's storage. A release that builds c10 has to be
   checked for that too.

12. No register value from a raising call live across a suspension, in a
   raising coroutine (found 2026-11-01). A raising call has two results,
   its error flag and its value, and the release spills only the first
   into the value's frame slot. An `Int` kept from such a call past a later
   `await` doesn't build (`'pop.store' op failed to verify that pointer
   element type`, crasher c11); bound in a `try` that re-raises, it builds,
   but a struct's field can come back wrong (probe p22: a `Bool` reads
   False). Memory values (`String`, `List`) are right. Make the call after
   the last suspension, or through a non-raising helper. This binds an
   `AsyncRoute.handle` and an `AsyncDependency.resolve` too.
   The toolchain's patch 0005 (store-all-spilled-results) fixes it.
   The same happens without `raises` (found 2026-11-19): a call that
   changes a struct of plain values (`mut self`, a `mut` argument) hands
   every field back as a result of its own, and those kept across a later
   suspension get the first one's slot (the same `'pop.store'` failure:
   a message of three `Int`s parsed, then read after an `await`; crasher
   c15, which the patched toolchain builds). Keep
   such a struct on the heap and hold its address, as the handlers
   `tools/proto_to_mojo.py` generates do, or do the reading in a
   `@no_inline` helper. (A loop's counter reassigned under an `if` whose
   condition was awaited, `if await send(...) != 0: i = last`, was
   blamed with it at first. That was this same failure: with the struct
   on the heap the loop builds and runs as written.)

13. No loop whose condition reads a field of a struct an await returned
   (found 2026-11-19): `var st = await box.next()` then `while st.code
   == 0: ...; st = await box.next()` never finishes compiling (the
   compiler runs until it is killed, with no message; crasher c14). Read the field
   where the value is made and loop on a plain one:

       var more = True
       while more:
           var st = await box.next()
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
1 is partly fixed (`for i in range(n)` around an `await` now works;
`range(a, b)` and iterating a `List` are still miscompiled, so the rule
stands); rules 2-7 and 9 are unchanged, with p14 now reading garbage instead
of 0 in one case. 1.2.0 also inlines fewer awaited children by itself:
probes/p00 now hits crashers/c01 unless its child is `@always_inline`.
Upstream has started replacing the coroutine frame construction (behind an
off-by-default pass option as of October); none of the toolchain's patches
has landed upstream.

**Status on the patched compiler** (as recorded while the stock release
was this project's compiler): rules 1, 6 (field addresses after a
suspension, p16) and 7 are fixed, and the c05 reduction of rule 5 builds; for
rule 3 the frame leak, the nested-child loop and the crash on destructibles
before the first suspension (0011) and a child that can finish without
suspending (0012, crashers/c02) are fixed. Rule 9 is fixed (0013). Rule 4:
this whole suite builds and passes at `-O0` and `-O2`, but the toolchain's
own lifetime suite still failed at those levels, so it was not fixed in
general. Rule 2 (raising helpers) is fixed since the build of 2026-10-25
(`owned12-frozen-75bbbb42`, which also accepts owned `async` arguments).
Rule 10 is fixed by patch 0017 (builds `lifetime17-*`, 2026-10-25).
Rule 12 is fixed by patch 0005, in the series since the first build.

On linux-64 (the same recipe, 46 patches and the Linux one, built and
validated on 2026-11-22): 84 of 84 test files build and pass; every probe
gives the right answer, p16, p21 and p23 to p30 included; all 16 crashers
build, and the 15 whose output is fixed print it (`probes/run.sh` checks).
So rule 13 (c14, the build that never ends) and c13 are fixed there too.
Rules 14 to 16 are fixed by patch 0035, and with them upstream report 10
(`while len(list) > 0:` around `list.pop(i)` under `--sanitize address`)
and the zero-step crash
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

Patches 0047 to 0069 are about what rule 3 opened up. With the earlier patches an
awaited child that is not inlined builds; such a child starts in a copy of
its first state, and that copy, and the function the child is resumed in,
had faults of their own which no program reached while the child did not
build: a loop before the first await whose variables overwrote a local
(p32), a resume that went to the wrong place after code nothing reaches
(p33), a child parked in an `except` clause that never finished (p35), an
awaitable that branches while it suspends (p36), and four shapes that did
not build (c17 to c21, c23). An await through a value of an async function
type no longer grows the native stack (p34). They were found by generating
coroutine programs and comparing each with a model: of 600, the toolchain
before these patches got 49 wrong, 5 of them without a word; with them all
600 are right at `-O0`, `-O1` and `-O3`. The walk that numbers a
coroutine's states no longer gives up on a long chain of awaits each under
its own `if` (p38), nor loses a path at a suspension that ends in a branch
(p39), and a field stored in a loop after a nested `for` and again after
the loop no longer stops the lifetime check (p37). A jump of an outer
`comptime for` written in an inner one's `else` clause goes to the outer
loop (p40), and a loop with no way out destroys what its stores replace.
`toolchain/NOTES.md` has each patch.

**How the runtime is built (what followed from the rules, and still holds as design):**
- Tasks are always root coroutines owned by an executor.
- On Modular's 1.2.0, raising async code that a task must wait for (rule 2)
  had to run as a task of its own: `spawn_raising`, then `join_linked`,
  which also passes the joiner's cancellation on. With the project's
  toolchain it is awaited where it is called (`AsyncRoute.handle`, an
  async dependency's `resolve`, a function-scope async cleanup). What
  `mojo_http.api` still runs as a task is so by design: request-scope
  cleanups, after the response.
- Every runtime operation that can wait is an inline awaitable built from a
  `@no_inline` synchronous *step* function. The step makes one attempt and,
  if it would block, registers the wait and returns `IO_PENDING`; the
  awaitable body is only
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
