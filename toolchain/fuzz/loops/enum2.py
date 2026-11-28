#!/usr/bin/env python3
"""Second change: enumerate exit tests (4 predicates x operand order x break branch x direction x step x bounds x unroll
attribute) and compare the loop with what the pipelines make of it, pass for pass."""
import sys, os, itertools, subprocess, collections
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import interp
B = os.environ.get('KGEN_OPT', os.path.join(os.path.dirname(os.path.abspath(__file__)), '../../../build/toolchain/work/modular-1.2/bazel-bin/Mojo/tools/kgen-opt/kgen-opt'))
PIPES = {
  'raise+lower': 'builtin.module(kgen.func(raise-for-loops, lower-loops))',
  'raise+unroll+canon+lower': 'builtin.module(kgen.func(raise-for-loops, loop-unrolling, canonicalize, lower-loops))',
  'raise+unroll(O4)+canon+lower': 'builtin.module(kgen.func(raise-for-loops, loop-unrolling{optimization-level=4}, canonicalize, lower-loops))',
  'raise+unroll(O0)+lower': 'builtin.module(kgen.func(raise-for-loops, loop-unrolling{optimization-level=0}, lower-loops))',
}
INITS = [-2, 0, 1, 5, 7]
BOUNDS = [-2, 0, 1, 2, 5, 6, 7, 'n']
STEPS = [1, 2, 3, -1, -2, 0]
OPS = ['add', 'sub']
ATTRS = ['', ' {unrollLevel = #hlcf<unroll_level full>}', ' {unrollLevel = #hlcf<unroll_level 2>}', ' {unrollLevel = #hlcf<unroll_level 3>}']
NVALS = [-2, 0, 1, 2, 5, 6, 7]

def func_index(name, init, bound, step, op, pred, order, brk, attr):
    b = '%n' if bound == 'n' else '%cb'
    ops = f'%i, {b}' if order == 0 else f'{b}, %i'
    ex = ['kgen.call @e(%i, %a) : (index, index) -> ()', 'hlcf.break %i, %a : index, index']
    go = ['hlcf.yield']
    th, el = (ex, go) if brk == 'then' else (go, ex)
    L = [f'kgen.func @{name}(%n: index) -> index {{',
         f'  %ci = index.constant {init}',
         f'  %cb = index.constant {bound if bound != "n" else 0}',
         f'  %cs = index.constant {step}',
         f'  %c0 = index.constant 0',
         f'  %r:2 = hlcf.loop (%i = %ci : index, %a = %c0 : index) -> (index, index) {{',
         f'    %t = index.cmp {pred}({ops})',
         f'    %c = pop.cast_from_builtin %t : i1 to !kgen.scalar<bool>',
         f'    hlcf.if %c {{'] + ['      ' + x for x in th] + ['    } else {'] + ['      ' + x for x in el] + ['    }',
         f'    kgen.call @f(%i, %a) : (index, index) -> ()',
         f'    %na = index.add %a, %i',
         f'    %ni = index.{op} %i, %cs',
         f'    hlcf.continue %ni, %na : index, index',
         '  }' + attr,
         f'  kgen.call @sink(%r#0, %r#1) : (index, index) -> ()',
         f'  hlcf.return %r#1 : index',
         '}']
    return '\n'.join(L) + '\n'

