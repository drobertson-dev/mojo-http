#!/usr/bin/env python3
"""Check capture behavior and retained origins with a frozen compiler."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
# The frozen server corpus's async runtime and its tests: what these reproducers import.
CORPUS = ROOT / 'toolchain/fixtures/server-corpus'
sys.path.insert(0, str(ROOT / 'toolchain/checks'))
from sanitizer_runtime import configure as configure_sanitizer, link_flags
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('label')
parser.add_argument('manifest', type=Path)
args = parser.parse_args()
if not re.fullmatch(r'[A-Za-z0-9_-]+', args.label):
    parser.error('use a fresh simple result label')

manifest = args.manifest.resolve(strict=True)
out = ROOT / 'build/toolchain/results' / args.label
work = ROOT / 'build/toolchain/work' / args.label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
env = os.environ.copy()
env['MOJO_HTTP_TOOLCHAIN_MANIFEST'] = str(manifest)


def sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


record = {
    'manifest': str(manifest.relative_to(ROOT)),
    'manifest_sha256': sha(manifest),
    'cases': [],
}


def run(source, label, level=3, asan=False, rejection=None):
    command = [sys.executable, 'toolchain/checks/candidate-mojo.py', 'build',
               '-O', str(level), '--num-threads', '2', '--Werror',
               '-I', str(CORPUS), str(source), '-o', str(work / label)]
    environment = env.copy()
    if asan:
        runtime = configure_sanitizer(ROOT, environment)
        command.extend(['-g1', '--sanitize', 'address', *link_flags(runtime)])
        environment['ASAN_OPTIONS'] = 'detect_stack_use_after_return=1'
    start = time.monotonic()
    with (out / (label + '.compile.log')).open('w') as log:
        code = subprocess.run(command, cwd=ROOT, env=environment, stdout=log,
                              stderr=subprocess.STDOUT, timeout=180).returncode
    run_code = None
    if code == 0 and rejection is None:
        with (out / (label + '.run.log')).open('w') as log:
            run_code = subprocess.run([str(work / label)], env=environment,
                                      stdout=log, stderr=subprocess.STDOUT,
                                      timeout=60).returncode
    if rejection is not None:
        diagnostic = (out / (label + '.compile.log')).read_text()
        passed = code == 1 and rejection in diagnostic
    else:
        passed = code == run_code == 0
    record['cases'].append({
        'source': str(source.relative_to(ROOT)),
        'source_sha256': sha(source), 'label': label,
        'command': command, 'compile_exit': code, 'run_exit': run_code,
        'expected_diagnostic': rejection,
        'asan_options': environment.get('ASAN_OPTIONS') if asan else None,
        'seconds': round(time.monotonic() - start, 3), 'passed': passed,
    })
    (out / source.name).write_bytes(source.read_bytes())
    (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
    print(label, code, run_code, passed, flush=True)


source = CORPUS / 'tests/test_async_captures.mojo'
for level in (0, 2, 3):
    for asan in (False, True):
        run(source, f'captures-O{level}-' + ('asan' if asan else 'normal'),
            level, asan)

for name, variable in [('positive_borrow', None), ('negative_borrow', 'text'),
                       ('positive_owner', None), ('negative_owner', 'child')]:
    source = ROOT / 'toolchain/probes/async-capture-origins' / (name + '.mojo')
    run(source, name, rejection=(f"use of uninitialized value '{variable}'"
                                 if variable else None))

assert sha(manifest) == record['manifest_sha256'], 'compiler manifest changed'
record['passed'] = all(row['passed'] for row in record['cases'])
(out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
raise SystemExit(not record['passed'])
