#!/usr/bin/env python3
"""Check that the passes over loops keep what a function does.

Runs the raise-for-loops, loop-unrolling, lower-loops and HLCF canonicalizer
test files of the source compiler, counts the passes of every counted loop
the raise pass may meet (loop-pass-counts.py), checks that no loop that
never ends is erased (loop-removal-check.py), compares generated functions
before and after the passes on an interpreter (fuzz/loops/check.py), builds
and runs the loop-exit, loop-bounds and known-exits probes at -O0, at -O3
and under the address sanitizer, and compares generated Mojo programs at
-O0, -O1 and -O3 (fuzz/mojo/check.py).
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'toolchain/checks'))
from candidate_config import candidate_manifest
from sanitizer_runtime import configure, link_flags


def sha(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('label')
    p.add_argument('manifest', nargs='?', type=Path)
    p.add_argument('--without-fuzz', action='store_true',
                   help='leave out the two fuzzers (the long steps)')
    args = p.parse_args()
    if not re.fullmatch(r'[A-Za-z0-9_-]+', args.label):
        p.error('use a fresh simple result label')
    manifest = (args.manifest or candidate_manifest(ROOT)).resolve(strict=True)
    out = ROOT / 'build/toolchain/results' / args.label
    out.mkdir(parents=True, exist_ok=False)
    probes = {
        'loop-exit': 'PASS loop exits: effects, nested tests, exit-path values, iterators, else clauses, early returns',
        'loop-bounds': 'PASS loop bounds:',
        'known-exits': 'PASS known exits:',
    }
    counts = ROOT / 'toolchain/checks/loop-pass-counts.py'
    removal = ROOT / 'toolchain/checks/loop-removal-check.py'
    fuzz = ROOT / 'toolchain/fuzz/loops'
    mojo_fuzz = ROOT / 'toolchain/fuzz/mojo'
    fuzz_files = [*sorted(fuzz.glob('*.py')), *sorted(mojo_fuzz.glob('*.py'))]
    source = Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE',
                                 ROOT / 'build/toolchain/work/modular-1.2')).resolve(strict=True)
    opt = source / 'bazel-bin/Mojo/tools/kgen-opt/kgen-opt'
    check = source / 'bazel-bin/external/+llvm_configure+llvm-project/llvm/FileCheck'
    ir = source / 'Mojo/test/kgen/transforms/raise-for-loops.mlir'
    unrolling = source / 'Mojo/test/kgen/transforms/loop-unrolling.mlir'
    lowering = source / 'Mojo/test/kgen/transforms/lower-loops.mlir'
    canonical = source / 'Mojo/test/kgen/hlcf-ir/hlcf-canonicalize.mlir'
    inputs = {str(path): sha(path)
              for path in (*(ROOT / 'toolchain/probes' / (name + '.mojo') for name in probes),
                           counts, removal, *fuzz_files, ir, unrolling, lowering, canonical,
                           Path(__file__))}
    record = dict(host=platform.platform(), manifest=json.loads(manifest.read_text()),
                  manifest_sha256=sha(manifest), inputs=inputs, kgen_opt_sha256=sha(opt),
                  commands=[], passed=False)
    env = dict(os.environ, MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest))
    base = [sys.executable, str(ROOT / 'toolchain/checks/candidate-mojo.py')]

    def save():
        (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')

    def run(name, command, environment, expected=None, stdout=None, timeout=300):
        log = out / (name + '.log')
        with log.open('wb') as stream:
            result = subprocess.run(command, cwd=ROOT, env=environment,
                                    stdout=stdout or stream, stderr=stream, timeout=timeout)
        text = log.read_text()
        passed = result.returncode == 0
        passed &= expected is None or expected in text
        passed &= 'Assertion failed:' not in text and 'Stack dump:' not in text
        record['commands'].append(dict(name=name, command=command, exit_code=result.returncode,
                                       log=log.name, log_sha256=sha(log), passed=passed))
        save()
        print(name, 'PASS' if passed else 'FAIL', flush=True)
        if not passed:
            raise RuntimeError(name + ' failed; see ' + str(log))

    save()
    raised = out / 'raise-for-loops.mlir'
    with raised.open('wb') as stream:
        run('ir-raise', [str(opt), str(ir), '-raise-for-loops', '-split-input-file'], env,
            stdout=stream)
    run('ir-check', [str(check), str(ir), '--input-file=' + str(raised)], env)
    unrolled = out / 'loop-unrolling.mlir'
    with unrolled.open('wb') as stream:
        run('ir-unroll', [str(opt), str(unrolling),
                          "-pass-pipeline=builtin.module(kgen.func(loop-unrolling, canonicalize))"],
            env, stdout=stream)
    run('ir-unroll-check', [str(check), str(unrolling), '--input-file=' + str(unrolled)], env)
    lowered = out / 'lower-loops.mlir'
    with lowered.open('wb') as stream:
        run('ir-lower', [str(opt), str(lowering),
                         "-pass-pipeline=builtin.module(kgen.func(lower-loops, canonicalize))"],
            env, stdout=stream)
    run('ir-lower-check', [str(check), str(lowering), '--input-file=' + str(lowered)], env)
    canonicalized = out / 'hlcf-canonicalize.mlir'
    with canonicalized.open('wb') as stream:
        run('ir-canonicalize', [str(opt), str(canonical), '-canonicalize',
                                '-allow-unregistered-dialect'], env, stdout=stream)
    run('ir-canonicalize-check', [str(check), str(canonical),
                                  '--input-file=' + str(canonicalized)], env)
    run('ir-pass-counts', [sys.executable, '-B', str(counts), str(opt), str(out)], env,
        'PASS loop pass counts')
    run('ir-loop-removal', [sys.executable, '-B', str(removal), str(opt), str(out / 'removal')],
        env, 'PASS loop removal')
    if not args.without_fuzz:
        run('ir-fuzz', [sys.executable, '-B', str(fuzz / 'check.py'), str(opt), str(out)], env,
            'PASS loop fuzz', timeout=1800)
    for lane in ('O0', 'O3', 'ASAN'):
        environment = dict(env)
        flags = ['-O', '0' if lane == 'O0' else '3', '--Werror', '--num-threads', '2']
        if lane == 'ASAN':
            runtime = configure(ROOT, environment)
            flags += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
            record['asan_runtime'] = dict(path=str(runtime), sha256=sha(runtime))
        for name, expected in probes.items():
            probe = ROOT / 'toolchain/probes' / (name + '.mojo')
            binary = out / (lane + '-' + name)
            run(lane + '-' + name + '-build',
                base + ['build', *flags, str(probe), '-o', str(binary)], environment)
            run(lane + '-' + name + '-run', [str(binary)], environment, expected)
            record.setdefault('binaries', {})[lane + '-' + name] = sha(binary)
    if not args.without_fuzz:
        run('mojo-fuzz', [sys.executable, '-B', str(mojo_fuzz / 'check.py'),
                          str(out / 'mojo-fuzz'), '40', *base], env, 'PASS mojo loop fuzz',
            timeout=3600)
    record['inputs_unchanged'] = all(sha(name) == value for name, value in inputs.items())
    record['passed'] = record['inputs_unchanged'] and sha(manifest) == record['manifest_sha256']
    save()
    return 0 if record['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
