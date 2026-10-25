# Compiler findings

Mojo 1.1.0 (8189361e), rechecked on 1.2.0 (2016d0cd). "The lab" is the
http-mojo project, which patched the compiler source; its patch numbers are
cited where a patch fixed the bug. Status is as of 2026-10-25.

## C1. Real code finds what unit tests miss

Async lowering fails when features combine: loops, branches, early returns,
values live across a suspension, cancellation. A server combines all of them
constantly. Of the bugs below, only the first few (the `for`-loop miscompile,
the frame leak, the runaway nested loop) came from deliberate probing in the
first days; most of the rest surfaced while writing ordinary code: a TCP
connect handle that looked closed (C2), an HTTP test client that would not
compile (C4), a connection buffer released twice (C3), a probe that started
crashing after a toolchain upgrade (C7). Once found, each was reduced to a
standalone repro in [`probes/`](../../probes/).

## C2. Values carried through a suspending loop come back wrong

Two variables modified inside a `while` loop that awaits, both used after the
loop: one reads back 0 or garbage (5000 instead of 5005). One live-out value
is fine. No warning. `for` loops over anything but `range(n)` hit the same
defect (iterator and loop variable are two carried values) and can hang.

- Found: 2026-09-26, as a `TcpStream` whose generation field read 0 after a
  connect retry loop ([`probes/repros/r01`](../../probes/repros/r01_connect_retry_gen.mojo)).
- Repro: [`probes/p14_loop_reassign.mojo`](../../probes/p14_loop_reassign.mojo),
  [`upstream-reports/repros/loop_values.mojo`](../upstream-reports/repros/loop_values.mojo)
  (stdlib AsyncRT only).
- Cause: frame stores handle one result per operation (`assert ... "TODO:
  support multiple results"`, compiled out in release), loads use a per-value
  map, so later results are never stored. Lab patch 0005.
- Status: still in 1.2.0 (`for i in range(n)` alone was fixed). Unreported
  upstream; [draft report](../upstream-reports/01-loop-values-after-suspending-loop.md).
- Workaround: leave such loops with `return` from inside the loop.

## C3. A value destroyed twice, or a compiler that never finishes

In plain synchronous code: a value reassigned in a `while` loop whose
condition reads one of its fields is destroyed twice per iteration (8
destructor calls for 4 copies). A variant with an extra loop counter makes the
release compiler spin forever; a build with assertions stops at "Loop should
converge in a couple iterations" in `CheckLifetimes.cpp`.

- Found: 2026-10-25 by the lab, as an HTTP body chunk released twice after a
  large upload; the hang was found here while trimming the repro.
- Repro: [`probes/p17_loop_field_condition_dtor.mojo`](../../probes/p17_loop_field_condition_dtor.mojo),
  [`destroyed_twice.mojo`](../upstream-reports/repros/destroyed_twice.mojo),
  [`lifetime_hang.mojo`](../upstream-reports/repros/lifetime_hang.mojo).
- Cause: the lifetime pass's loop fixed point records demand for the field
  alone, while destructor insertion widens it to the whole value. Lab patch
  0013 fixes both symptoms.
- Status: still in 1.2.0, unreported; [draft report](../upstream-reports/02-destructor-runs-twice-in-loop.md).
- Workaround: read the field through a method, or keep it in a local flag.

## C4. Field addresses after a suspension don't dominate their uses

Reading a `String` local's fields, or a struct field through `self`, after an
`__await` in a loop fails to build: "Instruction does not dominate all uses!".
The address computation was hoisted to a place not every resume path passes.

- Repro: [`probes/p16_field_after_suspend.mojo`](../../probes/p16_field_after_suspend.mojo).
- Lab patch 0006 (rematerialize the address next to each use). Still in 1.2.0.
- Workaround: capture addresses and lengths before the first await.

## C5. Non-inlined awaited children: leak, runaway loop, crashes

