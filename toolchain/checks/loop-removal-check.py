#!/usr/bin/env python3
"""No loop that never ends is erased.

The canonicalizer erases a for-loop whose body has no effect. That is right
only if the loop ends: a for-loop is lowered to a loop that tests its
variable and steps it with wrapping arithmetic, and such a loop can go on for
ever (`i <= n` with `n` the largest value; a step of two over an odd bound).

This writes for-loops without effect, has them canonicalized, and checks
every one that was erased against the answer worked out here:

- an 8-bit variable with a constant step and bounds that are arguments:
  every step, test and direction (2,048 loops); an erased loop must end for
  every pair of bounds;
- an 8-bit variable with constant bounds at and near the edges;
- a 64-bit builtin `index` variable with constant bounds at and near the
  edges (these have a count when they end without wrapping).

The answer comes from a closed form (which values the variable takes, and
whether the test fails at one of them); the closed form is itself checked
against running every 4-bit loop.

    loop-removal-check.py KGEN_OPT WORK_DIR
"""
import itertools
import os
import subprocess
import sys

PREDS = ('slt', 'sle', 'sgt', 'sge')
OPS = ('add', 'sub')


def signed(x, w):
    x &= (1 << w) - 1
    return x - (1 << w) if x >> (w - 1) else x


def test(pred, i, ub):
    return {'slt': i < ub, 'sle': i <= ub, 'sgt': i > ub, 'sge': i >= ub}[pred]


def ends(lb, ub, step, pred, op, w):
    """Whether `i = lb; while test(i, ub): i = i +/- step` ends, in w bits."""
    d = (step if op == 'add' else -step) & ((1 << w) - 1)
    if d == 0:
        return not test(pred, lb, ub)
    g = d & -d                      # the variable takes every value lb + k*g
    lo, hi = -(1 << (w - 1)), (1 << (w - 1)) - 1
    top = hi - ((hi - lb) % g)      # the largest of them
    bottom = lo + ((lb - lo) % g)   # the smallest
    return {'slt': top >= ub, 'sle': top > ub, 'sgt': bottom <= ub, 'sge': bottom < ub}[pred]


def runs_to_end(lb, ub, step, pred, op, w):
    """The same by running it: the variable has 2**w values, so a loop that
    has not ended after that many passes is in a cycle."""
    i = lb
    for _ in range((1 << w) + 1):
        if not test(pred, i, ub):
            return True
        i = signed(i + step if op == 'add' else i - step, w)
    return False


def check_closed_form():
    w = 4
    r = range(-(1 << (w - 1)), 1 << (w - 1))
    n = 0
    for lb, ub, step, pred, op in itertools.product(r, r, r, PREDS, OPS):
        assert ends(lb, ub, step, pred, op, w) == runs_to_end(lb, ub, step, pred, op, w), (lb, ub, step, pred, op)
        n += 1
    return n


def const(name, value, ty):
    if ty == 'index':
        return f'  %{name} = index.constant {value}\n'
    return f'  %{name} = kgen.param.constant: scalar<{ty}> = <{value}>\n'


def function(name, lb, ub, step, pred, op, ty):
    """lb and ub are numbers, or None for an argument."""
    t = 'index' if ty == 'index' else f'!kgen.scalar<{ty}>'
    args = ', '.join(f'%{a}: {t}' for a, v in (('lb', lb), ('ub', ub)) if v is None)
    out = f'kgen.func @{name}({args}) {{\n'
    if lb is not None:
        out += const('lb', lb, ty)
    if ub is not None:
        out += const('ub', ub, ty)
    out += const('st', step, ty)
    suffix = '' if ty == 'index' else f' : {t}'
    out += f'  hlcf.for [%lb to %ub step %st{suffix} {pred} {op}] (%i = %lb : {t}) {{\n'
    if ty == 'index':
        out += f'    %n = index.{op} %i, %st\n'
    else:
        out += f'    %n = pop.{op} %i, %st : {t}\n'
    out += f'    hlcf.for.yield [induction_var (%n : {t})] [retvals ()] [iterargs ()]\n  }}\n'
    out += '  kgen.call @after() : () -> ()\n  hlcf.return\n}\n'
    return out


def erased(opt, path, names):
    r = subprocess.run([opt, path, '-canonicalize', '-allow-unregistered-dialect'], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit('kgen-opt failed on ' + path + ':\n' + r.stderr[-2000:])
    kept, current = set(), None
    for line in r.stdout.split('\n'):
        s = line.strip()
        if s.startswith('kgen.func @'):
            current = s[len('kgen.func @'):].split('(')[0]
        elif 'hlcf.for [' in s:
            kept.add(current)
    return [n for n in names if n not in kept]


def main():
    opt, work = sys.argv[1], sys.argv[2]
    os.makedirs(work, exist_ok=True)
    print('closed form agrees with running', check_closed_form(), '4-bit loops', flush=True)
    bad = 0

    # 8 bits, bounds unknown: erased only if the loop ends for every pair.
    w = 8
    r8 = range(-128, 128)
    cases = {}
    for k, (step, pred, op) in enumerate(itertools.product(r8, PREDS, OPS)):
        cases[f'v{k}'] = (step, pred, op)
    path = os.path.join(work, 'unknown-bounds.mlir')
    with open(path, 'w') as f:
        f.write(''.join(function(n, None, None, *c, 'si8') for n, c in cases.items()))
    gone = erased(opt, path, list(cases))
    could = 0
    for n, (step, pred, op) in cases.items():
        always = all(ends(lb, ub, step, pred, op, w) for lb in r8 for ub in r8)
        could += always
        if n in gone and not always:
            bad += 1
            print('ERASED, MAY NEVER END:', 'si8 step', step, pred, op)
    print(f'unknown bounds, 8 bits: {len(cases)} loops, {len(gone)} erased, {could} end whatever the bounds', flush=True)

    # Constant bounds at the edges, 8 bits and 64.
    for ty, w in (('si8', 8), ('index', 64)):
        lo, hi = -(1 << (w - 1)), (1 << (w - 1)) - 1
        edge = [lo, lo + 1, lo + 2, -3, -2, -1, 0, 1, 2, 3, hi - 2, hi - 1, hi]
        steps = [1, -1, 2, -2, 3, -3, 4, -4, 0, lo, hi, hi - 1]
        cases = {}
        for k, c in enumerate(itertools.product(edge, edge, steps, PREDS, OPS)):
            cases[f'c{k}'] = c
        path = os.path.join(work, f'constant-bounds-{ty}.mlir')
        with open(path, 'w') as f:
            f.write(''.join(function(n, *c, ty) for n, c in cases.items()))
        gone = set(erased(opt, path, list(cases)))
        end = 0
        for n, (lb, ub, step, pred, op) in cases.items():
            e = ends(lb, ub, step, pred, op, w)
            if w == 8:
                assert e == runs_to_end(lb, ub, step, pred, op, w)
            end += e
            if n in gone and not e:
                bad += 1
                print('ERASED, NEVER ENDS:', ty, lb, ub, step, pred, op)
        print(f'constant bounds, {w} bits: {len(cases)} loops, {len(gone)} erased, {end} end', flush=True)

    if bad:
        sys.exit(f'FAIL loop removal: {bad} loops erased that do not end')
    print('PASS loop removal: no loop that never ends is erased')


if __name__ == '__main__':
    main()