def func_pop(name, init, bound, step, op, pred, order, brk, attr):
    T = '!kgen.scalar<index>'
    p = {'slt': 'lt', 'sle': 'le', 'sgt': 'gt', 'sge': 'ge'}[pred]
    b = '%n' if bound == 'n' else '%cb'
    ops = f'%i, {b}' if order == 0 else f'{b}, %i'
    ex = [f'kgen.call @e(%i, %a) : ({T}, {T}) -> ()', f'hlcf.break %i, %a : {T}, {T}']
    go = ['hlcf.yield']
    th, el = (ex, go) if brk == 'then' else (go, ex)
    L = [f'kgen.func @{name}(%n: {T}) -> {T} {{',
         f'  %ci = kgen.param.constant: scalar<index> = <{init}>',
         f'  %cb = kgen.param.constant: scalar<index> = <{bound if bound != "n" else 0}>',
         f'  %cs = kgen.param.constant: scalar<index> = <{step}>',
         f'  %c0 = kgen.param.constant: scalar<index> = <0>',
         f'  %r:2 = hlcf.loop (%i = %ci : {T}, %a = %c0 : {T}) -> ({T}, {T}) {{',
         f'    %c = pop.cmp {p}({ops}) : <1, index>',
         f'    hlcf.if %c {{'] + ['      ' + x for x in th] + ['    } else {'] + ['      ' + x for x in el] + ['    }',
         f'    kgen.call @f(%i, %a) : ({T}, {T}) -> ()',
         f'    %na = pop.add %a, %i : {T}',
         f'    %ni = pop.{op} %i, %cs : {T}',
         f'    hlcf.continue %ni, %na : {T}, {T}',
         '  }' + attr,
         f'  kgen.call @sink(%r#0, %r#1) : ({T}, {T}) -> ()',
         f'  hlcf.return %r#1 : {T}',
         '}']
    return '\n'.join(L) + '\n'

def run_tool(path, pipe):
    p = subprocess.run([B, path, '-pass-pipeline=' + pipe], capture_output=True, text=True)
    err = '\n'.join(l for l in p.stderr.split('\n') if 'Crashpad' not in l)
    return p.returncode, p.stdout, err

LIMIT = 700
def behave(funcs, name, bound):
    out = []
    for n in (NVALS if bound == 'n' else [0]):
        res, trace, mem = interp.run_func(funcs, name, [n], None, limit=LIMIT)
        out.append((n, res, trace))
    return out

def main(kind, workdir):
    mk = func_index if kind == 'index' else func_pop
    combos = list(itertools.product(INITS, BOUNDS, STEPS, OPS, ['slt', 'sle', 'sgt', 'sge'], [0, 1], ['else', 'then'], range(len(ATTRS))))
    if kind == 'pop': combos = [c for c in combos if c[7] == 0]
    print(kind, 'combinations:', len(combos), flush=True)
    stats = collections.Counter(); problems = 0
    bs = 400
    for start in range(0, len(combos), bs):
        chunk = combos[start:start + bs]
        names = [f'f{start + k}' for k in range(len(chunk))]
        text = '\n'.join(mk(nm, c[0], c[1], c[2], c[3], c[4], c[5], c[6], ATTRS[c[7]]) for nm, c in zip(names, chunk))
        path = os.path.join(workdir, f'enum_{kind}_{start}.mlir')
        open(path, 'w').write(text)
        orig = interp.parse_module(text)
        base = {nm: behave(orig, nm, c[1]) for nm, c in zip(names, chunk)}
        rc, raised, err = run_tool(path, 'builtin.module(kgen.func(raise-for-loops))')
        stats['raised'] += raised.count('hlcf.for [')
        for pname, pipe in PIPES.items():
            rc, out, err = run_tool(path, pipe)
            if rc != 0:
                problems += 1; print('TOOLFAIL', kind, pname, path, err[:500], flush=True); continue
            new = interp.parse_module(out)
            stats[pname + ' loops left'] += out.count('hlcf.loop')
            for nm, c in zip(names, chunk):
                nb = behave(new, nm, c[1])
                for (n, r1, t1), (_, r2, t2) in zip(base[nm], nb):
                    if r1[0] == 'steplimit':
                        stats['orig-nonterminating runs'] += 1
                        k = min(len(t1), len(t2))
                        if r2[0] != 'steplimit' or t1[:k] != t2[:k]:
                            problems += 1; print('MISMATCH(nonterm)', kind, pname, nm, c, 'n=', n, r1, len(t1), r2, len(t2), t2[-3:], flush=True)
                        continue
                    stats['terminating runs'] += 1
                    if (r1, t1) != (r2, t2):
                        problems += 1
                        print('MISMATCH', kind, pname, nm, c, 'n=', n, 'orig', r1, len(t1), t1[-2:], 'new', r2, len(t2), t2[-2:], flush=True)
    print(kind, 'done; problems:', problems, dict(stats), flush=True)

if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])
