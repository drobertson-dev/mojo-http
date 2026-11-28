#!/usr/bin/env python3
"""Check Linux external-ASAN linkage and positive/negative execution controls.

Run through controlled-source.py when using a mutable source-build launcher.
Neither control uses a preload. A before-patch run preserves its real failure.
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
from sanitizer_runtime import configure, link_flags

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('label')
p.add_argument('compiler', type=Path)
a = p.parse_args()
if platform.system() != 'Linux' or platform.machine() not in ('aarch64', 'x86_64'):
    p.error('this regression checks the Linux ARM64/x86-64 linker path')
if not re.fullmatch(r'[A-Za-z0-9_-]+', a.label):
    p.error('use a fresh simple result label')
compiler = a.compiler.resolve(strict=True)
out = ROOT / 'build/toolchain/results' / a.label
work = ROOT / 'build/toolchain/work' / a.label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)


def sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


env = os.environ.copy()
removed_preload = env.pop('LD_PRELOAD', None) is not None
env['ASAN_OPTIONS'] = 'abort_on_error=1'
runtime = configure(ROOT, env)
record = {
    'host': platform.platform(),
    'compiler_launcher': str(compiler), 'compiler_launcher_sha256': sha(compiler),
    'runtime': str(runtime), 'runtime_sha256': sha(runtime),
    'asan_options': env['ASAN_OPTIONS'], 'preload': None,
    'removed_inherited_preload': removed_preload, 'cases': [],
}


def invoke(command, name, timeout):
    with (out / name).open('wb') as log:
        try:
            return subprocess.run(command, cwd=ROOT, env=env, stdout=log,
                                  stderr=subprocess.STDOUT, timeout=timeout).returncode
        except subprocess.TimeoutExpired:
            log.write(b'\nTIMEOUT\n')
            return 124


for name in ('asan_allocation', 'asan_negative'):
    source = ROOT / 'toolchain/probes' / (name + '.mojo')
    binary = work / name
    command = [str(compiler), 'build', '--num-threads', '2', '-O', '3', '-g1',
               '--sanitize', 'address', *link_flags(runtime), str(source),
               '-o', str(binary)]
    code = invoke(command, name + '.compile.log', 180)
    needed = []
    run_code = None
    loader_ok = False
    if code == 0:
        dynamic = subprocess.check_output(['readelf', '-d', str(binary)], text=True)
        (out / (name + '.readelf.txt')).write_text(dynamic)
        needed = re.findall(r'\(NEEDED\).*Shared library: \[([^]]+)\]', dynamic)
        ldd_code = invoke(['ldd', str(binary)], name + '.ldd.txt', 30)
        loader_ok = (bool(needed) and needed[0] == runtime.name
                     and not any(item.startswith('libasan.so') for item in needed)
                     and ldd_code == 0
                     and 'not found' not in (out / (name + '.ldd.txt')).read_text())
        run_code = invoke([str(binary)], name + '.run.log', 30)
    output = (out / (name + '.run.log')).read_text() if run_code is not None else ''
    behavior_ok = (run_code == 0 and output.strip() == '42') if name == 'asan_allocation' else (
        run_code == -6 and 'ERROR: AddressSanitizer: heap-buffer-overflow' in output)
    row = {'source': str(source.relative_to(ROOT)), 'source_sha256': sha(source),
           'command': command, 'compile_exit': code, 'run_exit': run_code,
           'needed': needed, 'loader_ok': loader_ok,
           'binary_sha256': sha(binary) if code == 0 else None,
           'expected': '42' if name == 'asan_allocation' else 'ASAN heap-buffer-overflow and SIGABRT',
           'passed': code == 0 and loader_ok and behavior_ok}
    record['cases'].append(row)
    (out / source.name).write_bytes(source.read_bytes())
    (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
    print(name, code, run_code, 'loader', loader_ok, 'passed', row['passed'], flush=True)

assert record['compiler_launcher_sha256'] == sha(compiler), 'launcher changed'
assert record['runtime_sha256'] == sha(runtime), 'sanitizer runtime changed'
record['passed'] = all(row['passed'] for row in record['cases'])
(out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
raise SystemExit(not record['passed'])
