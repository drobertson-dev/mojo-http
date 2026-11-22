#!/usr/bin/env python3
"""Differential driver over several pipelines. usage: drive2.py LO HI WORKDIR GEN PIPE[,PIPE...]"""
import subprocess, sys, os, re, importlib
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import interp2 as interp
import gen2, gen3

B = os.environ['KGEN_OPT']
STRICT = False
U = 'loop-unrolling{optimization-level=%d}'
PIPES = {
  'rcl': 'raise-for-loops, canonicalize, lower-loops',
  'rc': 'raise-for-loops, canonicalize',
  'rmcl': 'raise-for-loops, mem-2-reg, canonicalize, lower-loops',
  'rcml': 'raise-for-loops, canonicalize, mem-2-reg, lower-loops',
  'rcsl': 'raise-for-loops, canonicalize, sccp, canonicalize, cse, lower-loops',
  'rscl': 'raise-for-loops, sccp, canonicalize, cse, lower-loops',
  'rcfl': 'raise-for-loops, canonicalize, simplify-cf, canonicalize, lower-loops',
  'rcSl': 'raise-for-loops, canonicalize, sroa, canonicalize, lower-loops',
  'rchl': 'raise-for-loops, canonicalize, hoist-trivial-invariants, canonicalize, stack-reuse, lower-loops',
  # the compiler's pipeline at -O2/-O3 from the first raise on (optimization level 3)
  'o3': 'sroa, mem-2-reg, canonicalize, raise-for-loops, ' + U % 3 + ', sroa, mem-2-reg, sccp, canonicalize, cse, raise-for-loops, ' + U % 3 + ', sroa, mem-2-reg, canonicalize, cse, raise-for-loops, ' + U % 3 + ', sroa, mem-2-reg, simplify-cf, canonicalize, cse, lower-loops',
  'o3nom': 'canonicalize, raise-for-loops, ' + U % 3 + ', sccp, canonicalize, cse, raise-for-loops, ' + U % 3 + ', canonicalize, cse, raise-for-loops, ' + U % 3 + ', simplify-cf, canonicalize, cse, lower-loops',
  'o1': 'sroa, mem-2-reg, canonicalize, raise-for-loops, ' + U % 1 + ', sroa, mem-2-reg, sccp, canonicalize, cse, raise-for-loops, ' + U % 1 + ', sroa, mem-2-reg, canonicalize, cse, lower-loops',
  'o0': 'sroa, mem-2-reg, canonicalize, raise-for-loops, ' + U % 0 + ', lower-loops',
  # raise first (so constant gates are still there), then the rest of the pipeline
  'r_o3nom': 'raise-for-loops, ' + U % 3 + ', sccp, canonicalize, cse, raise-for-loops, ' + U % 3 + ', canonicalize, cse, raise-for-loops, ' + U % 3 + ', simplify-cf, canonicalize, cse, lower-loops',
  'r_o3': 'raise-for-loops, ' + U % 3 + ', sroa, mem-2-reg, sccp, canonicalize, cse, raise-for-loops, ' + U % 3 + ', sroa, mem-2-reg, canonicalize, cse, raise-for-loops, ' + U % 3 + ', sroa, mem-2-reg, simplify-cf, canonicalize, cse, lower-loops',
  'r_u4': 'raise-for-loops, ' + U % 4 + ', canonicalize, lower-loops',
  'r_c_u4': 'raise-for-loops, canonicalize, ' + U % 4 + ', canonicalize, lower-loops',
  'r_u4_s': 'raise-for-loops, ' + U % 4 + ', sccp, canonicalize, cse, lower-loops',
  'r_c_u3': 'raise-for-loops, canonicalize, ' + U % 3 + ', canonicalize, sccp, canonicalize, lower-loops',
  'r_u4x': 'raise-for-loops, ' + U % 4,
  'r_c_u4x': 'raise-for-loops, canonicalize, ' + U % 4 + ', canonicalize',
  # for inputs that hold hlcf.for already
  'l': 'lower-loops',
  'cl': 'canonicalize, lower-loops',
  'c': 'canonicalize',
  'u0l': U % 0 + ', lower-loops',
  'u1cl': U % 1 + ', canonicalize, lower-loops',
  'u3cl': U % 3 + ', canonicalize, lower-loops',
  'u4cl': U % 4 + ', canonicalize, lower-loops',
  'u4': U % 4,
  'u1': U % 1,
  'cu4cl': 'canonicalize, ' + U % 4 + ', canonicalize, lower-loops',
  'cu1cl': 'canonicalize, ' + U % 1 + ', canonicalize, lower-loops',
  'scl': 'sccp, canonicalize, lower-loops',
  'cscl': 'canonicalize, sccp, canonicalize, cse, lower-loops',
  'u3scl': U % 3 + ', sccp, canonicalize, cse, lower-loops',
  'u1scl': U % 1 + ', sccp, canonicalize, cse, lower-loops',
  'ml': 'mem-2-reg, lower-loops',
  'mcl': 'mem-2-reg, canonicalize, lower-loops',
  'cml': 'canonicalize, mem-2-reg, canonicalize, lower-loops',
  'fl': 'simplify-cf, canonicalize, lower-loops',
  'cfl': 'canonicalize, simplify-cf, canonicalize, lower-loops',
  'Sl': 'sroa, canonicalize, lower-loops',
  'csel': 'cse, canonicalize, lower-loops',
  'hl': 'hoist-trivial-invariants, canonicalize, stack-reuse, lower-loops',
  'o3x': U % 3 + ', sroa, mem-2-reg, sccp, canonicalize, cse, ' + U % 3 + ', sroa, mem-2-reg, canonicalize, cse, ' + U % 3 + ', sroa, mem-2-reg, simplify-cf, canonicalize, cse, lower-loops',
  'o3xnom': U % 3 + ', sccp, canonicalize, cse, ' + U % 3 + ', canonicalize, cse, ' + U % 3 + ', simplify-cf, canonicalize, cse, lower-loops',
  'o1x': U % 1 + ', sroa, mem-2-reg, sccp, canonicalize, cse, ' + U % 1 + ', sroa, mem-2-reg, canonicalize, cse, lower-loops',
  'o1xnom': U % 1 + ', sccp, canonicalize, cse, ' + U % 1 + ', canonicalize, cse, lower-loops',
  'r_u3_m': 'raise-for-loops, ' + U % 3 + ', mem-2-reg, canonicalize, lower-loops',
}

