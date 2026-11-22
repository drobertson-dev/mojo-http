# Compiler findings

Mojo 1.1.0 (8189361e), rechecked on 1.2.0 (2016d0cd). "The lab" is the
http-mojo project, which patched the compiler source; its patch numbers are
cited where a patch fixed the bug. Status is as of 2026-10-26.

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

Implemented by the lab on 2026-10-26 (patch 0019; Modular tracks it as
MOCO-788): the value of an async function is the address of its
frame-allocating entry point, and an indirect call is an ordinary indirect
call of that entry followed by the usual await. Direct calls keep their
inlined path. Checked here with crashers c08 and c09 on macOS and Linux,
also under ASAN.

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

None of the lab's fixes is in Modular's compiler. Upstream is replacing the
coroutine frame construction: the new code (`FrameData`,
`LegacyFrameEvaluation`, `FrameEvaluation`) sits behind the off-by-default
`use-liveness-frame-evaluation` option.
Independently reported by others: C5's runaway loop (#7368), raising await
(#7257), the `musttail` failure in raising code (#7361), `-O0` (#6527), and
probably C13 (#7249, reported for GPU calls). Reports drafted here for the
rest: [`../upstream-reports/`](../upstream-reports/).

## C13. An `Optional` before the first suspension crashes the compiler

Found 2026-10-25 while reducing C14. On 1.2.0, an `Optional[Int]` (or
`Optional[StaticString]`, `Optional[SourceLocation]`) used in a coroutine
before its first `__await` fails the build, even when only an `Int` derived
from it is used afterwards. The same line after the `__await`, or in a
`@no_inline` helper, is fine; `Optional[String]` is fine. The message changes
from run to run and across platforms (use-list orders, a null operand in a
store or bitcast, a union-bitcast verifier error, a segfault, once a build
that ran until it was killed), as C6's use-after-free inside the compiler
did. Bounds-checked `List` indexing reaches it without any visible
`Optional`: `check_bounds` builds an `Optional[SourceLocation]` for its
`location` argument, so `-D ASSERT=none` makes those cases build. Every
variant builds and runs correctly on the lab's 1.2 builds; which patch fixes
it is not isolated. Crashers c06 and c07; report draft
[04](../upstream-reports/04-optional-before-first-await-crashes.md).

Reduced by elimination: indexing only before the `__await` crashes, only
after it does not; an unchecked pointer write does not; a `debug_assert` with
a formatted message or `location=call_location()` does not; the same assert
with `location=Optional[SourceLocation](None).or_else(call_location())`
(what `check_bounds` passes) does; and finally the `Optional` alone, with no
assert, does.

## C14. A coroutine reads a stack slot of an earlier resume

Found 2026-10-25 when the ASAN lane started checking stack-use-after-return
(Linux's default; on macOS `detect_stack_use_after_return=1`): one of the
worker tests failed on both platforms. Indexing a `List` through a pointer
before a suspending loop and again inside it makes the second bounds check
reuse the first one's `Optional[SourceLocation]` temporary: the first state
stores the temporary's *stack address* into the frame, and a later resume
reads through it, into a stack frame that has returned. The output is right
(the dead bytes still hold `None`), so only ASAN shows it. Clean with
`-D ASSERT=none` or with the indexing in a `@no_inline` helper, which is what
the tests now do. Fixed the same evening by lab patch 0017, which keeps
such storage in the coroutine frame (validated here on macOS and Linux).
Probe p18 (own executor),
report draft [05](../upstream-reports/05-stack-temporary-read-after-resume.md)
(stdlib AsyncRT). The two bugs split by shape on the release compiler: with a
straight-line body the same indexing hits C13 instead.

## C15. `"\xHH"` in a Mojo string literal is a code point, not a byte

Mojo strings are UTF-8, so `"\xcf"` is U+00CF, encoded as two bytes:
`"\xcf\x21".byte_length()` is 3 on Mojo 1.2.0. Byte strings with values
below 0x80 (`"\x14\x03\x03..."`) are unaffected, which is why it went
unnoticed until the TLS HelloRetryRequest random (32 arbitrary bytes)
needed one. Bytes of 0x80 and above are now appended from integers
(2026-10-26).


## C16. Calls through a `var` argument are marked `tail`, so LLVM drops their stores

Found 2026-10-26 when OpenSSL's resumption ClientHello got a decode_error.
`_parse_extension(ext_type, var body: _Reader, mut ch)` (a
`TrivialRegisterPassable` reader of four fields) handled the
pre_shared_key extension with two `body.sub(2)` calls, a loop between
them. Built with optimization (the default), the second call worked on
stale values: `body` didn't advance and the returned reader had a position
from nowhere (29 in a 1592-byte message), so the binders were "missing". A
`print` of `body` just before the call showed the right values. `-O0`
builds are right; the lab's frozen `indirect19e` candidate fails like the
release.

The cause, from `--emit llvm` of probe p19: Mojo spills the `var` argument
into an alloca for the `mut self` calls and emits each of those calls as
`tail call ... sub(ptr %5, ...)`, passing that alloca. A `tail` marker
promises LLVM that the callee doesn't touch the caller's allocas, and
BasicAA relies on it: such a call neither reads nor writes `%5`. So the
store that initializes `%5` is dead to DSE, and values loaded from it may
be forwarded across the calls. With `sub` marked `@no_inline`, the
assembly passes `sp+64` to `sub` without ever storing the reader there
(garbage results); inlined, the second call sees the argument as it was on
entry. With the argument copied into a local first, the same calls are
plain `call`s and everything is right, which is the workaround now in
`messages.mojo` (`var body = extension`, the parameter borrowed);
`@always_inline` on the method also avoids it (no call left). Probe p19
(75 lines, stdlib only). Upstream it is modular/modular#7241
(`tail` calls passing caller allocas, reported for `stack_allocation`
pointers at `-O3`); this is a new, safe-code way to reach it, drafted as a
comment in [comments-on-existing-issues.md](../upstream-reports/comments-on-existing-issues.md).

Whether it shows depends on what LLVM can exploit: a hand-written function
of the same outline didn't fail, and in the reduced repro every one of the
other branches is needed.

**A second form, the same day.** A server-initiated KeyUpdate (for BoGo)
built its message in a local `Array` and computed the next traffic secret
into another, passing both as `Int(arr.unsafe_ptr())` to non-inlined
functions. Those calls were `tail` too, with the integer from `ptrtoint` of
the alloca as the argument, and the peer (BoGo's runner, then tlslite-ng)
couldn't decrypt what followed: the keys came out wrong. The same logic
with the message as a string constant and the secret in the session's
heap memory works. This pattern was all over the TLS code (it passes
buffers as addresses), so `toolchain/checks/tail_alloca_scan.py` (then in `tools/`) lists every `tail
call` whose arguments derive from a caller alloca (directly, through GEPs,
or as integers). It found 14 sites, all in `mojo_http/tls`, none in the
runtime or HTTP code; they're fixed (heap scratch space for the handshake's
temporaries, string constants for fixed records, static zeros for the key
schedule, the nonce helper inlined), and the `tail-scan` task fails if one
comes back, with probe p19 as its negative control. Tests passed with most
of them in place: LLVM exploited only some, which is what makes a guard
necessary.

Keeping the owners alive doesn't neutralise this. R3's `_ = x^` after the
call keeps a value from being destroyed early, but the `tail` marker is
still there, and LLVM may still drop the stores into the buffer. The
server-initiated KeyUpdate had `_ = msg^` and `_ = next^` after its calls
and still produced wrong keys.

**Fixed in the lab's compiler (2026-10-26).** The lab's patch 0020 stops
the front end from marking ordinary direct and indirect calls `tail` at
all (its origin-based check was the unsound part), leaving coroutine
`musttail` transfers and LLVM's own tail-call inference. With that frozen
candidate, `pixi run test-candidate` passes all 16 test files and p19
prints OK. The release still needs the workarounds and the guard.

## C17. A field store after a `mut self` call lands on a dead stack slot

Found by the http-mojo lab on 2026-10-26: its HelloRetryRequest check
(fields the second ClientHello must keep) compared no extensions at all at
-O3. It reproduces on the Mojo 1.2.0 release at the default optimization
level, and on the lab's 20-patch candidate. The shape (probe p20,
stdlib-only):

    var r = Reader(msg, 0, 1 << 16)    # TrivialRegisterPassable, 4 fields
    var n = r.u16()                    # mut self: by value, written back
    r.end = r.pos + n                  # field store
    while r.pos < r.end:               # never runs
        ...
        _ = r.sub(2)                   # mut self, returns a Reader

`--emit llvm` shows the cause: right after `u16`'s result is stored back
into the reader's alloca, Mojo emits `llvm.lifetime.end` for that alloca,
and the field store, the loop condition's loads and `sub(ptr ...)` all come
after it with no new `lifetime.start`. To LLVM those are accesses to a dead
object, so the loads fold to anything. Each part matters: without
`TrivialRegisterPassable`, without the `sub` call in the loop, with a
`sub` that reads only a u16, or with `r = Reader(...)` instead of the field
store, the markers are right. `-O0` is right.

Our code has no such site: `toolchain/checks/lifetime_scan.py` (then in `tools/`; a forward
may-analysis over each function's blocks: any load, store or call through
an alloca, or a pointer derived from it, while that alloca may be past its
lifetime.end) finds none in the IR of the examples, the BoGo shim, the
HTTP/2 test server or any test program, out of ~52,000 lifetime markers;
our `hello_retry_digest` takes the extension list with `r.sub(2)` instead
of narrowing a reader by hand. the `tail-scan` task now runs it too, with
p20 as its negative control.

It is wider than the lab's shape. Probe p21 has five more: the reader as a
field of a register-passable owner, two field stores in a row, a field
store in one branch of an `if`, and a field store inside the loop (which
then never ends) all break on the release at the default level and `-O3`;
only a reader inside a `Movable` owner (one with a `List`) is right. The
scan flags exactly those four functions and not the fifth.

**Fixed in the lab's compiler (2026-10-26).** Patch 0021 (in
`CheckLifetimes.cpp`): when only part of a trivial aggregate dies, because
a later field store replaces it, the compiler counted that as the whole
value's death and ended its storage. Now it ends the storage only when
every field is dead. With the 23-patch candidate (`c17c18-mac3-frozen-f40ea9cf`)
p20 and all five p21 functions are right at `-O0` to `-O3`, and the scan of
p21's IR finds nothing. The release still needs the guard.

## C18. Lab compilers at `-O0`: an initializer frees a pointer never allocated

Found 2026-10-26 running the suite at `-O0` on the lab's 20-patch candidate:
14 of 16 test files pass, and both HTTP/2 ones abort in tcmalloc ("Attempt to
free invalid pointer") while `HpackTables.__init__` runs. Reduced to
`probes/repros/r02_init_nested_loop_O0.mojo` (43 lines, stdlib only): an
`out self` initializer fills one `List` field from a `for` loop with a
`while` inside it that reads another field, then initializes a later
`List` field. Each of those parts is needed. Every lab snapshot on Mojo 1.2
fails it at `-O0`, from `mojo12-frozen-4280c28f` to
`tail20-mac2-frozen-c7bf1d7e`; the same snapshots are right at the default
level, `-O1`, `-O2` and `-O3`, and the Mojo 1.2.0 release is right at `-O0`.
So it comes from the lab's source build or its early patches, not from
patch 0020. Our code needs no change (we build at the default level).

**Fixed in the lab's compiler (2026-10-26).** In an initializer, `self`
counts as wholly live on entry, so a use of one field could be widened
into a use of all of them; in a loop that made the compiler destroy the
later `List` field, not yet initialized, on the loop's exit. Patch 0022
keeps such a use to its field. Patch 0023 also starts the storage
lifetime of a register-passable initializer's local `self` before its
first field store, which `-O0` IR lacked. With the 23-patch candidate,
`MOJO_FLAGS=-O0 pixi run test-candidate` passes all 16 test files.

## C19. A generic call of an async method with a register-passable associated-type argument

Found 2026-11-03 building dependency cleanup (`AsyncCleanup`), on the Mojo
1.2.0 release. A trait's `__async` method takes a parameter of the trait's
associated type (`value: Self.Out`), and generic code calls it
(`H.finish(value)` with `H: Hook`). When the conforming type's `Out` is
register-passable (`Int`, `Bool`), the build fails. The message depends on
the awaits in the method's body: a compiler crash with the runtime's
`sleep_ms`; with an awaitable of the request context
(`Context.sleep_ms`), "cannot guarantee tail call due to mismatched return
types" (`musttail call void`) and "failed to lower module to LLVM IR"; with
a single-suspension variant of that awaitable, "operand #3 does not
dominate this use". Calling the same method directly, not through the trait,
builds; so does `Out = String`, or a struct that isn't register-passable.
The generic caller passes the borrowed value by address, while the
register-passable conformance takes it by value, and the coroutine's thunk
between the two doesn't lower.

Reduced to `probes/crashers/c13_async_witness_register_arg.mojo`. A `ref`
parameter in both the trait and the conformance (`ref value: Self.Out`,
`ref value: Int`) builds and runs right (that file with both changed prints
`c13 42 0`). With `ref` in the trait only, it fails as before. So
mojo_http.api's `AsyncCleanup.cleanup` takes `ref value: Self.Out`, and
its documentation asks conformances to write `ref` too.

## C20. An intrinsic the target lacks crashes the build, with no diagnostic

Found 2026-11-03 on the Mojo 1.2.0 release, in Linux under OrbStack on
Apple silicon. `llvm_intrinsic["llvm.aarch64.crc32x", UInt32](...)` in a
build whose target doesn't have the `crc` feature stops with "LLVM ERROR:
Cannot select: intrinsic %llvm.aarch64.crc32x" and a segmentation fault,
naming only the function it was selecting. The VM's CPU has the
instructions (`crc32` in `/proc/cpuinfo`), but the compiler doesn't
recognise the host there and builds for a generic ARMv8 target, where the
feature is optional and off; `--target-cpu neoverse-n1` turns it on, as
the macOS default does. To reproduce:

```mojo
from std.sys import argv, llvm_intrinsic

def main():
    var x = UInt32(len(argv()))  # not a constant, which would be folded
    print(llvm_intrinsic["llvm.aarch64.crc32b", UInt32](x, x))
```

built with `mojo build --target-cpu generic` on ARM64 (macOS too). The architecture
alone (`CompilationTarget.is_arm()`) isn't enough to guard such a call:
`mojo_http/compress/crc32.mojo` checks
`CompilationTarget._has_feature["crc"]()` and otherwise uses tables.
