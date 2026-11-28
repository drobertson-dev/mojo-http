#!/usr/bin/env python3
"""Validate runtime async function values, including ownership and RSS controls.

Use --compiler only under controlled-source.py while developing a candidate;
--manifest validates an immutable frozen toolchain. No installed files change.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
# The frozen server corpus's async runtime and its tests: what these reproducers import.
CORPUS = ROOT / 'toolchain/fixtures/server-corpus'
sys.path.insert(0, str(ROOT / 'toolchain/checks'))
from sanitizer_runtime import configure, link_flags

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('label')
group = p.add_mutually_exclusive_group(required=True)
group.add_argument('--compiler', type=Path)
group.add_argument('--manifest', type=Path)
p.add_argument('--quick', action='store_true')
a = p.parse_args()
if not re.fullmatch(r'[A-Za-z0-9_-]+', a.label):
    p.error('use a fresh simple label')
out = ROOT / 'build/toolchain/results' / a.label
work = ROOT / 'build/toolchain/work' / a.label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
env = os.environ.copy()
def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()
record = {'started_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
          'platform': platform.platform(), 'quick': a.quick, 'cases': [],
          'runtime_inputs': {str(p.relative_to(ROOT)): sha(p) for p in sorted((CORPUS/'runtime').glob('*.mojo'))}}
if a.manifest:
    manifest = a.manifest.resolve(strict=True)
    record.update(manifest=str(manifest), manifest_sha256=sha(manifest))
    env['MOJO_HTTP_TOOLCHAIN_MANIFEST'] = str(manifest)
    compiler = [sys.executable, '-B', str(ROOT / 'toolchain/checks/candidate-mojo.py')]
else:
    compiler = [str(a.compiler.resolve(strict=True))]
    record['source_launcher'] = compiler[0]
    record['source_launcher_sha256'] = sha(Path(compiler[0]))

expected = {
    'c08_indirect_async_call': 'direct 12 (expect 12) table 3 30 (expect 3 30) loop 68 (expect 68)',
    'indirect_owned_raising': 'PASS indirect owned raising: 2000 immediate/suspended success/error calls',
    'indirect_values': 'PASS indirect returned values and raising calls',
    'positive_borrow': 'PASS indirect borrow',
    'indirect_capture': 'PASS indirect captured value',
}
def save():
    (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')

def run(source, label, level=3, asan=False, rejection=None, arguments=None):
    start = time.monotonic()
    path = ROOT / 'toolchain/probes/indirect-async' / (source + '.mojo')
    (out / path.name).write_bytes(path.read_bytes())
    binary = work / label
    command = [*compiler, 'build', '-O', str(level), '--num-threads', '2',
               '--Werror', '-I', str(CORPUS), str(path), '-o', str(binary)]
    environment = env.copy()
    if asan:
        runtime = configure(ROOT, environment)
        command += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
        environment['ASAN_OPTIONS'] = 'detect_stack_use_after_return=1:abort_on_error=1'
    with (out / (label + '.compile.log')).open('w') as log:
        code = subprocess.run(command, cwd=ROOT, env=environment, stdout=log,
                              stderr=subprocess.STDOUT, timeout=180).returncode
    runs = []
    if code == 0 and rejection is None:
        for i, args in enumerate(arguments or [[]]):
            run_command = [str(binary), *args]
            with (out / (label + f'.run{i}.log')).open('w') as log:
                run_code = subprocess.run(run_command, cwd=ROOT, env=environment,
                    stdout=log, stderr=subprocess.STDOUT, timeout=120).returncode
            text = (out / (label + f'.run{i}.log')).read_text()
            passed = run_code == 0 and expected.get(source, 'PASS exact result') in text
            row = dict(command=run_command, exit=run_code, passed=passed)
            if source == 'indirect_rss' and run_code == 0:
                for key, value in re.findall(r'^(rss_high_water_\w+) (\d+)$', text, re.M):
                    row[key] = int(value)
                # A high-water control, not an exact live-allocation count.
                # A leaked cold frame per await would exceed this bound by far.
                row['rss_allowance_bytes'] = 8 * 1024 * 1024
                row['passed'] &= row.get('rss_high_water_delta_bytes', 2**63) <= row['rss_allowance_bytes']
            runs.append(row)
    if rejection:
        passed = code == 1 and rejection in (out / (label + '.compile.log')).read_text()
    else:
        passed = code == 0 and bool(runs) and all(r['passed'] for r in runs)
    record['cases'].append(dict(source=str(path.relative_to(ROOT)), source_sha256=sha(path),
        label=label, command=command, compile_exit=code, runs=runs,
        rejection=rejection, asan_options=environment.get('ASAN_OPTIONS') if asan else None,
        binary_sha256=sha(binary) if code == 0 else None,
        seconds=round(time.monotonic()-start, 3), passed=passed))
    save()
    print(label, 'compile', code, 'runs', [r['exit'] for r in runs], 'passed', passed, flush=True)

modes = [(3, False)] if a.quick else [(0, False), (0, True), (3, False), (3, True)]
for source in expected:
    for level, asan in modes:
        run(source, f'{source}-O{level}-' + ('asan' if asan else 'normal'), level, asan,
            arguments=[[], ['alternate']] if source == 'indirect_values' else None)
run('negative_borrow', 'negative_borrow', rejection="use of uninitialized value 'text'")
if not a.quick:
    run('indirect_rss', 'indirect_rss', arguments=[[str(n)] for n in (100000, 100001, 1000000, 4000000)] +
        [[str(n), 'immediate'] for n in (1000000, 4000000)])
if a.manifest:
    assert sha(manifest) == record['manifest_sha256'], 'manifest changed during validation'
assert record['runtime_inputs'] == {str(p.relative_to(ROOT)): sha(p) for p in sorted((CORPUS/'runtime').glob('*.mojo'))}, 'runtime inputs changed'
record['passed'] = all(row['passed'] for row in record['cases'])
save()
raise SystemExit(not record['passed'])
