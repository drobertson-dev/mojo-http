#!/usr/bin/env python3
"""Run this project's own gates against an unselected frozen candidate.

The candidate lane (every test with the patched seam, every probe, every
crasher: scripts/candidate.sh), the tests again with the stock seam on the
candidate, and the tests under AddressSanitizer with the locked compiler-rt.
"""
import argparse
import datetime
import hashlib
import json
import os
import platform
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'toolchain/checks'))
from sanitizer_runtime import configure, link_flags
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('prefix')
parser.add_argument('manifest', type=Path)
args = parser.parse_args()
if not re.fullmatch(r'[A-Za-z0-9_-]+', args.prefix):
    parser.error('use a fresh simple result prefix')
manifest = args.manifest.resolve(strict=True)
candidate = json.loads(manifest.read_text())
launcher = ROOT / candidate['launcher']
out = ROOT / 'build/toolchain/results' / (args.prefix + '-application')
out.mkdir(exist_ok=False)
env = os.environ.copy()
env['MOJO_HTTP_TOOLCHAIN_MANIFEST'] = str(manifest)


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def sources():
    """Every file of the repository that Git tracks or would track, as it is
    now: what the gates build and run."""
    names = subprocess.check_output(
        ['git', '-C', str(ROOT), 'ls-files', '--cached', '--others', '--exclude-standard', '-z'],
        text=True).split('\0')
    return {name: digest(ROOT / name) for name in sorted(names)
            if name and (ROOT / name).is_file()}


asan_env = {}
asan_runtime = configure(ROOT, asan_env)
record = {
    'started_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'candidate_manifest': str(manifest.relative_to(ROOT)),
    'candidate_manifest_sha256': digest(manifest),
    'candidate': candidate,
    'host': platform.platform(),
    'asan_runtime': {'path': str(asan_runtime), 'sha256': digest(asan_runtime)},
    'sources_sha256': sources(), 'commands': [],
}
status = out / 'status.json'


def save():
    status.write_text(json.dumps(record, indent=2) + '\n')


save()
seam = '-I ' + str(ROOT / 'toolchain/patched')
library_path = 'DYLD_LIBRARY_PATH' if sys.platform == 'darwin' else 'LD_LIBRARY_PATH'
commands = [
    # Tests with the patched seam, probes and crashers.
    ('candidate-lane', ['sh', 'scripts/candidate.sh'], {'MOJO_CANDIDATE': str(launcher)}),
    # The same tests with the stock release's seam on this compiler.
    ('stock-seam', ['sh', 'tests/run.sh'],
     {'MOJO': str(launcher), 'OUT': str(ROOT / 'build/candidate-stock-seam-tests')}),
    ('asan', ['sh', 'tests/run.sh'],
     {'MOJO': str(launcher),
      'MOJO_FLAGS': ' '.join([seam, '-g1', '--sanitize', 'address', *link_flags(asan_runtime)]),
      'RUN_ENV': library_path + '=' + str(asan_runtime.parent) +
                 ' ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1',
      'OUT': str(ROOT / 'build/candidate-asan-tests')}),
]
# An uninstrumented build would pass every test under "ASAN": the planted
# overflow of scripts/asan_control.mojo must be caught first.
print('START asan-control', flush=True)
control = ROOT / 'build/candidate-asan-tests/asan_control'
control.parent.mkdir(parents=True, exist_ok=True)
with (out / 'asan-control.log').open('wb') as log:
    built = subprocess.run([str(launcher), 'build', '-g1', '--sanitize', 'address',
                            *link_flags(asan_runtime), str(ROOT / 'scripts/asan_control.mojo'),
                            '-o', str(control)], cwd=ROOT, env=env, stdout=log,
                           stderr=subprocess.STDOUT)
    ran = subprocess.run([str(control)], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT,
                         env=dict(env, ASAN_OPTIONS='symbolize=0',
                                  **{library_path: str(asan_runtime.parent)}))
caught = 'ERROR: AddressSanitizer: heap-buffer-overflow' in (out / 'asan-control.log').read_text(errors='replace')
record['commands'].append({'name': 'asan-control', 'build_exit': built.returncode,
                           'run_exit': ran.returncode, 'passed': built.returncode == 0 and caught})
save()
print('END asan-control', 0 if caught else 1, flush=True)
if built.returncode != 0 or not caught:
    raise SystemExit('the ASAN negative control was not detected')
for name, command, extra in commands:
    print('START', name, flush=True)
    start = time.monotonic()
    with (out / (name + '.log')).open('wb') as log:
        result = subprocess.run(command, cwd=ROOT, env=dict(env, **extra), stdout=log,
                                stderr=subprocess.STDOUT)
    text = (out / (name + '.log')).read_text(errors='replace')
    # A lane that had nothing to run says so and exits 0: not a pass here.
    passed = result.returncode == 0 and 'SKIPPED' not in text and 'test files passed' in text
    record['commands'].append({
        'name': name, 'command': command, 'environment': extra,
        'exit_code': result.returncode, 'passed': passed,
        'elapsed_seconds': round(time.monotonic() - start, 3),
        'log': str((out / (name + '.log')).relative_to(ROOT)),
    })
    save()
    print('END', name, result.returncode, flush=True)
    if not passed:
        raise SystemExit(result.returncode or 1)
assert record['sources_sha256'] == sources(), 'application inputs changed during validation'
assert record['candidate_manifest_sha256'] == digest(manifest), 'candidate changed'
assert record['asan_runtime']['sha256'] == digest(asan_runtime), 'ASAN runtime changed'
record['passed'] = True
record['finished_utc'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
save()
print('PASS application gates:', status, flush=True)
