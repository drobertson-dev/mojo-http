#!/usr/bin/env python3
"""gen2 plus: gates that are constants (plain, or known only once a flag loop is raised), function-level
stack slots read at the end, and `inlined_cf_scope` loops that inner loops break out of."""
import random
import gen2
from gen2 import T, PT, BT

NOTRY = False

class G(gen2.G):
    SCOPE = 'inlined_cf_scope'
    def try_op(self, vis, depth, allow_loop):
        if NOTRY: return self.pure(vis)
        return super().try_op(vis, depth, allow_loop)
    def range_loop(self, outer):
        if NOTRY: return self.plain_loop(outer)
        return super().range_loop(outer)
    def nonlocal_exit(self, vis):
        r = self.r
        opts = ['return']
        if len(self.loops) >= 2: opts += ['break_outer', 'continue_outer']
        if any(L.get('scope') for L in self.loops): opts += ['scope', 'scope', 'scope']
        if self.tries: opts += ['raise', 'raise']
        k = r.choice(opts)
        g = r.choice(self.bools + [self.cond(vis)])
        self.emit(f'hlcf.if {g} {{'); self.ind += 1
        if k == 'return':
            self.emit(f'hlcf.return {r.choice(vis)} : {T}')
        elif k == 'raise':
            self.emit(f'lit.try.raise "{r.choice(self.tries)}" handler 0 {r.choice(vis)} : {T}')
        elif k == 'scope':
            self.emit(f'hlcf.break "{self.SCOPE}" {r.choice(vis)} : {T}')
        else:
            L = r.choice(self.loops[:-1])
            if L.get('scope'):
                self.emit(f'hlcf.break "{self.SCOPE}" {r.choice(vis)} : {T}')
            elif L['label'] is None or any(M['label'] == L['label'] for M in self.loops[self.loops.index(L) + 1:]):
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

    def scope_loop(self, vis, depth, allow_loop):
        r = self.r
        res = self.fresh('sc')
        self.emit(f'{res} = hlcf.loop "{self.SCOPE}" () -> {T} {{'); self.ind += 1
        self.loops.append(dict(label=self.SCOPE, args=[], iv=None, up=True, step='%c1', nres=1, scope=True))
        ns = len(self.slots)
        w = self.effects(vis, r.randrange(1, 4), depth + 1, allow_loop, True)
        self.emit(f'hlcf.break "{self.SCOPE}" {r.choice(vis + w)} : {T}')
        self.ind -= 1; self.emit('}')
        self.loops.pop(); del self.slots[ns:]
        return res

    def effect(self, vis, depth=0, allow_loop=True, exits=True):
        r = self.r; k = r.random()
        if k < 0.07 and self.slots:
            self.emit(f'pop.store {r.choice(vis)}, {r.choice(self.slots)} : {PT}'); return []
        if k < 0.11 and self.slots:
            v = self.fresh()
            self.emit(f'{v} = pop.load {r.choice(self.slots)} align<1> : {PT}'); return [v]
        if k < 0.16 and depth < 2 and allow_loop and len(self.loops) < 3 and self.nscope < 3:
            self.nscope += 1
            return [self.scope_loop(vis, depth, allow_loop)]
        return super().effect(vis, depth, allow_loop, exits)

    def flag_loop(self, name, value, bound):
        # a loop whose result is a constant only once the loop is raised
        i = self.fresh('fi'); k = self.fresh('fk'); nx = self.fresh('fn')
        self.emit(f'{name} = hlcf.loop ({i} = %c0 : {T}) -> {BT} {{'); self.ind += 1
        self.emit(f'{k} = pop.cmp lt({i}, {bound}) : <1, index>')
        self.emit(f'hlcf.if {k} {{'); self.ind += 1; self.emit('hlcf.yield'); self.ind -= 1
        self.emit('} else {'); self.ind += 1; self.emit(f'hlcf.break {value} : {BT}'); self.ind -= 1; self.emit('}')
        self.emit(f'{nx} = pop.add {i}, %c1 : {T}')
        self.emit(f'hlcf.continue {nx} : {T}')
        self.ind -= 1; self.emit('}')

    def func(self, name):
        r = self.r
        self.nloop = 0; self.ntry = 0; self.nscope = 0
        self.ptrs = ['%p', '%q']
        self.emit(f'kgen.func @{name}(%n: {T}, %m: {T}, %p: {PT}, %q: {PT}, %g: {BT}, %h: {BT}) -> {T} {{')
        self.ind = 1
        for k, v in [('c0', 0), ('c1', 1), ('c2', 2), ('c3', 3), ('c7', 7), ('cm1', -1)]:
            self.emit(f'%{k} = kgen.param.constant: scalar<index> = <{v}>')
        self.emit(f'%ct = kgen.param.constant: scalar<bool> = <true>')
        self.emit(f'%cf = kgen.param.constant: scalar<bool> = <false>')
        self.emit(f'%nn = pop.max %n, %c0 : {T}')
        self.emit(f'%mm = pop.max %c0, %m : {T}')
        mode = r.choice(['plain', 'plain', 'flag', 'flag', 'none'])
        if mode == 'plain': self.bools = ['%g', '%h', '%g', '%h', '%ct', '%cf', '%ct']
        elif mode == 'flag':
            self.flag_loop('%ctl', '%ct', r.choice(['%c2', '%nn']))
            self.flag_loop('%cfl', '%cf', r.choice(['%c2', '%mm']))
            self.bools = ['%g', '%h', '%g', '%h', '%ctl', '%cfl', '%ctl']
        else: self.bools = ['%g', '%h']
        self.consts = ['%c0', '%c1', '%c2', '%c3', '%c7']
        self.bounds = ['%n', '%m', '%c7', '%nn', '%c3']
        self.steps = ['%c1', '%c1', '%c2', '%c3']
        outer = ['%n', '%m', '%c0', '%c1', '%c2', '%c7']
        nslots = r.choice([0, 1, 2, 2])
        base = []
        for i in range(nslots):
            s = f'%fs{i}'
            self.emit(f'{s} = pop.stack_allocation 1 x scalar<index>')
            self.emit(f'pop.store {r.choice(outer)}, {s} : {PT}')
            base.append(s)
        self.slots = list(base)
        outs = []
        wrap_try = r.random() < 0.3 and not NOTRY
        wrap_scope = (not wrap_try) and r.random() < 0.4
        if wrap_try:
            lab = r.choice(['try0', 'try1', 'outer'])
            self.emit(f'%wt = lit.try "{lab}" -> {T} {{'); self.ind += 1; self.tries.append(lab)
        if wrap_scope:
            self.emit(f'%ws = hlcf.loop "{self.SCOPE}" () -> {T} {{'); self.ind += 1
            self.loops.append(dict(label=self.SCOPE, args=[], iv=None, up=True, step='%c1', nres=1, scope=True))
        for _ in range(r.randrange(1, 3)):
            if r.random() < 0.3: outs.append(self.range_loop(outer + outs))
            else: outs.append(self.plain_loop(outer + outs))
        self.emit(f'kgen.call @sink({", ".join(outs)}) : ({", ".join([T] * len(outs))}) -> ()')
        last = outs[-1]
        if wrap_try:
            self.emit(f'lit.try.yield {outs[-1]} : {T}'); self.ind -= 1; self.tries.pop()
            self.emit(f'}} except (%we: {T}) {{'); self.ind += 1
            self.emit(f'kgen.call @handler(%we) : ({T}) -> ()')
            self.emit(f'lit.try.yield %c7 : {T}'); self.ind -= 1
            self.emit(f'}} else (%wl: {T}) {{'); self.ind += 1
            self.emit(f'lit.try.yield %wl : {T}'); self.ind -= 1
            self.emit('}')
            last = '%wt'
        if wrap_scope:
            self.emit(f'hlcf.break "{self.SCOPE}" {outs[-1]} : {T}'); self.ind -= 1; self.emit('}')
            self.loops.pop()
            last = '%ws'
        if base:
            ls = []
            for s in base:
                v = self.fresh('fl'); self.emit(f'{v} = pop.load {s} align<1> : {PT}'); ls.append(v)
            self.emit(f'kgen.call @sink2({", ".join(ls)}) : ({", ".join([T] * len(ls))}) -> ()')
        self.emit(f'hlcf.return {last} : {T}')
        self.ind = 0; self.emit('}')

def generate(seed):
    g = G(random.Random(seed)); g.ind = 0
    g.func('f')
    return '\n'.join(g.lines) + '\n'

if __name__ == '__main__':
    import sys
    gen2.LEGE = True
    print(generate(int(sys.argv[1])))