def run_tool(path, pipe):
    p = subprocess.run([B, path, '-pass-pipeline=builtin.module(kgen.func(' + pipe + '))'], capture_output=True, text=True)
    err = '\n'.join(l for l in p.stderr.split('\n') if 'Crashpad' not in l)
    return p.returncode, p.stdout, err

ARGSETS = [(n, m, g, h) for n in (-2, 0, 1, 2, 3, 6) for m in (0, 3) for g in (0, 1) for h in (0, 1)]

def is_stk(v): return isinstance(v, tuple) and len(v) == 2 and v[0] == 'ptr' and isinstance(v[1], int)
def canon(v):
    if is_stk(v): return 'stk'
    if isinstance(v, tuple): return tuple(canon(x) for x in v)
    return v

def behaviours(funcs, name, limit=30000, skip=None):
    out = []
    for idx, (n, m, g, h) in enumerate(ARGSETS):
        if skip and skip[idx]:
            out.append(None); continue
        mem = {('ptr', 'p'): 11, ('ptr', 'q'): 5}
        res, trace, fmem = interp.run_func(funcs, name, [n, m, ('ptr', 'p'), ('ptr', 'q'), g, h], mem, limit=limit)
        trace = [canon(ev) for ev in trace if not (ev[0] == 'store' and is_stk(ev[1]))]
        fmem = {k: canon(v) for k, v in fmem.items() if not isinstance(k[1], int)}
        out.append((canon(res), trace, fmem))
    return out

FOR_HEADER = re.compile(r'hlcf\.for \[%([\w.]+) to %([\w.]+) step %([\w.]+) (slt|sle|sgt|sge) (add|sub)\]')
INDEX_CONSTANT = re.compile(r'%([\w.]+) = index\.constant (-?\d+)')

def for_ends(lb, ub, step, pred, op, w=64):
    """Whether `i = lb; while test(i, ub): i = i +/- step` ends in w bits (scripts/loop-removal-check.py
    has the same closed form, checked there against running every 4-bit loop)."""
    d = (step if op == 'add' else -step) & ((1 << w) - 1)
    holds = {'slt': lambda i: i < ub, 'sle': lambda i: i <= ub, 'sgt': lambda i: i > ub, 'sge': lambda i: i >= ub}[pred]
    if d == 0: return not holds(lb)
    g = d & -d
    lo, hi = -(1 << (w - 1)), (1 << (w - 1)) - 1
    top = hi - ((hi - lb) % g); bottom = lo + ((lb - lo) % g)
    return {'slt': top >= ub, 'sle': top > ub, 'sgt': bottom <= ub, 'sge': bottom < ub}[pred]

