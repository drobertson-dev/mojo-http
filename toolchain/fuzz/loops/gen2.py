#!/usr/bin/env python3
"""Second generator: adds non-local exits (return, break/continue to outer loops, raise to outer try),
stack allocations, debug ops, label reuse, multi-result ifs, and more range-idiom variants."""
import random

T = '!kgen.scalar<index>'
PT = '!kgen.pointer<scalar<index>>'
BT = '!kgen.scalar<bool>'
LEGE = False
NOEXITS = False

class G:
    def __init__(self, rng):
        self.r = rng; self.n = 0; self.lines = []; self.ind = 1
        self.loops = []   # dicts: label, args, iv, up, step, nres
        self.tries = []   # labels of enclosing try regions we may raise to (with arity 1)
        self.slots = []
    def fresh(self, p='v'):
        self.n += 1; return f'%{p}{self.n}'
    def emit(self, s): self.lines.append('  ' * self.ind + s)

    def pure(self, vis, simple=False):
        r = self.r; v = self.fresh()
        k = r.random()
        a, b = r.choice(vis), r.choice(vis)
        if simple and k < 0.3: return a
        if k < 0.4 or simple and k < 0.8:
            self.emit(f'{v} = pop.{r.choice(["add", "sub", "mul"])} {a}, {b} : {T}')
        elif k < 0.55 or simple:
            self.emit(f'{v} = pop.load {r.choice(self.ptrs)} align<1> : {PT}')
        elif k < 0.7:
            c = self.fresh('k')
            self.emit(f'{c} = pop.cmp {r.choice(["lt", "gt", "eq", "ne"])}({a}, {b}) : <1, index>')
            self.emit(f'{v} = pop.select {c}, {r.choice(vis)}, {r.choice(vis)} : {T}')
        elif k < 0.75:
            self.emit('debuginfo.line_table_loc'); return a
        elif k < 0.9:
            g = r.choice(self.bools)
            two = r.random() < 0.3
            self.emit(f'{v}{":2" if two else ""} = hlcf.if {g} -> {T}{", " + T if two else ""} {{'); self.ind += 1
            x = self.pure(vis, True); x2 = self.pure(vis + [x], True)
            if r.random() < 0.2: self.emit('debuginfo.line_table_loc')
            self.emit(f'hlcf.yield {x}{", " + x2 if two else ""} : {T}{", " + T if two else ""}'); self.ind -= 1
            self.emit('} else {'); self.ind += 1
            y = self.pure(vis, True); y2 = self.pure(vis + [y], True)
            self.emit(f'hlcf.yield {y}{", " + y2 if two else ""} : {T}{", " + T if two else ""}'); self.ind -= 1
            self.emit('}')
            if two: return f'{v}#{r.randrange(2)}'
        else:
            # a stack slot: returns an int value but registers the slot for later stores/loads
            s = self.fresh('s')
            self.emit(f'{s} = pop.stack_allocation 1 x scalar<index>')
            self.slots.append(s)
            return a
        return v

    def nonlocal_exit(self, vis):
        """Emit a conditional non-local exit nested under an if."""
        r = self.r
        opts = ['return']
        if len(self.loops) >= 2: opts += ['break_outer', 'continue_outer']
        if self.tries: opts += ['raise', 'raise']
        k = r.choice(opts)
        g = r.choice(self.bools + [self.cond(vis)])
        self.emit(f'hlcf.if {g} {{'); self.ind += 1
        if k == 'return':
            self.emit(f'hlcf.return {r.choice(vis)} : {T}')
        elif k == 'raise':
            self.emit(f'lit.try.raise "{r.choice(self.tries)}" handler 0 {r.choice(vis)} : {T}')
        else:
            L = r.choice(self.loops[:-1])
            if L['label'] is None or any(M['label'] == L['label'] for M in self.loops[self.loops.index(L) + 1:]):
                self.emit(f'hlcf.return {r.choice(vis)} : {T}')
            elif k == 'break_outer':
                vs = [r.choice(vis) for _ in range(L['nres'])]
                self.emit(f'hlcf.break "{L["label"]}"' + (f' {", ".join(vs)} : {", ".join([T] * len(vs))}' if vs else ''))
            else:
                nx = self.fresh('nx')
                self.emit(f'{nx} = pop.{"add" if L["up"] else "sub"} {L["args"][L["iv"]]}, {L["step"]} : {T}')
                vs = [nx if i == L['iv'] else r.choice(vis) for i in range(len(L['args']))]
                self.emit(f'hlcf.continue "{L["label"]}" {", ".join(vs)} : {", ".join([T] * len(vs))}')
        self.ind -= 1
        self.emit('} else {'); self.ind += 1; self.emit('hlcf.yield'); self.ind -= 1; self.emit('}')

    def cond(self, vis):
        r = self.r; c = self.fresh('k')
        self.emit(f'{c} = pop.cmp {r.choice(["lt", "gt", "eq", "ne"])}({r.choice(vis)}, {r.choice(vis)}) : <1, index>')
        return c

    def effect(self, vis, depth=0, allow_loop=True, exits=True):
        r = self.r; k = r.random()
        if k < 0.25:
            a = r.choice(vis)
            if r.random() < 0.5:
                self.emit(f'kgen.call @f{r.randrange(3)}({a}) : ({T}) -> ()'); return []
            v = self.fresh()
            self.emit(f'{v} = kgen.call @g{r.randrange(3)}({a}, {r.choice(vis)}) : ({T}, {T}) -> ({T})'); return [v]
        if k < 0.4:
            self.emit(f'pop.store {r.choice(vis)}, {r.choice(self.ptrs + self.slots)} : {PT}'); return []
        if k < 0.45 and self.slots:
            v = self.fresh()
            self.emit(f'{v} = pop.load {r.choice(self.slots)} align<1> : {PT}'); return [v]
        if k < 0.6:
            return [self.pure(vis)]
        if k < 0.68 and exits and not NOEXITS:
            self.nonlocal_exit(vis); return []
        if k < 0.82 and depth < 2:
            g = r.choice(self.bools + [self.cond(vis)])
            ns = len(self.slots)
            if r.random() < 0.5:
                self.emit(f'hlcf.if {g} {{'); self.ind += 1
                self.effects(vis, r.randrange(3), depth + 1, allow_loop, exits); self.emit('hlcf.yield'); self.ind -= 1
                del self.slots[ns:]
                self.emit('} else {'); self.ind += 1
                self.effects(vis, r.randrange(2), depth + 1, allow_loop, exits); self.emit('hlcf.yield'); self.ind -= 1
                del self.slots[ns:]
                self.emit('}'); return []
            v = self.fresh()
            self.emit(f'{v} = hlcf.if {g} -> {T} {{'); self.ind += 1
            w = self.effects(vis, r.randrange(3), depth + 1, allow_loop, exits); self.emit(f'hlcf.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
            del self.slots[ns:]
            self.emit('} else {'); self.ind += 1
            w = self.effects(vis, r.randrange(2), depth + 1, allow_loop, exits); self.emit(f'hlcf.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
            del self.slots[ns:]
            self.emit('}'); return [v]
        if k < 0.92 and depth < 2 and allow_loop and len(self.loops) < 3:
            if r.random() < 0.3: return [self.range_loop(vis)]
            return [self.plain_loop(vis)]
        if depth < 2 and r.random() < 0.6:
            return [self.try_op(vis, depth, allow_loop)]
        return [self.pure(vis)]
    def effects(self, vis, count, depth=0, allow_loop=True, exits=True):
        new = []
        for _ in range(count):
            new += self.effect(vis + new, depth, allow_loop, exits)
        return new

    def try_op(self, vis, depth, allow_loop):
        r = self.r; self.ntry += 1
        lab = r.choice([f'try{self.ntry + 10}', 'try0', 'try1']); v = self.fresh('t')
        ns = len(self.slots)
        self.emit(f'{v} = lit.try "{lab}" -> {T} {{'); self.ind += 1
        self.tries.append(lab)
        w = self.effects(vis, r.randrange(3), depth + 1, allow_loop)
        self.emit(f'hlcf.if {r.choice(self.bools)} {{'); self.ind += 1
        w2 = self.effects(vis + w, r.randrange(2), depth + 1, False)
        self.emit(f'lit.try.raise "{lab}" handler 0 {r.choice(vis + w + w2)} : {T}'); self.ind -= 1
        self.emit('} else {'); self.ind += 1; self.emit('hlcf.yield'); self.ind -= 1; self.emit('}')
        self.emit(f'lit.try.yield {r.choice(vis + w)} : {T}'); self.ind -= 1
        self.tries.pop(); del self.slots[ns:]
        e = self.fresh('e')
        self.emit(f'}} except ({e}: {T}) {{'); self.ind += 1
        # inside the except region a raise to the same label would target this try again: hide equal labels
        saved = self.tries; self.tries = [t for t in self.tries if t != lab]
        w = self.effects(vis + [e], r.randrange(2), depth + 1, False)
        self.tries = saved
        self.emit(f'lit.try.yield {r.choice(vis + [e] + w)} : {T}'); self.ind -= 1
        del self.slots[ns:]
        l = self.fresh('l')
        self.emit(f'}} else ({l}: {T}) {{'); self.ind += 1
        self.emit(f'lit.try.yield {l} : {T}'); self.ind -= 1
        self.emit('}')
        return v

    def plain_loop(self, outer):
        r = self.r
        self.nloop += 1
        label = r.choice([None, f'L{self.nloop}', '_loop_0', '_loop_0', '_loop_1'])
        ls = f' "{label}"' if label else ''
        nargs = r.randrange(1, 4)
        args = [self.fresh('a') for _ in range(nargs)]
        iv = r.randrange(nargs)
        inits = [r.choice(outer) for _ in range(nargs)]
        if r.random() < 0.7: inits[iv] = r.choice(self.consts)
        res = self.fresh('r')
        nres = r.choice([0, 1, 1, 1, 2])
        rt = '' if not nres else f' -> {T}' if nres == 1 else f' -> ({", ".join([T] * nres)})'
        lhs = f'{res}{":" + str(nres) if nres > 1 else ""} = ' if nres else ''
        self.emit(f'{lhs}hlcf.loop{ls} ({", ".join(f"{a} = {i} : {T}" for a, i in zip(args, inits))}){rt} {{')
        self.ind += 1
        up = r.random() < 0.7
        step = r.choice(self.steps)
        ctx = dict(label=label, args=args, iv=iv, up=up, step=step, nres=nres)
        self.loops.append(ctx)
        ns = len(self.slots)
        vis = outer + args
        pre = []
        for _ in range(r.randrange(4)): pre.append(self.pure(vis + pre))
        if r.random() < 0.04: pre += self.effect(vis + pre, 1, False, False)
        bound = r.choice(self.bounds + outer)
        if r.random() < 0.1 and nargs > 1:
            bound = args[(iv + 1) % nargs]; ctx['keep'] = (iv + 1) % nargs   # loop-invariant argument as bound
        c = self.fresh('k')
        pred, ops = ('lt', (args[iv], bound)) if up else ('gt', (args[iv], bound))
        if LEGE and r.random() < 0.5: pred = {'lt': 'le', 'gt': 'ge'}[pred]
        SW = {'lt': 'gt', 'gt': 'lt', 'le': 'ge', 'ge': 'le'}
        if r.random() < 0.2: pred, ops = SW[pred], (ops[1], ops[0])
        break_then = r.random() < 0.3
        if break_then: pred = SW[pred]
        self.emit(f'{c} = pop.cmp {pred}({ops[0]}, {ops[1]}) : <1, index>')
        nif = r.choice([0, 0, 1, 2])
        ifv = self.fresh('y') if nif else None
        ifres = [] if not nif else [ifv] if nif == 1 else [f'{ifv}#0', f'{ifv}#1']
        self.emit(f'{ifv + (":2" if nif == 2 else "") + " = " if nif else ""}hlcf.if {c}{" -> " + ", ".join([T] * nif) if nif else ""} {{'); self.ind += 1
        def goon():
            n2 = len(self.slots)
            w = self.effects(vis + pre, r.randrange(3) if r.random() < 0.5 else 0, 1, True)
            ys = [r.choice(vis + pre + w) for _ in range(nif)]
            self.emit('hlcf.yield' + (f' {", ".join(ys)} : {", ".join([T] * nif)}' if nif else ''))
            del self.slots[n2:]
        def exitp():
            n2 = len(self.slots)
            w = self.effects(vis + pre, r.randrange(4), 0, True)
            vs = [r.choice(vis + pre + w) for _ in range(nres)]
            brl = ls if r.random() < 0.7 else ''
            self.emit(f'hlcf.break{brl}' + (f' {", ".join(vs)} : {", ".join([T] * nres)}' if nres else ''))
            del self.slots[n2:]
        if break_then: exitp()
        else: goon()
        self.ind -= 1; self.emit('} else {'); self.ind += 1
        if break_then: goon()
        else: exitp()
        self.ind -= 1; self.emit('}')
        bodyvis = vis + pre + ifres
        rest = self.effects(bodyvis, r.randrange(4), 1, True)
        nxt = self.fresh('n')
        self.emit(f'{nxt} = pop.{"add" if up else "sub"} {args[iv]}, {step} : {T}')
        conts = []
        for k, a in enumerate(args):
            conts.append(nxt if k == iv else a if ctx.get('keep') == k else r.choice(bodyvis + rest))
        cl = ls if r.random() < 0.7 else ''
        self.emit(f'hlcf.continue{cl} {", ".join(conts)} : {", ".join([T] * nargs)}')
        self.ind -= 1; self.emit('}')
        self.loops.pop(); del self.slots[ns:]
        if not nres: return r.choice(outer)
        return res if nres == 1 else f'{res}#{r.randrange(nres)}'

    def range_loop(self, outer):
        r = self.r; self.nloop += 1; self.ntry += 1
        label = r.choice([f'_loop_{self.nloop}', '_loop_0']); tl = r.choice([f'try{self.ntry}', 'try0', 'try1'])
        acc, ctr = self.fresh('acc'), self.fresh('ctr')
        res = self.fresh('r')
        extra = r.random() < 0.15   # a third value carried through the try: the pass must leave it alone
        self.emit(f'{res} = hlcf.loop "{label}" ({acc} = {r.choice(outer)} : {T}, {ctr} = %c0 : {T}) -> {T} {{'); self.ind += 1
        ctx = dict(label=label, args=[acc, ctr], iv=1, up=True, step='%c1', nres=1)
        self.loops.append(ctx)
        ns = len(self.slots)
        vis = outer + [acc, ctr]
        pre = []
        for _ in range(r.randrange(2)): pre.append(self.pure(vis + pre))
        inc, done, sel = self.fresh('inc'), self.fresh('done'), self.fresh('sel')
        nb = r.choice(['%nn', '%nn', '%nn', '%c3', '%mm'])
        self.emit(f'{inc} = pop.add {ctr}, %c1 : {T}')
        self.emit(f'{done} = pop.cmp eq({ctr}, {nb}) : <1, index>')
        self.emit(f'{sel} = pop.select {done}, {ctr}, {inc} : {T}')
        pre += [inc, sel]
        for _ in range(r.randrange(2)): pre.append(self.pure(vis + pre))
        t = self.fresh('t')
        nt = 3 if extra else 2
        self.emit(f'{t}:{nt} = lit.try "{tl}" -> {", ".join([T] * nt)} {{'); self.ind += 1
        nt0 = len(self.slots)
        tpre = []
        for _ in range(r.randrange(3)): tpre.append(self.pure(vis + pre + tpre))
        self.emit(f'hlcf.if {done} {{'); self.ind += 1
        # leading ops may raise only to outer tries with a different label
        saved = self.tries; self.tries = [x for x in self.tries if x != tl]
        n2 = len(self.slots)
        lead = self.effects(vis + pre + tpre, r.randrange(3), 1, True)
        cs = [r.choice(vis + pre + tpre + lead) for _ in range(nt)]
        self.emit(f'lit.try.raise "{tl}" handler 0 {", ".join(cs)} : {", ".join([T] * nt)}'); self.ind -= 1
        del self.slots[n2:]
        self.emit('} else {'); self.ind += 1
        if r.random() < 0.2: self.emit('debuginfo.line_table_loc')
        self.emit('hlcf.yield'); self.ind -= 1; self.emit('}')
        tpost = []
        for _ in range(r.randrange(2)): tpost.append(self.pure(vis + pre + tpre + tpost))
        ys = [r.choice([sel, sel, inc]), ctr] + ([acc] if extra else [])
        self.emit(f'lit.try.yield {", ".join(ys)} : {", ".join([T] * nt)}'); self.ind -= 1
        del self.slots[nt0:]
        eas = [self.fresh('ea') for _ in range(nt)]
        self.emit(f'}} except ({", ".join(f"{e}: {T}" for e in eas)}) {{'); self.ind += 1
        n2 = len(self.slots)
        w = self.effects(vis + pre + eas, r.randrange(4), 0, True)
        brl = f' "{label}"' if r.random() < 0.7 else ''
        self.emit(f'hlcf.break{brl} {r.choice(vis + pre + eas + w)} : {T}'); self.ind -= 1
        del self.slots[n2:]
        self.tries = saved
        las = [self.fresh('la') for _ in range(nt)]
        self.emit(f'}} else ({", ".join(f"{e}: {T}" for e in las)}) {{'); self.ind += 1
        self.emit(f'lit.try.yield {", ".join(las)} : {", ".join([T] * nt)}'); self.ind -= 1
        self.emit('}')
        bodyvis = vis + pre + [f'{t}#1'] + ([f'{t}#2'] if extra else [])
        rest = self.effects(bodyvis, r.randrange(4), 1, True)
        self.emit(f'hlcf.continue "{label}" {r.choice(bodyvis + rest)}, {t}#0 : {T}, {T}')
        self.ind -= 1; self.emit('}')
        self.loops.pop(); del self.slots[ns:]
        return res

    def func(self, name):
        r = self.r
        self.nloop = 0; self.ntry = 0
        self.ptrs = ['%p', '%q']; self.bools = ['%g', '%h']
        self.emit(f'kgen.func @{name}(%n: {T}, %m: {T}, %p: {PT}, %q: {PT}, %g: {BT}, %h: {BT}) -> {T} {{')
        self.ind = 1
        for k, v in [('c0', 0), ('c1', 1), ('c2', 2), ('c3', 3), ('c7', 7), ('cm1', -1)]:
            self.emit(f'%{k} = kgen.param.constant: scalar<index> = <{v}>')
        self.emit(f'%nn = pop.max %n, %c0 : {T}')
        self.emit(f'%mm = pop.max %c0, %m : {T}')
        self.consts = ['%c0', '%c1', '%c2', '%c3', '%c7']
        self.bounds = ['%n', '%m', '%c7', '%nn', '%c3']
        self.steps = ['%c1', '%c1', '%c2', '%c3']
        outer = ['%n', '%m', '%c0', '%c1', '%c2', '%c7']
        outs = []
        wrap_try = r.random() < 0.4
        if wrap_try:
            lab = r.choice(['try0', 'try1', 'outer'])
            self.emit(f'%wt = lit.try "{lab}" -> {T} {{'); self.ind += 1; self.tries.append(lab)
        for _ in range(r.randrange(1, 3)):
            if r.random() < 0.4: outs.append(self.range_loop(outer + outs))
            else: outs.append(self.plain_loop(outer + outs))
        self.emit(f'kgen.call @sink({", ".join(outs)}) : ({", ".join([T] * len(outs))}) -> ()')
        if wrap_try:
            self.emit(f'lit.try.yield {outs[-1]} : {T}'); self.ind -= 1; self.tries.pop()
            self.emit(f'}} except (%we: {T}) {{'); self.ind += 1
            self.emit(f'kgen.call @handler(%we) : ({T}) -> ()')
            self.emit(f'lit.try.yield %c7 : {T}'); self.ind -= 1
            self.emit(f'}} else (%wl: {T}) {{'); self.ind += 1
            self.emit(f'lit.try.yield %wl : {T}'); self.ind -= 1
            self.emit('}')
            self.emit(f'hlcf.return %wt : {T}')
        else:
            self.emit(f'hlcf.return {outs[-1]} : {T}')
        self.ind = 0; self.emit('}')

def generate(seed):
    g = G(random.Random(seed)); g.ind = 0
    g.func('f')
    return '\n'.join(g.lines) + '\n'

if __name__ == '__main__':
    import sys
    print(generate(int(sys.argv[1])))
