# Comments for existing upstream issues

Short additions where this project has a reproduction or a patch that the
issue doesn't.

## modular/modular#7368 (awaited coroutine that suspends twice resumes at its first suspension forever)

> Independent reproduction, without AsyncRT: a root awaiting a `@no_inline`
> child that awaits another `@no_inline` child loops forever the same way
> (`https://github.com/drobertson-dev/mojo-http/blob/main/probes/p08_nested_noinline_loop.mojo`; still on Mojo 1.2.0).
>
> Your diagnosis matches what we found: the hot resume function never stores
> the next state before re-suspending. A local patch that stores each
> suspension's state in the hot resume, as `createColdResume` and
> `createHotRamp` already do, fixes it:
> `https://github.com/drobertson-dev/mojo-http/blob/main/toolchain/patches/mojo-1.2/0002-save-hot-resume-state.patch`
> (FileCheck test: `0003-hot-resume-state-test.patch`). A follow-up in the
> same series, `0008-preserve-hot-ramp-site-ids.patch`, was needed when the
> hot ramp is sliced: it must keep the complete function's suspension IDs, or
> a branch can resume at the wrong site.

## modular/modular#7257 (`pop.cast_from_builtin` crash when a raising coroutine awaits a small raising coroutine)

> Still reproduces on Mojo 1.2.0 (2016d0cd). A smaller variant: the awaited
> helper is `@always_inline`, never suspends, and the outer root is driven by
> a custom executor rather than AsyncRT; same error at the default
> optimization level
> (`https://github.com/drobertson-dev/mojo-http/blob/main/probes/crashers/c03_await_raising_helper.mojo`). So it doesn't
> depend on AsyncRT, on a suspension inside the helper, or on inlining
> decisions.

## modular/modular#7361 (crash when a raising coroutine awaits one that can raise or return before its first suspend)

> The `musttail` failure doesn't need `raises`. A non-raising `@no_inline`
> child that can complete without suspending is enough, on 1.1.0 and 1.2.0:
>
> ```mojo
> from std.builtin._coroutine import _coro_resume_fn
>
>
> @no_inline
> __async def child_sync(x: Int) -> Int:
>     return x + 1
>
>
> __async def parent(n: Int) -> Int:
>     return __await child_sync(n)
>
>
> def main():
>     var result = 0
>     var coro = parent(41)
>     coro._set_result_slot(Pointer(to=result))
>     coro._set_noop_callback()
>     _coro_resume_fn(coro._handle)
>     coro^._unsafe_force_deinit()
>     print(result)  # expect 42
> ```
>
> The hot ramp returns the frame pointer but `musttail`-calls the parent's
> void resume, and simply dropping `musttail` would let the parent resume
> before its child handle is stored. A local patch that detects functions
> with a return reachable before a direct suspension and starts those
> through the cold create + resume path (frame, result slots and parent
> continuation published first) fixes the non-raising case; the repro prints
> 42: `https://github.com/drobertson-dev/mojo-http/blob/main/toolchain/patches/mojo-1.2/0012-publish-immediate-child-before-resume.patch`.
> We have not tested it on the raising case in this issue.

## modular/modular#6527 (`--no-optimization` crash on `for` + `await`)

> The same `'pop.store' op failed to verify that pointer element type` also
> happens at the default optimization level, without a `for` loop: an inline
> awaitable with a suspending wait loop that returns early, whose result
> struct holds an `Optional`, awaited in a loop
> (`https://github.com/drobertson-dev/mojo-http/blob/main/probes/crashers/c05_optional_result_wait_loop.mojo`; Mojo
> 1.1.0 and 1.2.0; with an `Int` result it compiles). There the store is an
> index through a `ui8` frame pointer, so it looks like the same family of
> frame-slot type mismatch.
>
> A patch series that stores each spilled result in its own slot
> (`https://github.com/drobertson-dev/mojo-http/blob/main/toolchain/patches/mojo-1.2/0005-store-all-spilled-results.patch`)
> makes that O3 repro compile and run correctly. It does not fix every
> `-O0` case: a larger lifetime suite still fails at `-O0`/`-O2` with an
> empty struct stored through a `scalar<index>` pointer, which is the exact
> message in this issue.

## modular/modular#7249 (`enqueue_copy`/`enqueue_function` directly inside an `async def` crashes the compiler)

> Possibly not specific to `DeviceContext`: on Mojo 1.2.0 the same
> `parsed use-list orders were invalid` crash (or, depending on the run,
> `failed to lower module to LLVM IR` / `'pop.pointer.bitcast' has a null
> operand`) happens with nothing but an `Optional[Int]` used before the
> first `__await`, on CPU, with the stdlib AsyncRT:
>
> ```mojo
> __async def run(n: Int) -> Int:
>     var v = Optional[Int](None).or_else(n)
>     var t = __await create_task(one())
>     return t + v
> ```
>
> Bounds-checked indexing hits it too, since `check_bounds` builds an
> `Optional[SourceLocation]`. As in your workaround, it builds when the
> `Optional` is used after the first `__await` or inside a `@no_inline`
> helper. If `enqueue_copy`/`enqueue_function` build an `Optional` argument
> or bounds-check, `-D ASSERT=none` might also make your repro build (for
> the `List` case it does). Details:
> `https://github.com/drobertson-dev/mojo-http/blob/main/docs/upstream-reports/04-optional-before-first-await-crashes/README.md`.


## modular/modular#7241 (pointer from `stack_allocation` passed to an out-of-line call is emitted as `tail call`)

> Another way to reach this, with no `stack_allocation` and at the default
> optimization level: `mut self` method calls on a `var` argument. The
> front end spills the argument into an alloca and passes it as `self`,
> with each call marked `tail`:
>
> ```llvm
> store { i64, i64, i64, i1 } %1, ptr %5, align 8
> %60 = tail call { i64, i64, i64, i1 } @"...Reader::sub(...)"(ptr %5, i64 2)
> ...
> %117 = tail call { i64, i64, i64, i1 } @"...Reader::sub(...)"(ptr %5, i64 2)
> ```
>
> Built with plain `mojo build`, the second call sees the argument as it was
> on entry; with the method `@no_inline`, the arm64 code passes `sp+64`
> without ever storing the argument there. `-O0` is correct. Copying the
> argument into a local first (`arg: Reader` borrowed, then
> `var body = arg`) makes the same calls plain `call`s and the output
> right. 75-line repro, standard library only, Mojo 1.2.0 (2016d0cd), macOS
> and Linux arm64: `https://github.com/drobertson-dev/mojo-http/blob/main/docs/upstream-reports/issue-7241-stack-pointer-passed-in-a-tail-call/var_arg_tail_call.mojo`
> (prints `binders end 0` instead of 46). Found in a TLS ClientHello
> parser, where a real client's pre_shared_key extension lost its binders.
>
> The same holds when a stack buffer's address reaches the callee as an
> integer (`ptrtoint` of the alloca, e.g. `Int(array.unsafe_ptr())` passed
> to an FFI wrapper): the call is still marked `tail`. In our TLS code that
> produced wrong KeyUpdate keys. A scan of the unoptimized IR for `tail
> call`s whose arguments derive from an alloca (through GEPs and casts)
> found 14 such sites in about 3,000 lines of TLS code.
