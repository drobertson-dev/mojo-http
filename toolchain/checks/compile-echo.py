#!/usr/bin/env python3
"""Compile the frozen standalone echo examples; the parent owns process smoke."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / 'toolchain/checks'))
from sanitizer_runtime import configure as configure_sanitizer, link_flags
p = argparse.ArgumentParser()
p.add_argument('label')
p.add_argument('compiler', type=Path)
p.add_argument('project', type=Path)
p.add_argument('--asan', action='store_true')
a = p.parse_args()
out = root / 'build/toolchain/results' / a.label
work = root / 'build/toolchain/work' / a.label
if out.exists() or work.exists():
    p.error('use a fresh label')
out.mkdir(parents=True)
work.mkdir(parents=True)
compiler = a.compiler.resolve(strict=True)
project = a.project.resolve(strict=True)
flags = ['-O', '3', '--Werror', '--num-threads', '2', '-I', str(project)]
env = os.environ.copy()
if a.asan:
    runtime = configure_sanitizer(root, env)
    flags += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
records = []
for name in ('echo_server', 'echo_client'):
    source = project / 'examples' / (name + '.mojo')
    binary = work / name
    command = [str(compiler), 'build', *flags, str(source), '-o', str(binary)]
    with (out / (name + '.compile.log')).open('wb') as log:
        result = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, env=env, timeout=120)
    records.append({'name': name, 'command': command, 'exit': result.returncode,
                    'source_sha256': hashlib.sha256(source.read_bytes()).hexdigest(),
                    'binary': str(binary),
                    'binary_sha256': hashlib.sha256(binary.read_bytes()).hexdigest() if result.returncode == 0 else None})
    print(name, result.returncode, binary, flush=True)
(out / 'status.json').write_text(json.dumps({'project': str(project), 'asan': a.asan, 'programs': records}, indent=2)+'\n')
sys.exit(1 if any(row['exit'] for row in records) else 0)
