#!/usr/bin/env python3
"""Snapshot and validate local M2 compiler repairs, preserving every failure.

Run through controlled-source.py to serialize against builds and verify matched
toolchain artifacts. Host Python is development tooling only.
"""
import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import shlex
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'toolchain/checks'))
from sanitizer_runtime import configure as configure_sanitizer, link_flags
p = argparse.ArgumentParser()
p.add_argument('label')
p.add_argument('compiler', type=Path)
p.add_argument('--asan', action='store_true')
p.add_argument('--project', type=Path, default=ROOT / 'toolchain/fixtures/server-corpus',
               help='Read inputs from this project snapshot (default current checkout)')
p.add_argument('--extra', action='append', default=[],
               help='Additional probe stem (toolchain/probes)')
p.add_argument('--async-keywords', action='store_true',
               help='Rename coroutine keywords in copied fixtures, retaining input hashes')
p.add_argument('--only', action='append', default=[], help='Run only named cases')
p.add_argument('--run-args', action='append', default=[], metavar='CASE=ARGS',
               help='Explicit per-case execution arguments, recorded in metadata')
a = p.parse_args()
run_args = {}
for value in a.run_args:
    name, separator, arguments = value.partition('=')
    if not separator:
        p.error('--run-args requires CASE=ARGS')
    run_args[name] = shlex.split(arguments)
if not re.fullmatch(r'[a-zA-Z0-9_-]+', a.label):
    p.error('invalid label')
compiler = a.compiler.resolve(strict=True)
out = ROOT / 'build/toolchain/results' / a.label
work = ROOT / 'build/toolchain/work' / a.label
if out.exists() or work.exists():
    p.error('use a fresh label')
out.mkdir(parents=True)
work.mkdir(parents=True)
project = work / 'project'
for name in ('runtime', 'net', 'platform', 'http', 'http_app', 'http_client', 'fs',
             'tests', 'probes', 'examples', 'bench'):
    source = a.project.resolve(strict=True) / name
    if source.exists():
        shutil.copytree(source, project / name)
fixture = work / 'fixture'
shutil.copytree(ROOT / 'toolchain/fixtures/runtime', fixture / 'runtime')
shutil.copytree(ROOT / 'toolchain/probes', fixture / 'probes')
shutil.copy2(ROOT / 'toolchain/fixtures/tcp/echo_original.mojo', project / 'echo_original.mojo')
syntax_migration = {}
if a.async_keywords:
    migrate = runpy.run_path(str(ROOT / 'toolchain/checks/async-keywords.py'))['migrate']
    for path in sorted(work.rglob('*.mojo')):
        before = path.read_bytes()
        after = migrate(before.decode()).encode()
        if before != after:
            syntax_migration[str(path.relative_to(work))] = {
                'before_sha256': hashlib.sha256(before).hexdigest(),
                'after_sha256': hashlib.sha256(after).hexdigest(),
            }
            path.write_bytes(after)
cases = [(src.stem, src, project) for src in sorted((project / 'tests').glob('test_*.mojo'))]
cases += [(Path(name).stem, project / name, project) for name in
          ('probes/owned_root.mojo', 'probes/native_thread.mojo',
           'probes/raising_lifetimes.mojo', 'examples/pipeline.mojo', 'echo_original.mojo')]
focused = ['await_two_sites', 'await_state_three_sites', 'await_state_owned',
           'await_state_cold_shared', 'await_state_branch_min',
           'await_state_branches_heap', 'await_state_loop_min',
           'await_field_gep', 'await_root_spill_extra', 'await_connection_flow'] + a.extra
cases += [(name, fixture / 'probes' / (name + '.mojo'), fixture) for name in focused]
if a.asan:
    cases += [(name, fixture / 'probes' / (name + '.mojo'), fixture)
              for name in ('asan_allocation', 'asan_negative')]
if a.only:
    missing = set(a.only) - {name for name, _, _ in cases}
    if missing:
        p.error('unknown cases: ' + ', '.join(sorted(missing)))
    cases = [row for row in cases if row[0] in a.only]
if set(run_args) - {name for name, _, _ in cases}:
    p.error('--run-args names an unselected case')
env = os.environ.copy()
flags = ['-O', '3', '--num-threads', '2']
if a.asan:
    rt = configure_sanitizer(ROOT, env)
    env['ASAN_OPTIONS'] = env.get('ASAN_OPTIONS', '') + ':abort_on_error=1'
    flags += ['-g1', '--sanitize', 'address', *link_flags(rt)]
sources = {str(path.relative_to(work)): hashlib.sha256(path.read_bytes()).hexdigest()
           for path in sorted(work.rglob('*.mojo'))}
(out / 'metadata.json').write_text(json.dumps({'compiler': str(compiler), 'asan': a.asan,
    'project_input': str(a.project.resolve(strict=True)),
    'flags': flags, 'snapshot': str(work), 'sources_sha256': sources,
    'cases': [name for name, _, _ in cases], 'run_args': run_args,
    'syntax_migration': syntax_migration,
    'asan_options': env.get('ASAN_OPTIONS') if a.asan else None,
    'asan_runtime': {'path': str(rt), 'sha256': hashlib.sha256(rt.read_bytes()).hexdigest()} if a.asan else None}, indent=2) + '\n')

def invoke(command, path, timeout):
    start = time.monotonic()
    with path.open('wb') as log:
        log.write(('COMMAND: ' + repr(command) + '\n').encode())
        log.flush()
        try:
            result = subprocess.run(command, cwd=ROOT, env=env, stdout=log,
                                    stderr=subprocess.STDOUT, timeout=timeout)
            code = result.returncode
        except subprocess.TimeoutExpired:
            log.write(b'\nTIMEOUT: direct child terminated.\n')
            code = 124
    return code, round(time.monotonic() - start, 3)

failed = False
with (out / 'status.csv').open('w', newline='') as stream:
    writer = csv.writer(stream)
    writer.writerow(['case', 'compile_exit', 'run_exit', 'compile_seconds', 'run_seconds'])
    for name, source, include in cases:
        binary = work / name
        # Werror is mandatory for runtime sources; some immutable compiler
        # reductions intentionally retain unused variables/diagnostic helpers.
        local_flags = flags + (['--Werror'] if include == project else [])
        code, seconds = invoke([str(compiler), 'build', *local_flags, '-I', str(include),
                                str(source), '-o', str(binary)], out / (name + '.compile.log'), 120)
        run, runtime = ('NA', 0) if code else invoke([str(binary), *run_args.get(name, [])], out / (name + '.run.log'), 30)
        writer.writerow([name, code, run, seconds, runtime]); stream.flush()
        print(name, 'compile', code, 'run', run, flush=True)
        # Preserve the deliberate ASAN control's real signal exit in the CSV.
        failed |= code != 0 or run != 0
sys.exit(1 if failed else 0)
