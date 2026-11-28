#!/usr/bin/env python3
"""Record suspension-lifetime diagnostics against an immutable selected compiler.

This is a diagnostic matrix: failures remain failures in the record and do
not become expected failures in the application acceptance gates.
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

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('label')
parser.add_argument('--require-pass', action='store_true',
                    help='fail if any compiler-lifetime positive case fails')
args = parser.parse_args()
out = ROOT / 'build/toolchain/results' / args.label
work = ROOT / 'build/toolchain/work' / args.label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
manifest = candidate_manifest(ROOT)
digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
env = os.environ.copy()
runtime = configure(ROOT, env)
env['ASAN_OPTIONS'] = 'detect_stack_use_after_return=1:abort_on_error=1'
record = {'started_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
          'host': platform.platform(), 'manifest': str(manifest),
          'manifest_sha256': digest(manifest),
          'asan_runtime_sha256': digest(runtime), 'asan_options': env['ASAN_OPTIONS'],
          'cases': []}
for name in ('list_index_stale_stack', 'native_list_stack', 'optional_before_await'):
    source = ROOT / 'toolchain/probes/suspension-lifetimes' / (name + '.mojo')
    (out / source.name).write_bytes(source.read_bytes())
    modes = ('normal', 'asan', 'asan-no-assert') if name != 'optional_before_await' else ('normal', 'asan')
    for mode in modes:
        label = name + '-' + mode
        binary = work / label
        command = [sys.executable, '-B', 'toolchain/checks/candidate-mojo.py', 'build',
                   '--num-threads', '2', '-O3', '-I', str(CORPUS), str(source), '-o', str(binary)]
        if mode.startswith('asan'):
            command += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
        if mode == 'asan-no-assert':
            command += ['-D', 'ASSERT=none']
        start = time.monotonic()
        with (out / (label + '.compile.log')).open('w') as log:
            compiled = subprocess.run(command, cwd=ROOT, env=env, stdout=log,
                                      stderr=subprocess.STDOUT, timeout=180).returncode
        ran = None
        if compiled == 0:
            with (out / (label + '.run.log')).open('w') as log:
                ran = subprocess.run([str(binary)], cwd=ROOT, env=env, stdout=log,
                                     stderr=subprocess.STDOUT, timeout=60).returncode
        record['cases'].append({'name': label, 'source_sha256': digest(source),
            'command': command, 'compile_exit': compiled, 'run_exit': ran,
            'binary_sha256': digest(binary) if compiled == 0 else None,
            'passed': compiled == ran == 0, 'seconds': round(time.monotonic()-start,3)})
        (out / 'status.json').write_text(json.dumps(record, indent=2)+'\n')
        print(label, compiled, ran, flush=True)
assert digest(manifest) == record['manifest_sha256']
record['all_passed'] = all(row['passed'] for row in record['cases'])
record['diagnostics_complete'] = True
(out / 'status.json').write_text(json.dumps(record, indent=2)+'\n')
if args.require_pass and not record['all_passed']:
    raise SystemExit(1)
