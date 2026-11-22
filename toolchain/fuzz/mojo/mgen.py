#!/usr/bin/env python3
"""Random Mojo functions built from counted `while` loops (<, <=, >, >=, steps 1..3), `while ... else`,
flags set on a loop's exit path, early returns/breaks under flags or data, nested loops, and variables
whose address escapes into a call under a condition (so they stay stack slots until late)."""
import random, sys

class G:
    def __init__(self, r): self.r = r; self.L = []; self.ind = 1; self.nloop = 0
    def e(self, s): self.L.append('    ' * self.ind + s)
    def expr(self, depth=0):
        r = self.r; k = r.random()
        if k < 0.35 or depth > 1: return r.choice(self.vars + self.ivs + ['n', 'm'])
        if k < 0.5: return str(r.choice([0, 1, 2, 3, 5, 7]))
        return f'({self.expr(depth + 1)} {r.choice(["+", "-", "*"])} {self.expr(depth + 1)})'
    def cond(self):
        r = self.r; k = r.random()
        if k < 0.45 and self.flags: return r.choice(self.flags) if r.random() < 0.7 else f'not {r.choice(self.flags)}'
        if k < 0.6: return f'opaque({self.expr()}) == {r.choice([0, 1, 2])}'
        return f'{self.expr()} {r.choice(["<", ">", "==", "!=", "<=", ">="])} {self.expr()}'
    def stmt(self, depth, in_loop, allow_continue):
        r = self.r; k = r.random()
        if k < 0.2: self.e(f'{r.choice(self.vars)} = {self.expr()}'); return
        if k < 0.3: self.e(f'{r.choice(self.vars)} += {self.expr()}'); return
        if k < 0.42: self.e(f'use({self.expr()})'); return
        if k < 0.50: self.e(f'touch({r.choice(self.vars)})'); return
        if k < 0.62:
            self.e(f'if {self.cond()}:'); self.ind += 1
            for _ in range(r.randrange(0, 2)): self.stmt(depth + 1, in_loop, allow_continue)
            ex = r.random()
            if ex < 0.6: self.e(f'return {self.expr()}')
            elif in_loop and ex < 0.85: self.e('break')
            elif in_loop and allow_continue: self.e('continue')
            else: self.e(f'return {self.expr()}')
            self.ind -= 1
            if r.random() < 0.3:
                self.e('else:'); self.ind += 1
                self.stmt(depth + 1, in_loop, allow_continue); self.ind -= 1
            return
        if k < 0.75 and depth < 2:
            self.e(f'if {self.cond()}:'); self.ind += 1
            for _ in range(r.randrange(1, 3)): self.stmt(depth + 1, in_loop, allow_continue)
            self.ind -= 1
            if r.random() < 0.5:
                self.e('else:'); self.ind += 1
                for _ in range(r.randrange(1, 3)): self.stmt(depth + 1, in_loop, allow_continue)
                self.ind -= 1
            return
        if k < 0.93 and depth < 2 and self.nloop < 4:
            self.loop(depth, in_loop); return
        self.e(f'{r.choice(self.vars)} = {self.expr()}')
    def loop(self, depth, in_outer=False):
        r = self.r; self.nloop += 1
        iv = f'i{self.nloop}'; myiv = iv
        up = r.random() < 0.65
        step = r.choice([1, 1, 1, 2, 3])
        bound = r.choice(['n', 'm', 'n', 'm', '3', '5', '(n + m)'])
        if up:
            self.e(f'{iv} = {r.choice([0, 0, 1, 2])}'); cmp = r.choice(['<', '<', '<='])
        else:
            self.e(f'{iv} = {r.choice([5, 4, 7, "n", "m"])}'); cmp = r.choice(['>', '>', '>=']); bound = r.choice(['0', '1', 'n', 'm'])
        inc = f'{iv} {"+=" if up else "-="} {step}'
        SW = {"<": ">", "<=": ">=", ">": "<", ">=": "<="}
        self.e(f'while {iv} {cmp} {bound}:' if r.random() < 0.8 else f'while {bound} {SW[cmp]} {iv}:')
        self.ind += 1
        first = r.random() < 0.3
        if first: self.e(inc)
        myinc = inc
        for _ in range(r.randrange(0, 4)): self.stmt(depth + 1, True, first)
        if not first: self.e(myinc)
        self.ind -= 1
        if r.random() < 0.4:
            myloop = self.nloop
            self.e('else:'); self.ind += 1
            fl = f'd{myloop}'
            if r.random() < 0.6 and fl in self.allflags: self.e(f'{fl} = True')
            else: self.e(f'{r.choice(self.vars)} = {self.expr()}')
            for _ in range(r.randrange(0, 2)): self.stmt(depth + 1, in_outer, False)
            self.ind -= 1
            if fl in self.allflags and fl not in self.flags: self.flags.append(fl)
    def func(self, name):
        r = self.r
        self.e(f'@no_inline'); self.ind = 0
        self.L[-1] = '@no_inline'
        self.L.append(f'def {name}(n: Int, m: Int) -> Int:'); self.ind = 1
        self.vars = [f'v{i}' for i in range(r.randrange(2, 5))]
        self.ivs = ['i1', 'i2', 'i3', 'i4']
        for v in self.ivs: self.e(f'var {v} = 0')
        for v in self.vars: self.e(f'var {v} = {r.choice(["0", "1", "100", "n", "m", "7"])}')
        self.allflags = [f'd{i}' for i in range(1, 5)]
        self.flags = []
        for fl in self.allflags: self.e(f'var {fl} = False')
        for _ in range(r.randrange(2, 5)):
            if r.random() < 0.6 and self.nloop < 4: self.loop(0)
            else: self.stmt(0, False, False)
        self.e(f'return {" + ".join(self.vars)}')
        self.L.append('')

def generate(seed, nfuncs=10):
    r = random.Random(seed)
    L = ['@no_inline', 'def opaque(x: Int) -> Int:', '    return x', '', '@no_inline', 'def touch(mut x: Int):', '    x += 1', '',
         '@no_inline', 'def use(x: Int):', '    print("u", x)', '']
    for i in range(nfuncs):
        g = G(r); g.func(f'f{i}'); L += g.L
    L.append('def main():')
    L.append('    for n in range(0, 4):')
    L.append('        for m in range(0, 4):')
    for i in range(nfuncs):
        L.append(f'            print("f{i}", n, m, f{i}(opaque(n), opaque(m)))')
    return '\n'.join(L) + '\n'
if __name__ == '__main__':
    print(generate(int(sys.argv[1])))
