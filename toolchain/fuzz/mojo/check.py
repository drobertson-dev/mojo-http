#!/usr/bin/env python3
"""A fixed, short run of the Mojo-level loop fuzzer, for the regression step.

Generates Mojo programs (counted `while` loops with `<`, `<=`, `>`, `>=`
tests, `while ... else`, flags set on a loop's way out, early returns and
breaks under flags or data, nested loops, variables whose address escapes
into a call), builds each at -O0, -O1 and -O3 with the compiler given, and
compares what the optimized programs print with what the -O0 one prints.

    check.py WORK_DIR SEEDS COMPILER [ARG ...]

COMPILER and its arguments are the command that stands for `mojo`.
"""
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
LEVELS = ('-O0', '-O1', '-O3')


def one(job):
    generator, seed, work, compiler = job
    directory = os.path.join(work, f'{generator}-{seed}')
    os.makedirs(directory, exist_ok=True)
    source = os.path.join(directory, 'p.mojo')
    with open(source, 'w') as stream:
        subprocess.run([sys.executable, '-B', os.path.join(HERE, generator + '.py'), str(seed)],
                       stdout=stream, check=True)
    env = dict(os.environ, MODULAR_CACHE_DIR=os.path.join(directory, 'cache'))
    outputs = {}
    for level in LEVELS:
        binary = os.path.join(directory, 'p' + level)
        built = subprocess.run([*compiler, 'build', level, source, '-o', binary], env=env,
                               capture_output=True, text=True)
        if built.returncode != 0:
            return f'{generator} {seed} {level}: does not build: ' + (built.stderr or built.stdout)[-600:]
        try:
            ran = subprocess.run([binary], capture_output=True, text=True, timeout=20)
            outputs[level] = (ran.returncode, ran.stdout)
        except subprocess.TimeoutExpired:
            outputs[level] = ('timeout', '')
    for level in LEVELS[1:]:
        if outputs[level] != outputs[LEVELS[0]]:
            return (f'{generator} {seed}: {level} differs from {LEVELS[0]}: '
                    f'{outputs[level]!r:.300} against {outputs[LEVELS[0]]!r:.300} ({source})')
    return None


def main():
    work, seeds, compiler = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
    os.makedirs(work, exist_ok=True)
    jobs = [(generator, seed, work, compiler)
            for generator in ('mgen', 'mgen_nt') for seed in range(900000, 900000 + seeds)]
    with ThreadPoolExecutor(max_workers=4) as pool:
        problems = [result for result in pool.map(one, jobs) if result]
    for problem in problems:
        print(problem, flush=True)
    if problems:
        sys.exit(f'FAIL mojo loop fuzz: {len(problems)} of {len(jobs)} programs')
    print(f'PASS mojo loop fuzz: {len(jobs)} programs the same at -O0, -O1 and -O3')


if __name__ == '__main__':
    main()
