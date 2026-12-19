#!/usr/bin/env python3
"""Tiny interpreter for the subset of KGEN/HLCF/LIT/POP textual IR used by the fuzz inputs."""
import re, sys

class Region:
    def __init__(self, args): self.args = args; self.ops = []
class Op:
    def __init__(self): self.results = []; self.name = ''; self.text = ''; self.regions = []; self.kinds = []; self.line = 0

MASK = (1 << 64) - 1
def wrap(x):
    x &= MASK
    return x - (1 << 64) if x >> 63 else x

class BreakEx(Exception):
    def __init__(s, label, vals): s.label = label; s.vals = vals
class ContinueEx(Exception):
    def __init__(s, label, vals): s.label = label; s.vals = vals
class ReturnEx(Exception):
    def __init__(s, vals): s.vals = vals
class RaiseEx(Exception):
    def __init__(s, label, vals): s.label = label; s.vals = vals
class StepLimit(Exception): pass
class Undef(Exception): pass

RES_RE = re.compile(r'^(%[\w.$-]+)(?::(\d+))?\s*=\s*(.*)$')
VAL_RE = re.compile(r'%[\w.$-]+(?:#\d+)?')

def parse_args(s):
    # "(%a: T, %b: T)" -> names
    return re.findall(r'(%[\w.$-]+)\s*:', s)

def parse_func(lines, pos):
    """lines[pos] is the kgen.func line. Returns (name, argnames, region, newpos)."""
    m = re.match(r'\s*kgen\.func @([\w$.-]+)\((.*?)\)(?:\s*->.*)?\s*\{\s*$', lines[pos])
    assert m, lines[pos]
    name = m.group(1); args = parse_args('(' + m.group(2) + ')')
    region = Region(args)
    pos = parse_region_body(lines, pos + 1, region)
    assert lines[pos].strip() == '}', (pos, lines[pos])
    return name, args, region, pos + 1

def parse_region_body(lines, pos, region):
    """Parse ops until a line starting with '}'. Returns position of that line."""
    while True:
        line = lines[pos].strip()
        if line == '' or line.startswith('//'):
            pos += 1; continue
        if line.startswith('}'):
            return pos
        op = Op(); op.line = pos + 1
        m = RES_RE.match(line)
        body = line
        if m:
            base, n, body = m.group(1), m.group(2), m.group(3)
            if n: op.results = [f'{base}#{i}' for i in range(int(n))]
            else: op.results = [base]
        op.text = body
        op.name = re.match(r'[\w.]+', body).group(0)
        if body.endswith('{'):
            # region-holding op
            kind = 'first'; rargs = []
            if op.name == 'hlcf.loop':
                mm = re.search(r'\((.*?)\)\s*(?:->.*)?\{$', body)
                inits = mm.group(1) if mm else ''
                pairs = re.findall(r'(%[\w.$-]+)\s*=\s*(%[\w.$-]+(?:#\d+)?)\s*:', inits)
                rargs = [p[0] for p in pairs]; op.inits = [p[1] for p in pairs]
                ml = re.match(r'hlcf\.loop\s+"([^"]*)"', body)
                op.label = ml.group(1) if ml else None
            elif op.name == 'hlcf.for':
                mm = re.match(r'hlcf\.for \[(%[\w.$#-]+) to (%[\w.$#-]+) step (%[\w.$#-]+)(?: : [^\]]*?)? (slt|sle|sgt|sge) (add|sub)\]\s*(?:\((.*?)\))?\s*(?:->.*)?\{$', body)
                assert mm, body
                op.lb, op.ub, op.st, op.pred, op.kind = mm.group(1), mm.group(2), mm.group(3), mm.group(4), mm.group(5)
                inits = mm.group(6) or ''
                pairs = re.findall(r'(%[\w.$-]+)\s*=\s*(%[\w.$-]+(?:#\d+)?)\s*:', inits)
                rargs = [p[0] for p in pairs]; op.inits = [p[1] for p in pairs]
                op.label = None
            elif op.name == 'lit.try':
                ml = re.match(r'lit\.try\s+"([^"]*)"', body); op.label = ml.group(1) if ml else None
            elif op.name == 'hlcf.if':
                op.cond = VAL_RE.search(body).group(0)
            else:
                raise Exception('unknown region op: ' + body)
            pos += 1
            while True:
                r = Region(rargs); op.regions.append(r); op.kinds.append(kind)
                pos = parse_region_body(lines, pos, r)
                closing = lines[pos].strip()
                if closing == '}' or re.match(r'^\}\s*(\{unrollLevel[^{}]*\}|<unrollLevel = (#hlcf<unroll_level \w+>|\w+)>)$', closing):
                    pos += 1; break
                mm = re.match(r'\}\s*(else|except|then|finally)\s*(\(.*\))?\s*\{$', closing)
                assert mm, (pos, closing)
                kind = mm.group(1); rargs = parse_args(mm.group(2)) if mm.group(2) else []
                pos += 1
            region.ops.append(op)
            continue
        region.ops.append(op)
        pos += 1

