#!/usr/bin/env python3
"""Count the passes of every counted loop the raise pass may meet.

Writes one loop for each exit test (`<`, `<=`, `>`, `>=`, the bound on either
side, the break in either branch), step (1, 2, 3, up or down), start and bound,
all constant, and has `kgen-opt` raise and fully unroll them. The body calls
left must be the passes the loop makes; a loop that never ends must stay a
loop. A loop whose test is strict (`<`, `>`) must be raised and unrolled; one
whose test includes its bound (`<=`, `>=`) may be left a loop, which Mojo
1.3.0's raise pass does.

    loop-pass-counts.py KGEN_OPT OUT_DIR
"""
import itertools
import re
import subprocess
import sys

KO = sys.argv[1]
out_dir = sys.argv[2]
ops = {'slt': lambda a, b: a < b, 'sle': lambda a, b: a <= b, 'sgt': lambda a, b: a > b, 'sge': lambda a, b: a >= b}
CAP = 40
funcs, expect = [], {}
n = 0
for pred, bound_first, break_in_then, step, start, bound in itertools.product(
        ops, (False, True), (False, True), (1, 2, 3, -1, -2, -3), (0, 5), (-1, 0, 1, 3, 4, 5, 6, 9)):
    name = 'f%d' % n; n += 1
    i, passes = start, 0
    while passes <= CAP:
        cond = ops[pred](bound, i) if bound_first else ops[pred](i, bound)
        if cond == break_in_then:
            break
        passes += 1
        i += step
    expect[name] = (passes if passes <= CAP else None, pred, bound_first, break_in_then, step, start, bound)
    operands = '%b, %i' if bound_first else '%i, %b'
    branches = ('hlcf.if %c0 {\n      hlcf.break\n    } else {\n      hlcf.yield\n    }' if break_in_then
                else 'hlcf.if %c0 {\n      hlcf.yield\n    } else {\n      hlcf.break\n    }')
    stepop = 'index.add %i, %s' if step > 0 else 'index.sub %i, %s'
    funcs.append('''kgen.func @%s() {
  %%lo = index.constant %d
  %%b = index.constant %d
  %%s = index.constant %d
  hlcf.loop (%%i = %%lo : index) {
    %%0 = index.cmp %s(%s)
    %%c0 = pop.cast_from_builtin %%0 : i1 to !kgen.scalar<bool>
    %s
    kgen.call @foo(%%i) : (index) -> ()
    %%1 = %s
    hlcf.continue %%1 : index
  } <unrollLevel = #hlcf<unroll_level full>>
  hlcf.return
}''' % (name, start, bound, abs(step), pred, operands, branches, stepop))
src = out_dir + '/unroll_check.mlir'
open(src, 'w').write('\n\n'.join(funcs) + '\n')
r = subprocess.run([KO, src, "-pass-pipeline=builtin.module(kgen.func(raise-for-loops, loop-unrolling, canonicalize))"],
                   capture_output=True, text=True)
if r.returncode != 0:
    print('kgen-opt failed:', r.stderr[-2000:]); sys.exit(1)
open(out_dir + '/unroll_check.out', 'w').write(r.stdout)
bad = finite = infinite = raised = strict = strict_raised = 0
for m in re.finditer(r'kgen\.func @(f\d+)\(\) \{(.*?)\n  \}', r.stdout, re.S):
    name, body = m.group(1), m.group(2)
    want = expect[name]
    calls = body.count('kgen.call @foo')
    loop_left = 'hlcf.for' in body or 'hlcf.loop' in body
    if want[0] is None:
        infinite += 1
        if not loop_left:
            bad += 1; print('BAD', name, want, 'endless loop became', calls, 'calls')
    else:
        finite += 1
        is_strict = want[1] in ('slt', 'sgt')
        strict += is_strict
        strict_raised += is_strict and not loop_left
        if loop_left:
            # Not unrolled is correct but worth knowing: say which.
            if 'hlcf.loop' in body:
                pass
            else:
                bad += 1; print('BAD', name, want, 'a for-loop is left for a loop of', want[0], 'passes')
        else:
            raised += 1
            if calls != want[0]:
                bad += 1; print('BAD', name, want, 'calls', calls)
print('loops', len(expect), 'finite', finite, 'unrolled', raised, 'of them with a strict test',
      strict_raised, 'of', strict, 'endless', infinite, 'wrong', bad)
if bad or strict_raised != strict:
    sys.exit(1)
print('PASS loop pass counts')
