# [BUG] A `comptime if` arm that ends in `continue`, inside a run-time `if` in a `comptime for`, crashes the compiler

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. Not on Modular's tracker. The second program fails in some builds only: it is built twelve times, each from an empty cache.

**Reproduction:** [comptime_if_jump_crash.mojo](comptime_if_jump_crash.mojo), [comptime_if_jump_build_error.mojo](comptime_if_jump_build_error.mojo) · **Fix:** [0068-comptime-for-jumps-say-which-loop-they-pass-over.patch](0068-comptime-for-jumps-say-which-loop-they-pass-over.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

`mojo build` ends with a segmentation fault at the default level (and at
`-O1`, `-O2`, `-O3`; it builds at `-O0`):

```mojo
@no_inline
def f(m: Int) -> Int:
    var h = m
    comptime for i in range(2):
        if m < 5:
            comptime if i == 0:
                h += 10
                continue
            comptime if i == 1:
                continue
        h += 100
    return h
```

The stack is in `HLCF::BreakOp::create`, called from the walk that
completes one pass of a `hlcf.comptime.for` in
`Elaborator::processComptimeForOp`.

**The likely cause.** When the arm a `hlcf.comptime.if` takes ends in a
control-flow terminator, `processComptimeIfOp` splices the arm into the
parent block, splits the block after the terminator, and drops the uses of
the `hlcf.comptime.if`'s results (`dropAllDefinedValueUses`). The split-off
block is unreachable and is erased in `finalizeInstance`. Until then it is
still in the region, and where it holds a `hlcf.comptime.for.continue` (the
second `comptime if` above) whose operand was one of those results, the
completion walk of the loop's pass rewrites that jump into a `hlcf.break`
with a null operand. At `-O0` the loop carries no values, so the jump has no
operand.

The same block is still on the elaborator's list of operations to
process: a `comptime for` or a `comptime if` in it, under a run-time `if`
or `try`, is expanded with a null operand and crashes in `replaceArgs` or
in `replaceAllUsesWith` (second function in the reproduction).

**The same fault as a build error that comes and goes.** Where the code cut
off sits in a method of a parametric struct, the build can instead end with

```
error: 'kgen.param.apply' op cannot reference generator with input
parameters from within a concrete 'kgen.func'
```

at `-O0`, in some builds and not in others: the second reproduction failed
in 4 of 12 builds on 1.2.0 and in 3 of 12 on the nightly, each build started
with an empty cache (`MODULAR_CACHE_DIR` set to a new directory), and
printed the right answer in the others. Its shape is a `finally` clause that
holds two `comptime if ...: continue` in a row.

This project's patch 0068 erases the code after the `hlcf.comptime.if` at
that point instead of splitting it off: it is taken off every work item's
list and out of the parameter graph first. With it the second reproduction
built in 12 of 12.

### Expected behavior

The first builds and prints `11 207`, then `100113 100112`. The second
builds every time and prints `112`.

### Steps to reproduce

```sh
mojo build comptime_if_jump_crash.mojo
```

```sh
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  MODULAR_CACHE_DIR=$(mktemp -d) mojo build -O0 \
    comptime_if_jump_build_error.mojo || echo failed
done
```

### System information

Mojo 1.2.0 and the nightlies 1.3.0.dev2026113005 and 1.3.0.dev2026120405, Linux
x86-64.
