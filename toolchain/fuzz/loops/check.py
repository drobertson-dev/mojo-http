#!/usr/bin/env python3
"""A fixed, short run of the loop fuzzers, for the regression step.

Generates functions (range idioms, exit paths, nested exits, `<=` and `>=`
tests, constant conditions, stack slots, scopes of inlined calls, for-loops
written directly with bounds at the edges of 64 bits, bodies that leave on
their first pass), runs them through pipelines that raise, canonicalize,
unroll and lower the loops and through mem-2-reg, sccp, sroa, cse and
simplify-cf, and compares each function with its original on the
interpreter: results, calls and stores, and memory.

    check.py KGEN_OPT WORK_DIR [SEEDS]
"""
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
# drive.py: the generators of exit paths and range idioms.
RUNS = [
    ('raise-lower', 'gen2,lege'),
    ('realistic', 'gen2,lege,realistic'),
    ('unroll', 'gen2,lege,unroll3'),
    ('unroll-canonicalize', 'gen2,lege,unrollcanon'),
    ('index-unroll', 'gen3,lege'),
]
# drive2.py: generator, pipelines (named there), first seed.
RUNS2 = [
    ('gates', 'gen4', 'rcl,rc,rmcl,rcml,rcsl,rscl,rcfl,rcSl,o3,o1', 0),
    ('gates-no-try', 'gen4n', 'rcl,rmcl,rcsl,rscl,rcfl,rcSl,rchl,o3nom,r_o3nom,o3,r_o3,o1', 0),
    ('for-loops', 'gen6', 'l,cl,c,u0l,u1cl,u3cl,u4cl,cu4cl,scl,cscl,u3scl,fl,cfl,Sl,csel,o3xnom,o1xnom,hl', 0),
    ('for-loops-mem2reg', 'gen6e', 'mcl,cml,ml,o3x,o1x,u1scl,u4cl', 0),
    ('for-loops-edges', 'gen6x', 'u0l,u1cl,u3cl,u4cl,u4,cu4cl,u3scl,scl,l,cl', 0),
    ('for-loops-plain', 'gen6f', 'u0l,u1cl,u3cl,u4cl,cu4cl,cu1cl,u3scl,u1scl,scl', 10000),
]


def main():
    opt, work = sys.argv[1], sys.argv[2]
    seeds = int(sys.argv[3]) if len(sys.argv) > 3 else 400
    env = dict(os.environ, KGEN_OPT=opt)
    jobs = []
    for name, flags in RUNS:
        out = os.path.join(work, 'fuzz-' + name)
        os.makedirs(out, exist_ok=True)
        command = [sys.executable, '-B', os.path.join(HERE, 'drive.py'), '700000',
                   str(700000 + seeds), out, flags]
        jobs.append((name, 'problems=0, known for-yield crashes=0', command))
    for name, gen, pipes, first in RUNS2:
        out = os.path.join(work, 'fuzz-' + name)
        os.makedirs(out, exist_ok=True)
        command = [sys.executable, '-B', os.path.join(HERE, 'drive2.py'), str(first),
                   str(first + seeds), out, gen, pipes]
        jobs.append((name, 'problems {}', command))
    running = [(name, want, subprocess.Popen(command, env=env, stdout=subprocess.PIPE,
                                             stderr=subprocess.STDOUT, text=True))
               for name, want, command in jobs]
    bad = 0
    for name, want, process in running:
        text = process.communicate()[0].strip()
        lines = text.split('\n') if text else ['']
        ok = process.returncode == 0 and want in lines[-1] and \
            (len(lines) == 1 or want != 'problems {}')
        print(name, 'ok' if ok else 'FAILED', lines[-1], flush=True)
        if not ok:
            bad += 1
            print(text[-3000:])
    if bad:
        sys.exit(1)
    print('PASS loop fuzz')


if __name__ == '__main__':
    main()