def has_long_finite_for(text, n, m, passes=200000):
    """Is there a for-loop, its bounds constants or the arguments %n and %m, that ends, but only after
    more passes than any step limit here (a count near 2**63, or an end reached once the variable has
    wrapped round)? Erasing such a loop when it has no effect is right, and the interpreter cannot run
    it to its end: the original 'never ends' and the output does."""
    consts = {m_.group(1): int(m_.group(2)) for m_ in INDEX_CONSTANT.finditer(text)}
    consts['n'] = n; consts['m'] = m
    for header in FOR_HEADER.finditer(text):
        lb, ub, step, pred, op = header.groups()
        if lb not in consts or ub not in consts or step not in consts: continue
        lb, ub, step = consts[lb], consts[ub], consts[step]
        if not for_ends(lb, ub, step, pred, op): continue
        holds = {'slt': lambda i: i < ub, 'sle': lambda i: i <= ub, 'sgt': lambda i: i > ub, 'sge': lambda i: i >= ub}[pred]
        i = lb
        for _ in range(passes):
            if not holds(i): break
            i = (i + step) if op == 'add' else (i - step)
            i = (i + (1 << 63)) % (1 << 64) - (1 << 63)
        else:
            return True
    return False

def has_noyield_for(text):
    """Is there an hlcf.for whose body does not end with hlcf.for.yield?"""
    try: funcs = interp.parse_module(text)
    except Exception: return None
    found = [False]
    def walk(region):
        for op in region.ops:
            if op.name == 'hlcf.for' and op.regions[0].ops[-1].name != 'hlcf.for.yield': found[0] = True
            for r in op.regions: walk(r)
    for _, region in funcs.values(): walk(region)
    return found[0]

def has_dead_if(text):
    """Is there an hlcf.if with results none of whose branches yields?"""
    try: funcs = interp.parse_module(text)
    except Exception: return None
    found = [False]
    def walk(region):
        for op in region.ops:
            if op.name == 'hlcf.if' and op.results and all(r.ops[-1].name != 'hlcf.yield' for r in op.regions): found[0] = True
            for r in op.regions: walk(r)
    for _, region in funcs.values(): walk(region)
    return found[0]

def split_pipe(pipe):
    return [p.strip() for p in pipe.split(',')]

def attribute(single, pipe, name, a):
    """First pass of the pipeline after which the function fails to build or behaves differently.
    Returns (index, passname, kind, tag)."""
    parts = split_pipe(pipe)
    prev = open(single).read()
    for i in range(1, len(parts) + 1):
        rc, out, err = run_tool(single, ', '.join(parts[:i]))
        p = parts[i - 1]
        bad = None
        if rc != 0: bad = 'TOOLFAIL'
        else:
            try:
                new = interp.parse_module(out)
                b = behaviours(new, name, limit=600000, skip=[x[0][0] in ('steplimit', 'undef') for x in a])
                for x, y in zip(a, b):
                    if x[0][0] in ('steplimit', 'undef'): continue
                    if x != y: bad = 'MISMATCH'; break
            except Exception as e:
                bad = 'INTERP-ERR ' + repr(e)[:100]
        if bad:
            tag = 'NEW'
            if p == 'mem-2-reg' and has_noyield_for(prev): tag = 'KNOWN-M2R'
            elif p == 'lower-loops' and "'hlcf.break' op specifies" in err and known_m2r(single, ', '.join(parts[:i])): tag = 'KNOWN-M2R'
            elif p == 'simplify-cf' and 'lit.try.raise' in err and 'not nested' in err: tag = 'KNOWN-SCF-TRY'
            elif p == 'sccp' and 'initialized lattice value' in err:
                # does sccp fail the same way once the for-loops are lowered? then it is not about for-loops
                tmp = single + '.prev.mlir'; open(tmp, 'w').write(prev)
                rc2, out2, err2 = run_tool(tmp, 'lower-loops, sccp')
                tag = 'KNOWN-SCCP-UNINIT' if 'initialized lattice value' in err2 else 'SCCP-UNINIT-FOR-SPECIFIC'
                os.remove(tmp)
            elif p == 'sccp' and 'lit.try' in prev: tag = 'KNOWN-SCCP-TRY?'
            return i, p, bad, tag, err[:300].replace('\n', ' | ')
        prev = out
    return None

def known_m2r(path, pipe):
    """Does some mem-2-reg of the pipeline get a for-loop whose body does not end by yielding?"""
    parts = [p.strip() for p in pipe.split(',')]
    for i, p in enumerate(parts):
        if p != 'mem-2-reg': continue
        if i == 0:
            if has_noyield_for(open(path).read()): return True
            continue
        rc, out, err = run_tool(path, ', '.join(parts[:i]))
        if rc == 0 and i + 1 < len(parts):
            # the for-loop may also come about later; look at every mem-2-reg's input
            pass
        if rc != 0: return False
        if has_noyield_for(out): return True
    return False

