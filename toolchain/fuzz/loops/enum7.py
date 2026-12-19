#!/usr/bin/env python3
"""Every combination of extra raises around a range-idiom loop: to the idiom's own label from the leading
ops, from the except region, from a nested try of the same label, from the rest of the body; with or
without an outer try of that label. Compares raise-for-loops (+lower-loops) with the original."""
import itertools, os, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import interp2 as interp
T = '!kgen.scalar<index>'
B = os.environ['KGEN_OPT']
def gen(name, f):
    L = []; e = L.append
    lab = 'try0'; olab = 'try0' if f['outer_same'] else 'outer'
    e(f'kgen.func @{name}(%end: {T}, %g: !kgen.scalar<bool>, %h: !kgen.scalar<bool>) -> {T} {{')
    e(f'  %c0 = kgen.param.constant: scalar<index> = <0>'); e(f'  %c1 = kgen.param.constant: scalar<index> = <1>'); e(f'  %c9 = kgen.param.constant: scalar<index> = <9>')
    e(f'  %n = pop.max %end, %c0 : {T}')
    e(f'  %o = lit.try "{olab}" -> {T} {{')
    e(f'    %r = hlcf.loop "_loop_0" (%acc = %c0 : {T}, %ctr = %c0 : {T}) -> {T} {{')
    e(f'      %0 = pop.add %ctr, %c1 : {T}'); e(f'      %1 = pop.cmp eq(%ctr, %n) : <1, index>'); e(f'      %2 = pop.select %1, %ctr, %0 : {T}')
    e(f'      %3:2 = lit.try "{lab}" -> {T}, {T} {{')
    e(f'        hlcf.if %1 {{')
    def raise_if(ind, cond, label, a, b):
        e(f'{ind}hlcf.if {cond} {{'); e(f'{ind}  kgen.call @mark({a}) : ({T}) -> ()'); e(f'{ind}  lit.try.raise "{label}" handler 0 {a}, {b} : {T}, {T}'); e(f'{ind}}} else {{'); e(f'{ind}  hlcf.yield'); e(f'{ind}}}')
    def nested_try(ind, cond, a):
        e(f'{ind}%nt{len(L)}:2 = lit.try "{lab}" -> {T}, {T} {{')
        raise_if(ind + '  ', cond, lab, a, '%c9')
        e(f'{ind}  lit.try.yield %c1, %c1 : {T}, {T}')
        e(f'{ind}}} except (%na{len(L)}: {T}, %nb{len(L)}: {T}) {{'); e(f'{ind}  kgen.call @nested_handler(%na{len(L) - 1}) : ({T}) -> ()'); e(f'{ind}  lit.try.yield %c0, %c0 : {T}, {T}')
        e(f'{ind}}} else (%nc{len(L)}: {T}, %nd{len(L)}: {T}) {{'); e(f'{ind}  lit.try.yield %nc{len(L) - 1}, %nd{len(L) - 1} : {T}, {T}'); e(f'{ind}}}')
    if f['lead_call']: e(f'          kgen.call @lead(%ctr) : ({T}) -> ()')
    if f['lead_raise']: raise_if('          ', '%g', lab, '%acc', '%c9')
    if f['lead_nested']: nested_try('          ', '%h', '%ctr')
    e(f'          lit.try.raise "{lab}" handler 0 %2, %ctr : {T}, {T}')
    e(f'        }} else {{'); e(f'          hlcf.yield'); e(f'        }}')
    e(f'        lit.try.yield %2, %ctr : {T}, {T}')
    e(f'      }} except (%a: {T}, %b: {T}) {{')
    if f['exc_call']: e(f'        kgen.call @else_clause(%a) : ({T}) -> ()')
    if f['exc_raise']: raise_if('        ', '%h', lab if f['outer_same'] else olab, '%b', '%acc')
    if f['exc_nested']: nested_try('        ', '%g', '%a')
    e(f'        hlcf.break "_loop_0" %acc : {T}')
    e(f'      }} else (%la: {T}, %lb: {T}) {{'); e(f'        lit.try.yield %la, %lb : {T}, {T}'); e(f'      }}')
    e(f'      %4 = pop.add %acc, %3#1 : {T}')
    e(f'      kgen.call @body(%3#1) : ({T}) -> ()')
    if f['rest_raise']:
        e(f'      %k = pop.cmp eq(%3#1, %c1) : <1, index>')
        e(f'      %gg = pop.select %k, %g, %k : !kgen.scalar<bool>')
        raise_if('      ', '%gg', olab, '%4', '%c9')
    e(f'      hlcf.continue "_loop_0" %4, %3#0 : {T}, {T}')
    e(f'    }}')
    e(f'    lit.try.yield %r : {T}')
    e(f'  }} except (%x: {T}, %y: {T}) {{'); e(f'    kgen.call @handler(%x, %y) : ({T}, {T}) -> ()'); e(f'    lit.try.yield %c9 : {T}')
    e(f'  }} else (%v: {T}) {{'); e(f'    lit.try.yield %v : {T}'); e(f'  }}')
    e(f'  hlcf.return %o : {T}'); e('}')
    return '\n'.join(L) + '\n'
KEYS = ['outer_same', 'lead_call', 'lead_raise', 'lead_nested', 'exc_call', 'exc_raise', 'exc_nested', 'rest_raise']
def beh(funcs, name):
    out = []
    for n in (-1, 0, 1, 2, 3):
        for g in (0, 1):
            for h in (0, 1):
                res, tr, _ = interp.run_func(funcs, name, [n, g, h], None, limit=100000)
                out.append((res, tr))
    return out
if __name__ == '__main__':
    work = sys.argv[1]; os.makedirs(work, exist_ok=True)
    combos = list(itertools.product([0, 1], repeat=len(KEYS)))
    text = ''.join(gen(f'f{i}', dict(zip(KEYS, c))) for i, c in enumerate(combos))
    path = os.path.join(work, 'enum7.mlir'); open(path, 'w').write(text)
    orig = interp.parse_module(text)
    for pipe in ('raise-for-loops', 'raise-for-loops, lower-loops', 'raise-for-loops, canonicalize, lower-loops', 'raise-for-loops, raise-for-loops, canonicalize, sccp, canonicalize, lower-loops'):
        p = subprocess.run([B, path, f'-pass-pipeline=builtin.module(kgen.func({pipe}))'], capture_output=True, text=True)
        if p.returncode != 0:
            print(pipe, 'TOOL FAILED', '\n'.join(l for l in p.stderr.split('\n') if 'Crashpad' not in l)[:1500]); continue
        new = interp.parse_module(p.stdout)
        nfor = p.stdout.count('hlcf.for ['); bad = 0; raised = 0
        for i, c in enumerate(combos):
            a = beh(orig, f'f{i}'); b = beh(new, f'f{i}')
            if a != b:
                bad += 1
                if bad <= 5:
                    k = [x != y for x, y in zip(a, b)].index(True)
                    print('MISMATCH', pipe, dict(zip(KEYS, c)), 'case', k, str(a[k])[:300], '=>', str(b[k])[:300])
        print(f'{pipe}: {len(combos)} functions, for-ops in output {nfor}, mismatches {bad}')