An awaited child coroutine that is not inlined into its caller is where most
bugs live (it takes the compiler's "hot start" path):

- **Leak:** its frame is never freed, 64-80 bytes per await (lab patch 0004;
  [draft report](../upstream-reports/03-awaited-child-frame-leak.md)).
- **Runaway loop:** a child that suspends twice resumes at its first
  suspension forever: the hot resume never stores the next state (lab patch
  0002; reported independently as modular/modular#7368).
- **Crashes:** a child that can finish without suspending fails with a
  `musttail` type mismatch (crashers/c02; lab patch 0012; raising variant is
  #7361). Destructible values before the first suspension crash the
  compiler (C6).

Workaround: compose with `@always_inline __async def`, or spawn and join.

## C6. A 1-in-34 compiler crash was a use-after-free in the compiler

On the lab's candidate compiler, crasher c01 built 33 times out of 34; once it
segfaulted, with no assertion, in `populateHotResumeFrom`. Reported as
"nondeterministic, so probably a read of an erased operation". The lab found
it: the pass erased operations in reverse collection order, which is only a
partial order, so an enclosing operation could be erased before the ones
nested in it, and a later step read freed memory. It crashed every time at
`-O0`/`-O2`. Fixed by lab patch 0011 (erase in reverse IR pre-order).
Lesson: an intermittent compiler crash is worth reporting with its count.

## C7. Mojo 1.2.0 inlines fewer awaited children by itself

After the upgrade, a probe that had worked for a month started crashing the
compiler: its child coroutine, which prints before suspending, was no longer
inlined, and so hit C5/C6. Marking it `@always_inline` fixed it. Code that
relied on automatic inlining can start failing on a toolchain upgrade; mark
composed async helpers explicitly. ([probes/README](../../probes/README.md),
"Rechecked on Mojo 1.2.0".)

## C8. Async functions can't be called through a runtime pointer

"TODO: indirect calls to async functions not yet supported": a stored
`__async def(...) thin -> T` value cannot be called, so handlers or stream
producers can't live in a runtime table. As a compile-time parameter it
works, so streaming responses use compile-time-instantiated synchronous spawn
thunks. This is the main limit on runtime-swappable modules; see
[`../MODULARITY.md`](../MODULARITY.md).

## C9. Open on the release compiler

- Awaiting a raising `__async def` fails to lower (`pop.cast_from_builtin`
  bool conversion; modular/modular#7257). Awaitables return status codes
  instead. The lab has a stdlib-side correction in progress.
- Owned (`var`) arguments on `__async def` don't compile ("use of
  uninitialized value '(expression temporary)'"), so tasks take integers,
  pointers and handles.
- `-O0` crashes the compiler (1.1.0: use-list error; 1.2.0: segfault). The
  lab's candidate builds this suite at `-O0`, but its own lifetime suite
  still fails there (#6527 family).

The lab's build of 2026-10-25 (`owned12-frozen-75bbbb42`, on `mojo/v1.2.0`)
fixes the first two: crasher c03 runs and propagates the error correctly, and
an owned `String` argument to an `__async def` arrives intact. Async closure
captures were fixed in the same series.

## C10. A crasher that "builds" may simply not run

On 1.2.0, crasher c03 (awaited raising helper) started compiling, which
looked like a fix. Its `main` created the coroutine but never resumed it.
Rewritten to run it, it failed exactly as before. Crashers here now drive
their coroutine and check the result.

## C11. An assertion-enabled compiler turns a mystery into a diagnosis

The release compiler hung (C3) or crashed with no symbols (C6). The lab's
debug build of the same source named the failing invariant immediately
("Loop should converge...", or the stack in `populateHotResumeFrom`). Keeping
an assertion-enabled compiler around is worth the build time.

## C12. Upstream status (2026-10-25)

None of the lab's fixes is in Modular's compiler; upstream is replacing the
coroutine frame construction (new code behind an off-by-default option).
Independently reported by others: C5's runaway loop (#7368), raising await
(#7257), the `musttail` failure in raising code (#7361), `-O0` (#6527).
Reports drafted here for the rest: [`../upstream-reports/`](../upstream-reports/).