def parse_module(text):
    lines = text.split('\n'); funcs = {}; pos = 0
    while pos < len(lines):
        if lines[pos].strip().startswith('kgen.func'):
            name, args, region, pos = parse_func(lines, pos)
            funcs[name] = (args, region)
        else:
            pos += 1
    return funcs

class Machine:
    def __init__(self, limit=20000):
        self.trace = []; self.mem = {}; self.steps = 0; self.limit = limit; self.next_addr = 1000; self.ncalls = 0
    def tick(self):
        self.steps += 1
        if self.steps > self.limit: raise StepLimit()

def vals_of(text):
    return VAL_RE.findall(text)

def operands_before_colon(text):
    # operands listed before the type colon
    head = text.split(' : ')[0] if ' : ' in text else text
    return VAL_RE.findall(head)

CMP = {'slt': lambda a,b: a<b, 'sgt': lambda a,b: a>b, 'sle': lambda a,b: a<=b, 'sge': lambda a,b: a>=b,
       'lt': lambda a,b: a<b, 'gt': lambda a,b: a>b, 'le': lambda a,b: a<=b, 'ge': lambda a,b: a>=b,
       'eq': lambda a,b: a==b, 'ne': lambda a,b: a!=b}

def run_region(m, region, env, argvals):
    """Executes a region; returns ('yield', vals) / ('tryyield', vals) when its terminator yields."""
    for a, v in zip(region.args, argvals): env[a] = v
    for op in region.ops:
        m.tick()
        r = exec_op(m, op, env)
        if r is not None: return r
    raise Exception('region fell through')

def get(env, v):
    if v not in env: raise Exception('undefined value ' + v)
    x = env[v]
    return x

def need_int(x):
    if not isinstance(x, int) or isinstance(x, bool) and False: 
        raise Undef()
    return x

