#!/usr/bin/env python3
"""Third generator: builtin-index loops with constant bounds (so loop-unrolling applies), unroll attributes."""
import random
LEGE = False
T = 'index'; PT = '!kgen.pointer<index>'; BT = '!kgen.scalar<bool>'

class G:
    def __init__(self, rng):
        self.r = rng; self.n = 0; self.lines = []; self.ind = 1; self.depth = 0
    def fresh(self, p='v'):
        self.n += 1; return f'%{p}{self.n}'
    def emit(self, s): self.lines.append('  ' * self.ind + s)
    def pure(self, vis, simple=False):
        r = self.r; v = self.fresh(); k = r.random(); a, b = r.choice(vis), r.choice(vis)
        if simple and k < 0.3: return a
        if k < 0.55 or simple:
            self.emit(f'{v} = index.{r.choice(["add", "sub", "mul"])} {a}, {b}')
        elif k < 0.75:
            self.emit(f'{v} = pop.load {r.choice(["%p", "%q"])} align<1> : {PT}')
        else:
            self.emit(f'{v} = hlcf.if {r.choice(["%g", "%h"])} -> {T} {{'); self.ind += 1
            x = self.pure(vis, True); self.emit(f'hlcf.yield {x} : {T}'); self.ind -= 1
            self.emit('} else {'); self.ind += 1
            y = self.pure(vis, True); self.emit(f'hlcf.yield {y} : {T}'); self.ind -= 1
            self.emit('}')
        return v
    def effect(self, vis, depth=0):
        r = self.r; k = r.random()
        if k < 0.3:
            a = r.choice(vis)
            if r.random() < 0.5:
                self.emit(f'kgen.call @f{r.randrange(3)}({a}) : ({T}) -> ()'); return []
            v = self.fresh()
            self.emit(f'{v} = kgen.call @g{r.randrange(3)}({a}, {r.choice(vis)}) : ({T}, {T}) -> ({T})'); return [v]
        if k < 0.45:
            self.emit(f'pop.store {r.choice(vis)}, {r.choice(["%p", "%q"])} : {PT}'); return []
        if k < 0.65: return [self.pure(vis)]
        if k < 0.8 and depth < 2:
            v = self.fresh()
            self.emit(f'{v} = hlcf.if {r.choice(["%g", "%h"])} -> {T} {{'); self.ind += 1
            w = self.effects(vis, r.randrange(3), depth + 1); self.emit(f'hlcf.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
            self.emit('} else {'); self.ind += 1
            w = self.effects(vis, r.randrange(2), depth + 1); self.emit(f'hlcf.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
            self.emit('}'); return [v]
        if k < 0.92 and depth < 2 and self.depth < 2:
            return [self.loop(vis)]
        return [self.pure(vis)]
    def effects(self, vis, count, depth=0):
        new = []
        for _ in range(count): new += self.effect(vis + new, depth)
        return new
    def loop(self, outer):
        r = self.r; self.depth += 1
        nargs = r.randrange(1, 4); args = [self.fresh('a') for _ in range(nargs)]; iv = r.randrange(nargs)
        inits = [r.choice(outer) for _ in range(nargs)]
        up = r.random() < 0.7
        inits[iv] = r.choice(['%c0', '%c1', '%c2']) if up else r.choice(['%c7', '%c3', '%c2'])
        res = self.fresh('r'); nres = r.choice([0, 1, 1, 2])
        rt = '' if not nres else f' -> {T}' if nres == 1 else f' -> ({", ".join([T] * nres)})'
        lhs = f'{res}{":" + str(nres) if nres > 1 else ""} = ' if nres else ''
        self.emit(f'{lhs}hlcf.loop ({", ".join(f"{a} = {i} : {T}" for a, i in zip(args, inits))}){rt} {{'); self.ind += 1
        vis = outer + args; pre = []
        for _ in range(r.randrange(3)): pre.append(self.pure(vis + pre))
        bound = (r.choice(['%c7', '%c3', '%c2', '%c1', '%c0']) if up else r.choice(['%c0', '%c1', '%c2'])) if r.random() < 0.85 else '%n'
        t, c = self.fresh('k'), self.fresh('k')
        pred, ops = ('slt', (args[iv], bound)) if up else ('sgt', (args[iv], bound))
        if LEGE and r.random() < 0.5: pred = {'slt': 'sle', 'sgt': 'sge'}[pred]
        SW = {'slt': 'sgt', 'sgt': 'slt', 'sle': 'sge', 'sge': 'sle'}
        if r.random() < 0.2: pred, ops = SW[pred], (ops[1], ops[0])
        break_then = r.random() < 0.3
        if break_then: pred = SW[pred]
        self.emit(f'{t} = index.cmp {pred}({ops[0]}, {ops[1]})')
        self.emit(f'{c} = pop.cast_from_builtin {t} : i1 to {BT}')
        nif = r.choice([0, 0, 1]); ifv = self.fresh('y') if nif else None
        self.emit(f'{ifv + " = " if nif else ""}hlcf.if {c}{" -> " + T if nif else ""} {{'); self.ind += 1
        def goon():
            w = self.effects(vis + pre, r.randrange(3) if r.random() < 0.5 else 0, 1)
            self.emit('hlcf.yield' + (f' {r.choice(vis + pre + w)} : {T}' if nif else ''))
        def exitp():
            w = self.effects(vis + pre, r.randrange(4), 0)
            vs = [r.choice(vis + pre + w) for _ in range(nres)]
            self.emit('hlcf.break' + (f' {", ".join(vs)} : {", ".join([T] * nres)}' if nres else ''))
        (exitp if break_then else goon)()
        self.ind -= 1; self.emit('} else {'); self.ind += 1
        (goon if break_then else exitp)()
        self.ind -= 1; self.emit('}')
        bodyvis = vis + pre + ([ifv] if nif else [])
        rest = self.effects(bodyvis, r.randrange(4), 1)
        nxt = self.fresh('n'); step = r.choice(['%c1', '%c1', '%c2', '%c3'])
        self.emit(f'{nxt} = index.{"add" if up else "sub"} {args[iv]}, {step}')
        conts = [nxt if k == iv else r.choice(bodyvis + rest) for k in range(nargs)]
        self.emit(f'hlcf.continue {", ".join(conts)} : {", ".join([T] * nargs)}')
        self.ind -= 1
        attr = r.choice(['', '', ' {unrollLevel = #hlcf<unroll_level full>}', ' {unrollLevel = #hlcf<unroll_level 2>}', ' {unrollLevel = #hlcf<unroll_level 3>}'])
        self.emit('}' + attr)
        self.depth -= 1
        if not nres: return r.choice(outer)
        return res if nres == 1 else f'{res}#{r.randrange(nres)}'
    def func(self, name):
        r = self.r
        self.emit(f'kgen.func @{name}(%n: {T}, %m: {T}, %p: {PT}, %q: {PT}, %g: {BT}, %h: {BT}) -> {T} {{'); self.ind = 1
        for k, v in [('c0', 0), ('c1', 1), ('c2', 2), ('c3', 3), ('c7', 7)]:
            self.emit(f'%{k} = index.constant {v}')
        outer = ['%n', '%m', '%c0', '%c1', '%c2', '%c7']; outs = []
        for _ in range(r.randrange(1, 3)): outs.append(self.loop(outer + outs))
        self.emit(f'kgen.call @sink({", ".join(outs)}) : ({", ".join([T] * len(outs))}) -> ()')
        self.emit(f'hlcf.return {outs[-1]} : {T}')
        self.ind = 0; self.emit('}')

def generate(seed):
    g = G(random.Random(seed)); g.ind = 0; g.func('f')
    return '\n'.join(g.lines) + '\n'
if __name__ == '__main__':
    import sys; print(generate(int(sys.argv[1])))