def check_batch(seeds, workdir, GEN, pipenames, origcache=None):
    texts = {s: GEN.generate(s).replace('@f(', f'@f{s}(') for s in seeds}
    path = os.path.join(workdir, f'batch_{seeds[0]}_{len(seeds)}.mlir')
    open(path, 'w').write('\n'.join(texts[s] for s in seeds))
    results = []
    if origcache is None:
        origcache = {}
        orig = interp.parse_module('\n'.join(texts[s] for s in seeds))
        for s in seeds:
            try: origcache[s] = behaviours(orig, f'f{s}', limit=(12000 if STRICT else 30000))
            except Exception as e:
                origcache[s] = None; results.append(('INTERP-ORIG-ERR', '-', s, repr(e)[:300]))
    for pn in pipenames:
        pipe = PIPES[pn]
        rc, out, err = run_tool(path, pipe)
        if rc != 0:
            if len(seeds) == 1:
                s = seeds[0]
                att = attribute(path, pipe, f'f{s}', origcache[s]) if origcache.get(s) else None
                results.append(('FAIL', pn, s, att if att else ('?', err[:300].replace('\n', ' | '))))
            else:
                for s in seeds: results += check_batch([s], workdir, GEN, [pn], origcache)
            continue
        results.append(('STATS', pn, out.count('hlcf.for [')))
        try: new = interp.parse_module(out)
        except Exception as e:
            results.append(('PARSE-NEW-ERR', pn, seeds[0], repr(e)[:300])); continue
        for s in seeds:
            a = origcache[s]
            if a is None: continue
            name = f'f{s}'
            try:
                b = behaviours(new, name, limit=600000, skip=[x[0][0] in ('steplimit', 'undef') for x in a])
            except Exception as e:
                results.append(('INTERP-NEW-ERR', pn, s, repr(e)[:300])); continue
            if STRICT:
                nchecked = 0
                for idx, (args, x) in enumerate(zip(ARGSETS, a)):
                    if x[0][0] != 'steplimit': continue
                    nchecked += 1
                    if nchecked > 2: break
                    mem = {('ptr', 'p'): 11, ('ptr', 'q'): 5}
                    try: res, _, _ = interp.run_func(new, name, [args[0], args[1], ('ptr', 'p'), ('ptr', 'q'), args[2], args[3]], mem, limit=120000)
                    except Exception as e: res = ('interp-error', repr(e)[:80])
                    if res[0] not in ('steplimit', 'undef'):
                        single = os.path.join(workdir, f'single_{s}.mlir'); open(single, 'w').write(texts[s])
                        if has_long_finite_for(texts[s], args[0], args[1]):
                            results.append(('LONG', pn, s))
                        else:
                            results.append(('ENDS', pn, s, ('?', '?', 'original never ends', 'ENDS'), args, str(res)[:200]))
                        break
            for args, x, y in zip(ARGSETS, a, b):
                if x[0][0] in ('steplimit', 'undef'): continue
                if x != y:
                    single = os.path.join(workdir, f'single_{s}.mlir'); open(single, 'w').write(texts[s])
                    att = attribute(single, pipe, name, a)
                    results.append(('FAIL', pn, s, att if att else ('?',), args, str(x)[:200], str(y)[:200])); break
    if len(seeds) > 1:
        try: os.remove(path)
        except OSError: pass
    return results

if __name__ == '__main__':
    lo, hi = int(sys.argv[1]), int(sys.argv[2]); workdir = sys.argv[3]
    GEN = importlib.import_module(sys.argv[4])
    STRICT = getattr(GEN, 'STRICT_STEPLIMIT', False)
    gen2.LEGE = True; gen3.LEGE = True
    pipenames = sys.argv[5].split(',')
    os.makedirs(workdir, exist_ok=True)
    bs = 40; counts = {}; nfor = {}; nlong = 0
    for start in range(lo, hi, bs):
        seeds = list(range(start, min(hi, start + bs)))
        for r in check_batch(seeds, workdir, GEN, pipenames):
            if r[0] == 'STATS': nfor[r[1]] = nfor.get(r[1], 0) + r[2]; continue
            if r[0] == 'LONG': nlong += 1; continue
            key = (r[1], r[3][1], r[3][3]) if r[0] in ('FAIL', 'ENDS') and len(r[3]) > 3 else (r[0], r[1])
            counts[key] = counts.get(key, 0) + 1
            print(r, flush=True)
    print(f'done {sys.argv[4]} seeds {lo}..{hi} pipes {pipenames}: for-ops left {nfor}; '
          f'loops that end only after wrapping, erased {nlong}; problems {counts}', flush=True)
