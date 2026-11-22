#!/usr/bin/env python3
"""Differential driver: original IR vs (raise-for-loops, lower-loops) output, on the interpreter."""
import subprocess, sys, os, itertools, random
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen, gen2, gen3, interp
GEN = gen

B = os.environ.get('KGEN_OPT', os.path.join(os.path.dirname(os.path.abspath(__file__)), '../../../build/toolchain/work/modular-1.2/bazel-bin/Mojo/tools/kgen-opt/kgen-opt'))
OLD = os.environ.get('KGEN_OPT_OLD', B)
PIPE = "builtin.module(kgen.func(raise-for-loops, lower-loops))"
PIPE2 = "builtin.module(kgen.func(raise-for-loops, raise-for-loops, lower-loops))"

def run_tool(binary, path, args):
    p = subprocess.run([binary, path] + args, capture_output=True, text=True)
    err = '\n'.join(l for l in p.stderr.split('\n') if 'Crashpad' not in l)
    return p.returncode, p.stdout, err

ARGSETS = [(n, m, g, h) for n in (-2, 0, 1, 2, 3, 6) for m in (0, 3) for g in (0, 1) for h in (0, 1)]

def behaviours(funcs, name, rng, limit=30000, skip=None):
    out = []
    for idx, (n, m, g, h) in enumerate(ARGSETS):
        if skip and skip[idx]:
            out.append(None); continue
        mem = {('ptr', 'p'): 11, ('ptr', 'q'): 5}
        res, trace, fmem = interp.run_func(funcs, name, [n, m, ('ptr', 'p'), ('ptr', 'q'), g, h], mem, limit=limit)
        canon = lambda v: 'stk' if isinstance(v, tuple) and len(v) == 2 and v[0] == 'ptr' and isinstance(v[1], int) else v
        trace = [tuple(canon(x) if not isinstance(x, tuple) or (len(x) == 2 and x[0] == 'ptr') else tuple(canon(y) for y in x) for x in ev) for ev in trace]
        fmem = {k: canon(v) for k, v in fmem.items() if not isinstance(k[1], int)}
        res = tuple(canon(x) if not isinstance(x, tuple) else tuple(canon(y) for y in x) for x in res)
        out.append((res, trace, fmem))
    return out

def check_batch(seeds, workdir, binary=B, pipe=PIPE):
    texts = {s: GEN.generate(s).replace('@f(', f'@f{s}(') for s in seeds}
    path = os.path.join(workdir, f'batch_{seeds[0]}.mlir')
    open(path, 'w').write('\n'.join(texts[s] for s in seeds))
    rc, out, err = run_tool(binary, path, ['-pass-pipeline=' + pipe])
    if rc != 0:
        if len(seeds) == 1:
            if 'To = M::HLCF::ForYieldOp' in err: return [('KNOWN-FORYIELD-CRASH', seeds[0])]
            return [('TOOLFAIL', seeds[0], err[:600])]
        res = []
        for s in seeds: res += check_batch([s], workdir, binary, pipe)
        return res
    rc2, raised, _ = run_tool(binary, path, ['-raise-for-loops'])
    nfor = raised.count('hlcf.for [')
    orig = interp.parse_module('\n'.join(texts[s] for s in seeds))
    new = interp.parse_module(out)
    results = [('STATS', nfor, raised.count('lit.try "try1"') + raised.count('lit.try "try2"'))]
    for s in seeds:
        name = f'f{s}'
        try:
            a = behaviours(orig, name, None)
        except Exception as e:
            results.append(('INTERP-ORIG-ERR', s, repr(e))); continue
        try:
            b = behaviours(new, name, None, limit=600000, skip=[x[0][0] in ('steplimit', 'undef') for x in a])
        except Exception as e:
            results.append(('INTERP-NEW-ERR', s, repr(e))); continue
        for args, x, y in zip(ARGSETS, a, b):
            if x[0][0] in ('steplimit', 'undef'): continue
            if x != y:
                results.append(('MISMATCH', s, args, x, y)); break
    return results

if __name__ == '__main__':
    lo, hi = int(sys.argv[1]), int(sys.argv[2])
    workdir = sys.argv[3] if len(sys.argv) > 3 else '.'
    pipe = PIPE2 if len(sys.argv) > 4 and 'twice' in sys.argv[4] else PIPE
    if len(sys.argv) > 4 and 'gen2' in sys.argv[4]: GEN = gen2
    if len(sys.argv) > 4 and 'gen3' in sys.argv[4]:
        GEN = gen3
        pipe = "builtin.module(kgen.func(raise-for-loops, loop-unrolling{optimization-level=4}, lower-loops))"
    if len(sys.argv) > 4 and 'noexits' in sys.argv[4]:
        gen2.NOEXITS = True
    if len(sys.argv) > 4 and 'lege' in sys.argv[4]:
        gen2.LEGE = True; gen3.LEGE = True
    if len(sys.argv) > 4 and 'unrollcanon' in sys.argv[4]:
        pipe = "builtin.module(kgen.func(raise-for-loops, loop-unrolling{optimization-level=4}, canonicalize, lower-loops))"
    if len(sys.argv) > 4 and 'realistic' in sys.argv[4]:
        pipe = "builtin.module(kgen.func(canonicalize, raise-for-loops, loop-unrolling{optimization-level=3}, canonicalize, cse, raise-for-loops, loop-unrolling{optimization-level=3}, canonicalize, lower-loops))"
    if len(sys.argv) > 4 and 'unroll3' in sys.argv[4]:
        pipe = "builtin.module(kgen.func(raise-for-loops, loop-unrolling{optimization-level=3}, canonicalize, raise-for-loops, lower-loops))" 
    bs = 40; nfor = 0; bad = 0
    for start in range(lo, hi, bs):
        seeds = list(range(start, min(hi, start + bs)))
        for r in check_batch(seeds, workdir, B, pipe):
            if r[0] == 'STATS': nfor += r[1]; continue
            if r[0] == 'KNOWN-FORYIELD-CRASH': known = globals().get('known', 0) + 1; globals()['known'] = known; continue
            bad += 1
            print(r, flush=True)
    print(f'done seeds {lo}..{hi}: hlcf.for count={nfor}, problems={bad}, known for-yield crashes={globals().get("known", 0)}')
