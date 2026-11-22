#!/usr/bin/env python3
"""Compile immutable c01/c02 at O3 without executing either unsafe diagnostic."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[2]
p = argparse.ArgumentParser()
p.add_argument('label')
p.add_argument('compiler', type=Path)
a = p.parse_args()
out = ROOT / 'build/toolchain/results' / a.label
work = ROOT / 'build/toolchain/work' / a.label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
common = ROOT / 'toolchain/fixtures/coroutine-lowering/_common.mojo.txt'
(work / '_common.mojo').write_bytes(common.read_bytes())
rows = []
for name in ('c01_destructible_before_first_suspend', 'c02_noinline_child_sync_path'):
    archived = ROOT / 'toolchain/fixtures/coroutine-lowering' / (name + '.mojo.txt')
    source = work / (name + '.mojo')
    source.write_bytes(archived.read_bytes())
    command = [str(a.compiler.resolve(strict=True)), 'build', '-O', '3',
               '-I', str(work), str(source), '-o', str(work / name)]
    with (out / (name + '.compile.log')).open('wb') as log:
        code = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT,
                              timeout=120).returncode
    rows.append(dict(case=name, compile_exit=code, execute=False, command=command,
                     source_sha256=hashlib.sha256(source.read_bytes()).hexdigest()))
    print(name, 'compile', code, 'compile-only', flush=True)
(out / 'status.json').write_text(json.dumps(rows, indent=2) + '\n')
raise SystemExit(any(row['compile_exit'] != 0 for row in rows))
