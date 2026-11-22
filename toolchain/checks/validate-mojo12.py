#!/usr/bin/env python3
"""Validate and freeze a built 1.2 candidate without changing project selection.

Run after the matched compiler/tools build completes. All labels must be fresh.
Application integration and candidate selection remain separate final gates.
"""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'toolchain/checks'))
from sanitizer_runtime import configure as configure_sanitizer
SCRIPTS = ROOT / 'toolchain/checks'
RESULTS = ROOT / 'build/toolchain/results'
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('prefix')
parser.add_argument('compiler', type=Path)
args = parser.parse_args()
if not re.fullmatch(r'[A-Za-z0-9_-]+', args.prefix):
    parser.error('use a fresh simple result prefix')
compiler = args.compiler.resolve(strict=True)
prefix = args.prefix
batches = []

def read(path):
    return json.loads(path.read_text())

def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()

def run(suffix, script, *arguments, expected=0, environment=None):
    label = prefix + '-' + suffix
    command = [sys.executable, '-B', str(SCRIPTS / 'controlled-source.py'),
               label, '--timeout', '1800', '--', sys.executable, '-B',
               str(script), *map(str, arguments)]
    result = subprocess.run(command, cwd=ROOT, env=environment)
    record = read(RESULTS / ('controlled-' + label) / 'identity.json')
    if (result.returncode != expected or record['command_exit'] != expected or
            not record['valid_comparison'] or not record['identity_unchanged']):
        raise RuntimeError('validation failed: ' + label)
    if batches and record['after'] != batches[-1][1]['after']:
        raise RuntimeError('toolchain changed between validation batches')
    batches.append((label, record))
    return label

ir_extras = [
    'lower-multiple-frame-results', 'lower-local-rematerialization',
    'lower-hot-first-state-lifetime', 'lower-hot-ramp-site-ids',
    'lower-unmarked-frame-allocation', 'lower-hot-pruning-order',
    'lower-immediate-child-handoff', 'shared-frame-argument-prefix',
    'stack-escape-frame', 'stack-projection-frame',
    'stack-select-alias-frame', 'stack-block-alias-frame',
    'stack-call-alias-frame', 'stack-if-alias-frame', 'indirect-async-calls',
]
ir_flags = [value for name in ir_extras for value in
            ('--extra', ROOT / 'toolchain/probes' / (name + '.mlir'))]
run('ir', SCRIPTS / 'ir-regressions.py', prefix, *ir_flags)
run('ir-liveness', SCRIPTS / 'ir-regressions.py', prefix + '-liveness',
    '--liveness', *ir_flags)
for label in (prefix, prefix + '-liveness'):
    assert all(row['parse_exit'] == row['check_exit'] == 0
               for row in read(RESULTS / (label + '-ir-status.json'))['cases'])

run('owned-lowering', SCRIPTS / 'owned-lowering-regressions.py', prefix + '-owned-lowering')
run('owned-origins', SCRIPTS / 'owned-origin-regressions.py', prefix + '-owned-origins', compiler)
run('indirect', SCRIPTS / 'indirect-regressions.py', prefix + '-indirect', '--compiler', compiler)

extras = [
    'await_pre_suspend_cleanup', 'copyable_while_condition',
    'await_copyable_chunk_condition', 'await_copyable_chunk_noinline',
    'await_copyable_chunk_simple_read', 'await_copyable_chunk_sync',
    'await_immediate_owned', 'await_immediate_owned_inline',
    'raising_await_basic', 'raising_await_int',
    'raising_await_int_noinline', 'raising_await_matrix',
]
flags = ['--mojo12-syntax', *[value for name in extras for value in ('--extra', name)]]
normal = prefix + '-normal'
asan = prefix + '-asan'
project = ROOT / 'build/toolchain/work' / normal / 'project'
run('normal', SCRIPTS / 'm2-matrix.py', normal, compiler, *flags)
run('asan', SCRIPTS / 'm2-matrix.py', asan, compiler, '--asan',
    '--project', project, *flags,
    '--run-args', 'await_immediate_owned=100000 skip-stack',
    '--run-args', 'await_immediate_owned_inline=100000 skip-stack', expected=1)
