# [BUG] A counted loop unrolled by a factor repeats passes when its test includes the bound

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present (by reading); its nightly 1.4.0.dev2026122109: present (by reading). Not on Modular's tracker.

**Fix:** [0035-keep-loop-exit-effects.patch](0035-keep-loop-exit-effects.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

```mlir
kgen.func @five_passes() -> index {
  %idx0 = index.constant 0
  %idx1 = index.constant 1
  %idx4 = index.constant 4
  %0 = hlcf.for [%idx0 to %idx4 step %idx1 sle add]  (%arg0 = %idx0 : index, %arg1 = %idx0: index) -> index {
    %1 = index.add %arg0, %idx1
    kgen.call @foo(%1) : (index) -> ()
    hlcf.for.yield [induction_var (%1 : index)] [retvals (%1: index)] [iterargs ()]
  } <unrollLevel = #hlcf<unroll_level 3>>
  hlcf.return %0 : index
}
```

The loop runs with its variable at 0, 1, 2, 3 and 4: five passes, five
calls of `@foo`. `loop-unrolling` lays three passes out in the body of a
new loop and the two that are left after it:

```mlir
%0 = hlcf.for [%idx0 to %idx3 step %idx3 sle add] (...) -> index {
  ; three passes
}
kgen.call @foo(%idx4) : (index) -> ()
kgen.call @foo(%idx5) : (index) -> ()
```

The new loop's bound, 3, is where the passes that are left begin, and its
test is the old loop's `sle`: it passes at 0 and at 3. Six passes are made
there and two after: eight calls of `@foo`.

**The likely cause.** `unrollForLoopN` (`LoopUnrolling.cpp`) gives the new
loop the first value it must not reach as its bound, and the old loop's
predicate. With `slt` or `sgt` that is right; with `sle` or `sge` the new
loop makes one group of passes too many.

The test `@unroll_factor_inclusive_cmp` in `loop-unrolling.mlir` expects
the `sle`.

This project's patch 0035 gives the new loop the strict predicate (`slt`
for `sle`, `sgt` for `sge`).

### Expected behavior

The new loop is `hlcf.for [%idx0 to %idx3 step %idx3 slt add]`: three
passes there and two after.

### Steps to reproduce

With `kgen-opt` from a build of the source tree:

```sh
kgen-opt five_passes.mlir -pass-pipeline='builtin.module(kgen.func(loop-unrolling, canonicalize))'
```

### System information

Mojo 1.3.0 (`mojo/v1.3.0`, 10bc34d0), Linux x86-64.
