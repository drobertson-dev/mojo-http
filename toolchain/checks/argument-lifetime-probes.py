#!/usr/bin/env python3
"""Reproduce the stack-address tail call, then require correct values and no direct alloca tail calls.

Use --compiler only inside controlled-source.py for a mutable source build.
Without it, candidate-mojo.py verifies and locks the frozen selected manifest.
Diagnostic baseline failures are recorded as failures, never expected passes.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
# The frozen server corpus's async runtime and its tests: what these reproducers import.
CORPUS = ROOT / 'toolchain/fixtures/server-corpus'
sys.path.insert(0, str(ROOT / 'toolchain/checks'))
from candidate_config import candidate_manifest
from sanitizer_runtime import configure, link_flags

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('label')
p.add_argument('--compiler', type=Path)
p.add_argument('--require-pass', action='store_true')
a = p.parse_args()
out = ROOT / 'build/toolchain/results' / a.label
work = ROOT / 'build/toolchain/work' / a.label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()
env = os.environ.copy()
runtime = configure(ROOT, env)
env['ASAN_OPTIONS'] = 'detect_stack_use_after_return=1:abort_on_error=1'
compiler = ([str(a.compiler.resolve(strict=True))] if a.compiler else
            [sys.executable, '-B', str(ROOT / 'toolchain/checks/candidate-mojo.py')])
manifest = None if a.compiler else candidate_manifest(ROOT)
cases = {
    'var_arg_tail_call': ['binders end 46 (expect 46) -> OK'],
    'stack_allocation_tail_call': [
        'A stack_allocation -> untracked callee: 42',
        'B stack_allocation -> generic callee:   42',
        'D callee writes into stack buffer:      42',
        'E heap -> untracked callee:             42'],
    'integer_tail_call': [
        'integer read 42', 'aggregate read 42', 'indirect read 42',
        'integer write 42', 'tracked control 42', 'heap control 42'],
    'scalar_tail_control': ['tail control 42', 'non-tail control 83'],
}
sources = {name: ROOT / 'toolchain/probes/argument-lifetimes' / (name + '.mojo')
           for name in cases}
record = {
    'started_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'host': platform.platform(), 'compiler': compiler,
    'manifest': str(manifest) if manifest else None,
    'manifest_sha256': sha(manifest) if manifest else None,
    'harness_sha256': sha(Path(__file__)),
    'sources_sha256': {name: sha(path) for name, path in sources.items()},
    'asan_runtime_sha256': sha(runtime), 'asan_options': env['ASAN_OPTIONS'],
    'cases': [], 'codegen': [],
}
for path in sources.values():
    (out / path.name).write_bytes(path.read_bytes())
def save():
    (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
def run(command, label):
    start = time.monotonic()
    with (out / (label + '.log')).open('w') as log:
        result = subprocess.run(command, cwd=ROOT, env=env, stdout=log,
                                stderr=subprocess.STDOUT, timeout=180)
    return {'command': command, 'exit': result.returncode,
            'seconds': round(time.monotonic() - start, 3), 'log': label + '.log'}
def normalized(text):
    return [' '.join(line.split()) for line in text.splitlines()]
save()
for name, expected in cases.items():
    # Preserve p19 byte-for-byte, including its three deliberate unused locals.
    # Their diagnostics are warnings; changing the locals changes this reproducer.
    warnings = [] if name == 'var_arg_tail_call' else ['-Werror']
    for optimization, flags in [('default', []), ('o0', ['-O0']),
                                 ('o2', ['-O2']), ('o3', ['-O3'])]:
        for lane in ('normal', 'asan'):
            label = name + '-' + optimization + '-' + lane
            binary = work / label
            command = [*compiler, 'build', '--num-threads', '2', *warnings,
                       *flags, '-I', str(CORPUS), str(sources[name]), '-o', str(binary)]
            if lane == 'asan':
                command += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
            built = run(command, label + '.build')
            row = {'name': label, 'build': built, 'runs': [], 'passed': False}
            if built['exit'] == 0:
                row['binary_sha256'] = sha(binary)
                # Both runtime function-pointer choices must produce the same values.
                arguments = [[], ['other']] if name == 'integer_tail_call' else [[]]
                for index, arguments in enumerate(arguments):
                    executed = run([str(binary), *arguments], label + f'.run{index}')
                    observed = (out / executed['log']).read_text()
                    executed['values_correct'] = normalized(observed) == normalized('\n'.join(expected))
                    row['runs'].append(executed)
                row['passed'] = all(r['exit'] == 0 and r['values_correct'] for r in row['runs'])
            record['cases'].append(row)
            save()
            print(label, 'PASS' if row['passed'] else 'FAIL', flush=True)
    for mode, extension in [('llvm', '.ll'), ('asm', '.s')]:
        destination = out / (name + extension)
        command = [*compiler, 'build', '--num-threads', '2', *warnings, '-O3',
                   '--emit', mode, '-I', str(CORPUS), str(sources[name]), '-o', str(destination)]
        result = run(command, name + '-' + mode)
        result['passed'] = result['exit'] == 0
        if result['passed']:
            result['sha256'] = sha(destination)
            if mode == 'llvm':
                scan = run([sys.executable, str(ROOT / 'toolchain/checks/tail_alloca_scan.py'),
                            str(destination), '--require-zero', '--json',
                            str(out / (name + '-scan.json'))], name + '-scan')
                result['scan'] = scan
                result['passed'] = scan['exit'] == 0
        record['codegen'].append(result)
        save()
assert record['sources_sha256'] == {name: sha(path) for name, path in sources.items()}
assert record['harness_sha256'] == sha(Path(__file__))
if manifest:
    assert sha(manifest) == record['manifest_sha256']
record['all_passed'] = all(r['passed'] for r in record['cases'] + record['codegen'])
record['finished_utc'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
save()
if a.require_pass and not record['all_passed']:
    raise SystemExit(1)