for label in (normal, asan):
    with (RESULTS / label / 'status.csv').open() as stream:
        rows = list(csv.DictReader(stream))
    assert rows
    failures = [(row['case'], row['compile_exit'], row['run_exit']) for row in rows
                if row['compile_exit'] != '0' or row['run_exit'] != '0']
    expected = [('asan_negative', '0', '-6')] if label == asan else []
    if failures != expected:
        raise RuntimeError(f'{label}: unexpected failures {failures}')
assert 'ERROR: AddressSanitizer: heap-buffer-overflow' in (
    RESULTS / asan / 'asan_negative.run.log').read_text()
normal_sources = read(RESULTS / normal / 'metadata.json')['sources_sha256']
asan_sources = read(RESULTS / asan / 'metadata.json')['sources_sha256']
assert normal_sources == asan_sources, 'normal/sanitizer input snapshots differ'

rss_cases = ['await_child_rss_noinline', 'await_child_rss_inline', 'await_immediate_rss']
for count in (2_000_000, 4_000_000):
    suffix = 'rss-' + str(count)
    rss_flags = [value for name in rss_cases for value in
                 ('--extra', name, '--only', name, '--run-args', f'{name}={count}')]
    run(suffix, SCRIPTS / 'm2-matrix.py', prefix + '-' + suffix, compiler,
        '--project', project, '--mojo12-syntax', *rss_flags)

run('ownership', SCRIPTS / 'm4-ownership-regressions.py',
    prefix + '-ownership', '--after-only')
run('exact', SCRIPTS / 'm4-immediate-exact.py', prefix + '-exact', compiler)
for suffix in ('echo', 'echo-asan'):
    run(suffix, SCRIPTS / 'compile-echo.py', prefix + '-' + suffix,
        compiler, project, *(['--asan'] if suffix.endswith('asan') else []))

import os
for suffix in ('smoke', 'smoke-asan'):
    echo = ROOT / 'build/toolchain/work' / (prefix + ('-echo-asan' if suffix.endswith('asan') else '-echo'))
    env = os.environ.copy()
    if suffix.endswith('asan'):
        configure_sanitizer(ROOT, env)
    label = run(suffix, ROOT / 'toolchain/checks/echo-smoke.py',
                echo / 'echo_server', echo / 'echo_client', '--clients', '8', environment=env)
    smoke = read(RESULTS / ('controlled-' + label) / 'output.log')
    assert smoke['native_clients'] == 8 and smoke['server_exit'] == 0
    assert smoke['verified_total_bytes'] == 65664
    assert smoke['fast_clients_finished_before_slow_peer_read']

config = dict(batches[-1][1]['after'])
assert all(item is not None for item in config['artifacts'].values())
assert config['source_revision'] == '527d069ee11a41ac5320af1f9402db0a66b2b868'
# A shared build directory may resolve outside this validation checkout.
# Manifest consumers already accept absolute paths; keep local paths portable.
launcher_path = str(compiler.relative_to(ROOT)) if compiler.is_relative_to(ROOT) else str(compiler)
config.update(launcher=launcher_path, launcher_sha256=digest(compiler),
              base_launcher=launcher_path, base_launcher_sha256=digest(compiler),
              launcher_adjustment='Source launcher uses absolute input paths; the frozen launcher sets the project working directory.',
              validation=[str((RESULTS / ('controlled-' + label) / 'identity.json').relative_to(ROOT))
                          for label, _ in batches])
manifest = RESULTS / (prefix + '-input-manifest.json')
if manifest.exists():
    raise RuntimeError('input manifest already exists')
manifest.write_text(json.dumps(config, indent=2) + '\n')
name = prefix + '-frozen-' + config['artifacts']['Mojo/tools/mojo/mojo-full']['sha256'][:8]
run('freeze', SCRIPTS / 'freeze-candidate.py', '--manifest', manifest,
    '--name', name, '--label', prefix + '-preservation')
print('Frozen candidate ready for application integration:',
      RESULTS / (prefix + '-preservation-candidate-manifest.json'), flush=True)
