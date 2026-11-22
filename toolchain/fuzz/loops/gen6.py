#!/usr/bin/env python3
"""Generator of `hlcf.for` loops written directly (builtin index, so they have counts): all four tests, both
steps, results and other loop-carried values, unroll attributes, bounds at the edges of 64 bits, nested
loops, early exits under conditions (variable or constant), and bodies that END by leaving (return, or a
break to an enclosing `inlined_cf_scope` loop)."""
import random
T = 'index'; PT = '!kgen.pointer<index>'; BT = '!kgen.scalar<bool>'
STRICT_STEPLIMIT = True
EXTREME = True
EXTREME_P = 0.12
AWAY_P = 0.05
ENDS = True          # bodies that end by leaving
SLOTS = True
MAXI = 2 ** 63 - 1; MINI = -2 ** 63

class G:
    def __init__(self, rng):
        self.r = rng; self.n = 0; self.lines = []; self.ind = 1; self.depth = 0; self.scopes = 0; self.slots = []
        self.consts = {}
    def fresh(self, p='v'):
        self.n += 1; return f'%{p}{self.n}'
    def emit(self, s): self.lines.append('  ' * self.ind + s)
    def const(self, v):
        return self.consts[v]
    def pure(self, vis):
        r = self.r; v = self.fresh(); k = r.random(); a, b = r.choice(vis), r.choice(vis)
        if k < 0.6: self.emit(f'{v} = index.{r.choice(["add", "sub", "mul"])} {a}, {b}')
        elif k < 0.8: self.emit(f'{v} = pop.load {r.choice(["%p", "%q"])} align<1> : {PT}')
        else:
            self.emit(f'{v} = hlcf.if {r.choice(self.bools)} -> {T} {{'); self.ind += 1
            self.emit(f'hlcf.yield {a} : {T}'); self.ind -= 1
            self.emit('} else {'); self.ind += 1
            self.emit(f'hlcf.yield {b} : {T}'); self.ind -= 1
            self.emit('}')
        return v
    def exit_op(self, vis):
        r = self.r
        if self.scopes and r.random() < 0.6:
            self.emit(f'hlcf.break "inlined_cf_scope" {r.choice(vis)} : {T}')
        else:
            self.emit(f'hlcf.return {r.choice(vis)} : {T}')
    def gate(self, vis):
        r = self.r
        if r.random() < 0.3:
            t, c = self.fresh('k'), self.fresh('k')
            self.emit(f'{t} = index.cmp {r.choice(["slt", "sgt", "eq", "ne"])}({r.choice(vis)}, {r.choice(vis)})')
            self.emit(f'{c} = pop.cast_from_builtin {t} : i1 to {BT}')
            return c
        return r.choice(self.bools)
    def effect(self, vis, depth):
        r = self.r; k = r.random()
        if k < 0.28:
            a = r.choice(vis)
            if r.random() < 0.5:
                self.emit(f'kgen.call @f{r.randrange(3)}({a}) : ({T}) -> ()'); return []
            v = self.fresh()
            self.emit(f'{v} = kgen.call @g{r.randrange(3)}({a}, {r.choice(vis)}) : ({T}, {T}) -> ({T})'); return [v]
        if k < 0.38:
            self.emit(f'pop.store {r.choice(vis)}, {r.choice(["%p", "%q"])} : {PT}'); return []
        if k < 0.48 and self.slots:
            self.emit(f'pop.store {r.choice(vis)}, {r.choice(self.slots)} : {PT}'); return []
        if k < 0.54 and self.slots:
            v = self.fresh(); self.emit(f'{v} = pop.load {r.choice(self.slots)} align<1> : {PT}'); return [v]
        if k < 0.66: return [self.pure(vis)]
        if k < 0.78:
            # an early exit under a condition
            self.emit(f'hlcf.if {self.gate(vis)} {{'); self.ind += 1
            for _ in range(r.randrange(2)): self.effect(vis, 3)
            self.exit_op(vis); self.ind -= 1
            self.emit('} else {'); self.ind += 1; self.emit('hlcf.yield'); self.ind -= 1; self.emit('}')
            return []
        if k < 0.86 and depth < 2:
            v = self.fresh()
            self.emit(f'{v} = hlcf.if {self.gate(vis)} -> {T} {{'); self.ind += 1
            w = self.effects(vis, r.randrange(3), depth + 1); self.emit(f'hlcf.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
            self.emit('} else {'); self.ind += 1
            w = self.effects(vis, r.randrange(2), depth + 1); self.emit(f'hlcf.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
            self.emit('}'); return [v]
        if k < 0.95 and depth < 2 and self.depth < 2:
            return self.for_loop(vis)
        if depth < 2 and self.depth < 3 and self.scopes < 2:
            return [self.scope_loop(vis, depth)]
        return [self.pure(vis)]
    def effects(self, vis, count, depth=0):
        new = []
        for _ in range(count): new += self.effect(vis + new, depth)
        return new
    def scope_loop(self, vis, depth):
        r = self.r; res = self.fresh('sc')
        self.emit(f'{res} = hlcf.loop "inlined_cf_scope" () -> {T} {{'); self.ind += 1; self.scopes += 1
        w = self.effects(vis, r.randrange(1, 4), depth + 1)
        self.emit(f'hlcf.break "inlined_cf_scope" {r.choice(vis + w)} : {T}')
        self.ind -= 1; self.emit('}'); self.scopes -= 1
        return res
    def for_loop(self, outer):
        r = self.r; self.depth += 1
        up = r.random() < 0.6
        pred = r.choice(['slt', 'sle']) if up else r.choice(['sgt', 'sge'])
        stepv = r.choice([1, 1, 1, 2, 3])
        op = 'add'
        if r.random() < 0.4: op = 'sub' if up else 'add'; stepv = -stepv   # negative step: `sub` goes up, `add` goes down
        elif not up: op = 'sub'
        k = r.random()
        if EXTREME and k < EXTREME_P:
            if up: lo = MAXI - r.randrange(0, 9); hi = r.choice([MAXI, MAXI, MAXI - 1, MAXI - 2, MAXI - 3])
            else: lo = MINI + r.randrange(0, 9); hi = r.choice([MINI, MINI, MINI + 1, MINI + 2, MINI + 3])
        elif up: lo = r.choice([0, 0, 1, 2, -3]); hi = r.choice([0, 1, 2, 3, 4, 5, 7, 9])
        else: lo = r.choice([7, 5, 3, 9, 2]); hi = r.choice([0, 1, 2, -2, 4])
        if r.random() < AWAY_P: pred = r.choice(['slt', 'sle', 'sgt', 'sge'])     # may step away from the bound
        lov = self.const(lo); stv = self.const(stepv)
        hiv = self.const(hi) if r.random() < 0.75 else r.choice(['%n', '%m'])
        if r.random() < 0.08: lov = r.choice(['%n', '%m'])
        nres = r.choice([0, 0, 1, 1, 2]); noth = r.choice([0, 0, 1, 2])
        iv = self.fresh('i'); rets = [self.fresh('a') for _ in range(nres)]; oths = [self.fresh('b') for _ in range(noth)]
        args = [iv] + rets + oths
        inits = [lov] + [r.choice(outer) for _ in range(nres + noth)]
        res = self.fresh('r')
        rt = '' if not nres else f' -> {T}' if nres == 1 else f' -> ({", ".join([T] * nres)})'
        lhs = f'{res}{":" + str(nres) if nres > 1 else ""} = ' if nres else ''
        self.emit(f'{lhs}hlcf.for [{lov} to {hiv} step {stv} {pred} {op}] ({", ".join(f"{a} = {i} : {T}" for a, i in zip(args, inits))}){rt} {{'); self.ind += 1
        vis = outer + args
        w = self.effects(vis, r.randrange(1, 5), 1)
        nx = self.fresh('n')
        self.emit(f'{nx} = index.{op} {iv}, {stv}')
        vis2 = vis + w + [nx]
        if ENDS and r.random() < 0.15:
            self.exit_op(vis2)
        else:
            rv = [r.choice(vis2) for _ in range(nres)]; ov = [r.choice(vis2) for _ in range(noth)]
            tl = lambda vs: f'({", ".join(vs)} : {", ".join([T] * len(vs))})' if vs else '()'
            self.emit(f'hlcf.for.yield [induction_var ({nx} : {T})] [retvals {tl(rv)}] [iterargs {tl(ov)}]')
        self.ind -= 1
        attr = r.choice(['', '', '', ' {unrollLevel = #hlcf<unroll_level full>}', ' {unrollLevel = #hlcf<unroll_level full>}',
                         ' {unrollLevel = #hlcf<unroll_level 2>}', ' {unrollLevel = #hlcf<unroll_level 3>}', ' {unrollLevel = #hlcf<unroll_level 4>}'])
        self.emit('}' + attr)
        self.depth -= 1
        return [res] if nres == 1 else [f'{res}#{i}' for i in range(nres)]
    def func(self, name):
        r = self.r
        self.emit(f'kgen.func @{name}(%n: {T}, %m: {T}, %p: {PT}, %q: {PT}, %g: {BT}, %h: {BT}) -> {T} {{'); self.ind = 1
        vals = [0, 1, 2, 3, 4, 5, 7, 9, -1, -2, -3] + [MAXI - k for k in range(9)] + [MINI + k for k in range(9)]
        for v in vals:
            nm = f'%c{v}'.replace('-', 'm'); self.consts[v] = nm
            self.emit(f'{nm} = index.constant {v}')
        self.emit(f'%ct = kgen.param.constant: scalar<bool> = <true>')
        self.emit(f'%cf = kgen.param.constant: scalar<bool> = <false>')
        self.bools = r.choice([['%g', '%h'], ['%g', '%h', '%g', '%h', '%ct', '%cf'], ['%g', '%h', '%ct', '%cf', '%ct']])
        outer = ['%n', '%m', '%c0', '%c1', '%c2', '%c7']
        base = []
        if SLOTS:
            for i in range(r.choice([0, 1, 2])):
                s = f'%fs{i}'
                self.emit(f'{s} = pop.stack_allocation 1 x index')
                self.emit(f'pop.store {r.choice(outer)}, {s} : {PT}')
                base.append(s)
        self.slots = list(base)
        wrap_scope = r.random() < 0.45
        if wrap_scope:
            self.emit(f'%ws = hlcf.loop "inlined_cf_scope" () -> {T} {{'); self.ind += 1; self.scopes += 1
        outs = self.effects(outer, r.randrange(1, 4), 0)
        for _ in range(r.randrange(1, 3)): outs += self.for_loop(outer + outs)
        allv = outer + outs
        picks = [r.choice(allv) for _ in range(2)] + outs[-2:]
        self.emit(f'kgen.call @sink({", ".join(picks)}) : ({", ".join([T] * len(picks))}) -> ()')
        last = r.choice(allv)
        if wrap_scope:
            self.emit(f'hlcf.break "inlined_cf_scope" {last} : {T}'); self.ind -= 1; self.emit('}'); self.scopes -= 1
            last = '%ws'
        if base:
            ls = []
            for s in base:
                v = self.fresh('fl'); self.emit(f'{v} = pop.load {s} align<1> : {PT}'); ls.append(v)
            self.emit(f'kgen.call @sink2({", ".join(ls)}) : ({", ".join([T] * len(ls))}) -> ()')
        self.emit(f'hlcf.return {last} : {T}')
        self.ind = 0; self.emit('}')

def generate(seed):
    g = G(random.Random(seed)); g.ind = 0; g.func('f')
    return '\n'.join(g.lines) + '\n'
if __name__ == '__main__':
    import sys; print(generate(int(sys.argv[1])))