def exec_op(m, op, env):
    n = op.name; t = op.text
    def setres(vals):
        assert len(vals) == len(op.results), (op.text, vals)
        for r, v in zip(op.results, vals): env[r] = v
        # also expose single-result name of a multi-result op? not needed
    if n == 'index.constant':
        setres([int(t.split()[1])]); return
    if n == 'index.bool.constant':
        setres([1 if t.split()[1] == 'true' else 0]); return
    if n == 'kgen.param.constant':
        if 'uninitmem' in t:
            setres([('undef',)]); return
        mm = re.search(r'=\s*<(-?\w+)>', t); s = mm.group(1)
        setres([1 if s == 'true' else 0 if s == 'false' else int(s)]); return
    if n in ('index.add', 'pop.add', 'index.sub', 'pop.sub', 'index.mul', 'pop.mul', 'pop.max', 'pop.min'):
        a, b = [need_int(get(env, v)) for v in operands_before_colon(t)[:2]]
        k = n.split('.')[1]
        r = a + b if k == 'add' else a - b if k == 'sub' else a * b if k == 'mul' else max(a, b) if k == 'max' else min(a, b)
        setres([wrap(r)]); return
    if n in ('index.cmp', 'pop.cmp'):
        mm = re.search(r'cmp\s+(\w+)\((%[\w.$#-]+),\s*(%[\w.$#-]+)\)', t)
        a = need_int(get(env, mm.group(2))); b = need_int(get(env, mm.group(3)))
        setres([1 if CMP[mm.group(1)](a, b) else 0]); return
    if n == 'pop.select':
        c, a, b = [get(env, v) for v in operands_before_colon(t)[:3]]
        setres([a if need_int(c) else b]); return
    if n in ('pop.cast_from_builtin', 'pop.cast_to_builtin', 'pop.cast'):
        setres([get(env, operands_before_colon(t)[0])]); return
    if n == 'pop.stack_allocation':
        m.next_addr += 1; setres([('ptr', m.next_addr)]); return
    if n == 'pop.load':
        p = get(env, operands_before_colon(t)[0])
        if p not in m.mem: raise Undef()
        setres([m.mem[p]]); return
    if n == 'pop.store':
        v, p = [get(env, x) for x in operands_before_colon(t)[:2]]
        m.mem[p] = v; m.trace.append(('store', p, v)); return
    if n == 'kgen.call':
        mm = re.match(r'kgen\.call @([\w$.-]+)\((.*?)\)\s*:', t)
        args = tuple(get(env, v) for v in VAL_RE.findall(mm.group(2)))
        m.ncalls += 1
        m.trace.append(('call', mm.group(1), args))
        if op.results:
            h = hash((mm.group(1), args, m.ncalls)) % 7 if mm.group(1) != 'pred' else hash((args, m.ncalls)) % 2
            setres([h] * len(op.results))
        return
    if n == 'hlcf.if':
        c = need_int(get(env, op.cond))
        region = op.regions[0] if c else op.regions[1]
        r = run_region(m, region, env, [])
        assert r[0] == 'yield', r
        setres(r[1]); return
    if n == 'hlcf.loop':
        vals = [get(env, v) for v in op.inits]
        while True:
            m.tick()
            try:
                r = run_region(m, op.regions[0], env, vals)
                raise Exception('loop body yielded ' + str(r))
            except ContinueEx as e:
                if e.label is None or e.label == op.label: vals = e.vals; continue
                raise
            except BreakEx as e:
                if e.label is None or e.label == op.label:
                    setres(e.vals); return
                raise
    if n == 'hlcf.for':
        vals = [get(env, v) for v in op.inits]
        ub = need_int(get(env, op.ub))
        nres = len(op.results)
        while True:
            m.tick()
            if not CMP[op.pred](need_int(vals[0]), ub):
                setres(vals[1:1 + nres]); return
            r = run_region(m, op.regions[0], env, vals)
            assert r[0] == 'foryield', r
            vals = r[1]
    if n == 'lit.try':
        try:
            r = run_region(m, op.regions[0], env, [])
            assert r[0] == 'tryyield', r
            ei = op.kinds.index('else')
            r = run_region(m, op.regions[ei], env, r[1])
        except RaiseEx as e:
            if e.label != op.label: raise
            xi = op.kinds.index('except')
            # a raise from inside the except region to the same label would loop; not generated
            r = run_region(m, op.regions[xi], env, e.vals)
        assert r[0] == 'tryyield', r
        setres(r[1]); return
    def label_and_vals():
        ml = re.match(r'[\w.]+\s+"([^"]*)"', t)
        return (ml.group(1) if ml else None), [get(env, v) for v in operands_before_colon(t)]
    if n == 'hlcf.for.yield':
        groups = re.findall(r'\[(?:induction_var|retvals|iterargs) \(([^)]*)\)\]', t)
        assert len(groups) == 3, t
        vs = []
        for gtxt in groups:
            head = gtxt.split(' : ')[0]
            vs += [get(env, v) for v in VAL_RE.findall(head)]
        return ('foryield', vs)
    if n == 'hlcf.unreachable': raise Undef()
    if n == 'hlcf.yield': return ('yield', [get(env, v) for v in operands_before_colon(t)])
    if n == 'lit.try.yield': return ('tryyield', [get(env, v) for v in operands_before_colon(t)])
    if n == 'hlcf.break': l, v = label_and_vals(); raise BreakEx(l, v)
    if n == 'hlcf.continue': l, v = label_and_vals(); raise ContinueEx(l, v)
    if n == 'hlcf.return': raise ReturnEx([get(env, v) for v in operands_before_colon(t)])
    if n == 'lit.try.raise': l, v = label_and_vals(); raise RaiseEx(l, v)
    if n.startswith('debuginfo.'): return
    raise Exception('unknown op: ' + t)

def run_func(funcs, name, argvals, mem=None, limit=20000):
    args, region = funcs[name]
    m = Machine(limit)
    if mem: m.mem.update(mem)
    env = {}
    try:
        run_region(m, region, env, argvals)
        res = ('fellthrough',)
    except ReturnEx as e:
        res = ('return', tuple(e.vals))
    except StepLimit:
        res = ('steplimit',)
    except Undef:
        res = ('undef',)
    except RaiseEx as e:
        res = ('uncaught-raise', e.label)
    return res, m.trace, dict(m.mem)

if __name__ == '__main__':
    funcs = parse_module(open(sys.argv[1]).read())
    for name in funcs:
        print(name, run_func(funcs, name, [int(a) for a in sys.argv[2:]]))
