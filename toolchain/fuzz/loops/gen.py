#!/usr/bin/env python3
"""Random generator of loops in the shapes the raise-for-loops pass accepts (and near misses)."""
import random

T = '!kgen.scalar<index>'
PT = '!kgen.pointer<scalar<index>>'
BT = '!kgen.scalar<bool>'

class G:
    def __init__(self, rng):
        self.r = rng; self.n = 0; self.lines = []; self.ind = 1
    def fresh(self, p='v'):
        self.n += 1; return f'%{p}{self.n}'
    def emit(self, s): self.lines.append('  ' * self.ind + s)

    # ---- building blocks -------------------------------------------------
    def pure(self, vis):
        """Emit one effect-free op over visible int values; returns new value."""
        r = self.r; v = self.fresh()
        k = r.random()
        a, b = r.choice(vis), r.choice(vis)
        if k < 0.45:
            self.emit(f'{v} = pop.{r.choice(["add", "sub", "mul"])} {a}, {b} : {T}')
        elif k < 0.6 and self.ptrs:
            self.emit(f'{v} = pop.load {r.choice(self.ptrs)} align<1> : {PT}')
        elif k < 0.75:
            c = self.fresh('k')
            self.emit(f'{c} = pop.cmp {r.choice(["lt", "gt", "eq", "ne"])}({a}, {b}) : <1, index>')
            self.emit(f'{v} = pop.select {c}, {r.choice(vis)}, {r.choice(vis)} : {T}')
        else:
            g = r.choice(self.bools)
            self.emit(f'{v} = hlcf.if {g} -> {T} {{'); self.ind += 1
            x = self.pure_simple(vis); self.emit(f'hlcf.yield {x} : {T}'); self.ind -= 1
            self.emit('} else {'); self.ind += 1
            y = self.pure_simple(vis); self.emit(f'hlcf.yield {y} : {T}'); self.ind -= 1
            self.emit('}')
        return v
    def pure_simple(self, vis):
        r = self.r
        if r.random() < 0.3: return r.choice(vis)
        v = self.fresh(); a, b = r.choice(vis), r.choice(vis)
        if r.random() < 0.25 and self.ptrs:
            self.emit(f'{v} = pop.load {r.choice(self.ptrs)} align<1> : {PT}')
        else:
            self.emit(f'{v} = pop.{r.choice(["add", "sub", "mul"])} {a}, {b} : {T}')
        return v
    def effect(self, vis, depth=0, allow_loop=True):
        """Emit one op that may have effects; returns list of new visible values."""
        r = self.r; k = r.random()
        if k < 0.3:
            a = r.choice(vis)
            if r.random() < 0.5:
                self.emit(f'kgen.call @f{r.randrange(3)}({a}) : ({T}) -> ()'); return []
            v = self.fresh()
            self.emit(f'{v} = kgen.call @g{r.randrange(3)}({a}, {r.choice(vis)}) : ({T}, {T}) -> ({T})'); return [v]
        if k < 0.45 and self.ptrs:
            self.emit(f'pop.store {r.choice(vis)}, {r.choice(self.ptrs)} : {PT}'); return []
        if k < 0.7:
            return [self.pure(vis)]
        if k < 0.85 and depth < 2:
            g = r.choice(self.bools)
            if r.random() < 0.5:
                self.emit(f'hlcf.if {g} {{'); self.ind += 1
                self.effects(vis, r.randrange(3), depth + 1, allow_loop); self.emit('hlcf.yield'); self.ind -= 1
                self.emit('} else {'); self.ind += 1
                self.effects(vis, r.randrange(2), depth + 1, allow_loop); self.emit('hlcf.yield'); self.ind -= 1
                self.emit('}'); return []
            v = self.fresh()
            self.emit(f'{v} = hlcf.if {g} -> {T} {{'); self.ind += 1
            w = self.effects(vis, r.randrange(3), depth + 1, allow_loop); self.emit(f'hlcf.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
            self.emit('} else {'); self.ind += 1
            w = self.effects(vis, r.randrange(2), depth + 1, allow_loop); self.emit(f'hlcf.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
            self.emit('}'); return [v]
        if k < 0.93 and depth < 2 and allow_loop and self.loop_depth < 2:
            return [self.plain_loop(vis)]
        if depth < 2 and self.r.random() < 0.5:
            return [self.try_op(vis, depth)]
        return [self.pure(vis)]
    def effects(self, vis, count, depth=0, allow_loop=True):
        new = []
        for _ in range(count):
            new += self.effect(vis + new, depth, allow_loop)
        return new
    def try_op(self, vis, depth):
        r = self.r; self.ntry += 1; lab = f'try{self.ntry + 10}'; v = self.fresh('t')
        self.emit(f'{v} = lit.try "{lab}" -> {T} {{'); self.ind += 1
        w = self.effects(vis, r.randrange(2), depth + 1, False)
        self.emit(f'hlcf.if {r.choice(self.bools)} {{'); self.ind += 1
        w2 = self.effects(vis + w, r.randrange(2), depth + 1, False)
        self.emit(f'lit.try.raise "{lab}" handler 0 {r.choice(vis + w + w2)} : {T}'); self.ind -= 1
        self.emit('} else {'); self.ind += 1; self.emit('hlcf.yield'); self.ind -= 1; self.emit('}')
        self.emit(f'lit.try.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
        e = self.fresh('e')
        self.emit(f'}} except ({e}: {T}) {{'); self.ind += 1
        w = self.effects(vis + [e], r.randrange(2), depth + 1, False)
        self.emit(f'lit.try.yield {r.choice(vis + [e] + w)} : {T}'); self.ind -= 1
        l = self.fresh('l')
        self.emit(f'}} else ({l}: {T}) {{'); self.ind += 1
        self.emit(f'lit.try.yield {l} : {T}'); self.ind -= 1
        self.emit('}')
        return v

    # ---- a counted loop with an exit test --------------------------------
    def plain_loop(self, outer):
        r = self.r; self.loop_depth += 1
        self.nloop += 1
        label = r.choice([None, f'L{self.nloop}', '_loop_0'])
        ls = f' "{label}"' if label else ''
        nargs = r.randrange(1, 4)
        args = [self.fresh('a') for _ in range(nargs)]
        iv = r.randrange(nargs)
        inits = [r.choice(outer) for _ in range(nargs)]
        if r.random() < 0.7: inits[iv] = r.choice(self.consts)
        res = self.fresh('r'); has_res = r.random() < 0.8
        nres = r.randrange(1, 3) if has_res else 0
        rt = '' if not nres else f' -> {T}' if nres == 1 else f' -> ({", ".join([T] * nres)})'
        lhs = f'{res}{":" + str(nres) if nres > 1 else ""} = ' if nres else ''
        self.emit(f'{lhs}hlcf.loop{ls} ({", ".join(f"{a} = {i} : {T}" for a, i in zip(args, inits))}){rt} {{')
        self.ind += 1
        vis = outer + args
        pre = []
        for _ in range(r.randrange(4)): pre.append(self.pure(vis + pre))
        if r.random() < 0.05: pre += self.effect(vis + pre, 1, False)   # near miss: effect before test
        up = r.random() < 0.7
        bound = r.choice(self.bounds)
        c = self.fresh('k')
        pred, ops = ('lt', (args[iv], bound)) if up else ('gt', (args[iv], bound))
        if r.random() < 0.2: pred, ops = ('gt' if pred == 'lt' else 'lt'), (ops[1], ops[0])
        break_then = r.random() < 0.3
        if break_then:  # invert: the loop goes on while NOT cond... use the opposite predicate semantics
            pred = {'lt': 'gt', 'gt': 'lt'}[pred]   # exits when i > bound (up) -- still terminates for up-counting
        self.emit(f'{c} = pop.cmp {pred}({ops[0]}, {ops[1]}) : <1, index>')
        if_res = r.random() < 0.3
        ifv = self.fresh('y') if if_res else None
        self.emit(f'{ifv + " = " if if_res else ""}hlcf.if {c}{" -> " + T if if_res else ""} {{'); self.ind += 1
        def goon():
            w = self.effects(vis + pre, r.randrange(3) if r.random() < 0.5 else 0, 1, True)
            self.emit(f'hlcf.yield{" " + r.choice(vis + pre + w) + " : " + T if if_res else ""}')
        def exitp():
            w = self.effects(vis + pre, r.randrange(4), 0, True)
            if nres:
                vs = [r.choice(vis + pre + w) for _ in range(nres)]
                self.emit(f'hlcf.break{ls} {", ".join(vs)} : {", ".join([T] * nres)}')
            else:
                self.emit(f'hlcf.break{ls}')
        if break_then: exitp()
        else: goon()
        self.ind -= 1; self.emit('} else {'); self.ind += 1
        if break_then: goon()
        else: exitp()
        self.ind -= 1; self.emit('}')
        bodyvis = vis + pre + ([ifv] if if_res else [])
        rest = self.effects(bodyvis, r.randrange(4), 1, True)
        nxt = self.fresh('n')
        step = r.choice(self.steps)
        self.emit(f'{nxt} = pop.{"add" if up else "sub"} {args[iv]}, {step} : {T}')
        conts = []
        for k, a in enumerate(args):
            conts.append(nxt if k == iv else r.choice(bodyvis + rest))
        self.emit(f'hlcf.continue{ls} {", ".join(conts)} : {", ".join([T] * nargs)}')
        self.ind -= 1; self.emit('}')
        self.loop_depth -= 1
        if not nres:
            return r.choice(outer)
        return res if nres == 1 else f'{res}#{r.randrange(nres)}'

    # ---- the range-for idiom ----------------------------------------------
    def range_loop(self, outer):
        r = self.r; self.loop_depth += 1; self.nloop += 1; self.ntry += 1
        label = f'_loop_{self.nloop}'; tl = f'try{self.ntry}'
        acc, ctr = self.fresh('acc'), self.fresh('ctr')
        res = self.fresh('r')
        self.emit(f'{res} = hlcf.loop "{label}" ({acc} = {r.choice(outer)} : {T}, {ctr} = %c0 : {T}) -> {T} {{'); self.ind += 1
        vis = outer + [acc, ctr]
        pre = []
        for _ in range(r.randrange(2)): pre.append(self.pure(vis + pre))
        inc, done, sel = self.fresh('inc'), self.fresh('done'), self.fresh('sel')
        self.emit(f'{inc} = pop.add {ctr}, %c1 : {T}')
        self.emit(f'{done} = pop.cmp eq({ctr}, %nn) : <1, index>')
        self.emit(f'{sel} = pop.select {done}, {ctr}, {inc} : {T}')
        pre += [inc, sel]
        for _ in range(r.randrange(2)): pre.append(self.pure(vis + pre))
        t = self.fresh('t')
        self.emit(f'{t}:2 = lit.try "{tl}" -> {T}, {T} {{'); self.ind += 1
        tpre = []
        for _ in range(r.randrange(3)): tpre.append(self.pure(vis + pre + tpre))
        self.emit(f'hlcf.if {done} {{'); self.ind += 1
        lead = self.effects(vis + pre + tpre, r.randrange(3), 1, True)
        c1, c2 = r.choice(vis + pre + tpre + lead), r.choice(vis + pre + tpre + lead)
        self.emit(f'lit.try.raise "{tl}" handler 0 {c1}, {c2} : {T}, {T}'); self.ind -= 1
        self.emit('} else {'); self.ind += 1; self.emit('hlcf.yield'); self.ind -= 1; self.emit('}')
        self.emit(f'lit.try.yield {sel}, {ctr} : {T}, {T}'); self.ind -= 1
        ea, eb = self.fresh('ea'), self.fresh('eb')
        self.emit(f'}} except ({ea}: {T}, {eb}: {T}) {{'); self.ind += 1
        w = self.effects(vis + pre + [ea, eb], r.randrange(4), 0, True)
        self.emit(f'hlcf.break "{label}" {r.choice(vis + pre + [ea, eb] + w)} : {T}'); self.ind -= 1
        la, lb = self.fresh('la'), self.fresh('lb')
        self.emit(f'}} else ({la}: {T}, {lb}: {T}) {{'); self.ind += 1
        self.emit(f'lit.try.yield {la}, {lb} : {T}, {T}'); self.ind -= 1
        self.emit('}')
        bodyvis = vis + pre + [f'{t}#1']
        rest = self.effects(bodyvis, r.randrange(4), 1, True)
        self.emit(f'hlcf.continue "{label}" {r.choice(bodyvis + rest)}, {t}#0 : {T}, {T}')
        self.ind -= 1; self.emit('}')
        self.loop_depth -= 1
        return res

    def func(self, name):
        r = self.r
        self.loop_depth = 0; self.nloop = 0; self.ntry = 0
        self.ptrs = ['%p', '%q']; self.bools = ['%g', '%h']
        self.emit(f'kgen.func @{name}(%n: {T}, %m: {T}, %p: {PT}, %q: {PT}, %g: {BT}, %h: {BT}) -> {T} {{')
        self.ind = 1
        for k, v in [('c0', 0), ('c1', 1), ('c2', 2), ('c3', 3), ('c7', 7), ('cm1', -1)]:
            self.emit(f'%{k} = kgen.param.constant: scalar<index> = <{v}>')
        self.emit(f'%nn = pop.max %n, %c0 : {T}')
        self.consts = ['%c0', '%c1', '%c2', '%c3', '%c7']
        self.bounds = ['%n', '%m', '%c7', '%nn', '%c3']
        self.steps = ['%c1', '%c1', '%c2', '%c3']
        outer = ['%n', '%m', '%c0', '%c1', '%c2', '%c7']
        outs = []
        for _ in range(r.randrange(1, 3)):
            if r.random() < 0.4: outs.append(self.range_loop(outer + outs))
            else: outs.append(self.plain_loop(outer + outs))
        fin = self.fresh('fin')
        self.emit(f'kgen.call @sink({", ".join(outs)}) : ({", ".join([T] * len(outs))}) -> ()')
        self.emit(f'hlcf.return {outs[-1]} : {T}')
        self.ind = 0; self.emit('}')

def generate(seed):
    g = G(random.Random(seed)); g.ind = 0
    g.func('f')
    return '\n'.join(g.lines) + '\n'

if __name__ == '__main__':
    import sys
    print(generate(int(sys.argv[1])))
