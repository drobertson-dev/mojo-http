#!/usr/bin/env python3
"""Retain the field-store and nested-initializer behavior and LLVM IR across optimization and ASAN lanes.

Use --compiler for release or inside controlled-source.py for mutable builds.
Otherwise the project adapter verifies and locks the frozen candidate.
"""
import argparse
import datetime
import hashlib
import importlib.util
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
p.add_argument('--levels', nargs='+', default=['default', '0', '1', '2', '3'])
p.add_argument('--normal-only', action='store_true')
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
sources = {
    'field_store': (ROOT / 'toolchain/probes/aggregate-lifetimes/field_store_after_mutating_call.mojo',
                    'entry bytes 10 (expect 10) -> OK'),
    'init_nested': (ROOT / 'toolchain/probes/aggregate-lifetimes/init_nested_loop_o0.mojo',
                    'entries 0 2\nfreed'),
    'retry': (ROOT / 'toolchain/probes/argument-lifetimes/retry_invariant_lifetime.mojo', '6'),
    'initializer_ownership': (ROOT / 'toolchain/probes/aggregate-lifetimes/initializer_ownership.mojo',
                              'initializer ownership 500 500'),
}
scanner_path = ROOT / 'toolchain/checks/lifetime_scan.py'
spec = importlib.util.spec_from_file_location('lifetime_scan', scanner_path)
scanner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scanner)
record = {
    'started_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'host': platform.platform(), 'compiler': compiler,
    'manifest': str(manifest) if manifest else None,
    'manifest_sha256': sha(manifest) if manifest else None,
    'harness_sha256': sha(Path(__file__)), 'scanner_sha256': sha(scanner_path),
    'sources_sha256': {name: sha(path) for name, (path, _) in sources.items()},
    'asan_runtime_sha256': sha(runtime), 'asan_options': env['ASAN_OPTIONS'],
    'cases': [], 'codegen': [],
}
for path, _ in sources.values():
    (out / path.name).write_bytes(path.read_bytes())
def save():
    (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
def run(command, label):
    start = time.monotonic()
    with (out / (label + '.log')).open('w') as log:
        try:
            result = subprocess.run(command, cwd=ROOT, env=env, stdout=log,
                                    stderr=subprocess.STDOUT, timeout=180)
            code = result.returncode
        except subprocess.TimeoutExpired:
            code = 124
    return {'command': command, 'exit': code,
            'seconds': round(time.monotonic() - start, 3), 'log': label + '.log'}
save()
for name, (source, expected) in sources.items():
    for level in a.levels:
        flags = [] if level == 'default' else ['-O' + level]
        for lane in (['normal'] if a.normal_only else ['normal', 'asan']):
            label = name + '-' + level + '-' + lane
            binary = work / label
            command = [*compiler, 'build', '--num-threads', '2', *flags,
                       '-I', str(CORPUS), str(source), '-o', str(binary)]
            if lane == 'asan':
                command += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
            built = run(command, label + '.build')
            row = {'name': label, 'build': built, 'run': None, 'passed': False}
            if built['exit'] == 0:
                row['binary_sha256'] = sha(binary)
                row['run'] = run([str(binary)], label + '.run')
                observed = (out / row['run']['log']).read_text()
                row['run']['values_correct'] = observed.strip() == expected
                row['passed'] = row['run']['exit'] == 0 and row['run']['values_correct']
            record['cases'].append(row)
            save()
            print(label, 'PASS' if row['passed'] else 'FAIL', flush=True)
    for level in ('0', '3'):
        destination = out / (name + '-o' + level + '.ll')
        result = run([*compiler, 'build', '--num-threads', '2', '-O' + level,
                      '--emit', 'llvm', '-I', str(CORPUS), str(source),
                      '-o', str(destination)], name + '-o' + level + '-llvm')
        result['passed'] = result['exit'] == 0
        if result['passed']:
            result['sha256'] = sha(destination)
            hits = scanner.scan(destination.read_text())
            result['lifetime_hits'] = {fn: [{'alloca': a, 'block': b, 'access': access}
                for (a, b), access in accesses.items()] for fn, accesses in hits.items()}
            result['passed'] = not hits
        record['codegen'].append(result)
        save()
assert record['sources_sha256'] == {name: sha(path) for name, (path, _) in sources.items()}
if manifest:
    assert sha(manifest) == record['manifest_sha256']
record['all_passed'] = all(r['passed'] for r in record['cases'] + record['codegen'])
record['finished_utc'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
save()
if a.require_pass and not record['all_passed']:
    raise SystemExit(1)
