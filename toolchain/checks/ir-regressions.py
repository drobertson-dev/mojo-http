#!/usr/bin/env python3
"""Run the source compiler's async-lowering regression file and focused probes."""
import os
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

root = Path(__file__).resolve().parents[2]
source = Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE', root / 'build/toolchain/work/modular-1.2')).resolve(strict=True)
p = argparse.ArgumentParser()
p.add_argument('label')
p.add_argument('--extra', type=Path, action='append', default=[])
p.add_argument('--liveness', action='store_true',
               help='Validate the 1.2 liveness evaluator entry point')
a = p.parse_args()
if not re.fullmatch(r'[a-zA-Z0-9_-]+', a.label):
    p.error('invalid result label')
opt = source / 'bazel-bin/Mojo/tools/kgen-opt/kgen-opt'
check = source / 'bazel-bin/external/+llvm_configure+llvm-project/llvm/FileCheck'
cases = [('original', source / 'Mojo/test/kgen/transforms/lower-async-functions.mlir'),
         ('new', root / 'toolchain/probes/lower-hot-resume-state.mlir')]
loops = source / 'Mojo/test/kgen/transforms/lower-async-functions-loops.mlir'
if loops.is_file():
    cases.append(('loops', loops))
cases += [(item.stem, item.resolve(strict=True)) for item in a.extra]
records = []
for name, inp in cases:
    base = root / 'build/toolchain/results' / f'{a.label}-ir-{name}'
    if base.with_suffix('.mlir').exists():
        p.error('result label exists; choose a fresh label')
    lowering = ('-lower-async-functions=use-liveness-frame-evaluation=true'
                if a.liveness else '-lower-async-functions')
    command = [str(opt), lowering, '-split-input-file', str(inp)]
    with base.with_suffix('.mlir').open('wb') as out, base.with_suffix('.parse.log').open('wb') as err:
        parsed = subprocess.run(command, stdout=out, stderr=err, timeout=60, check=False)
    check_command = [str(check), str(inp), '--input-file=' + str(base.with_suffix('.mlir'))]
    code = None
    if parsed.returncode == 0:
        with base.with_suffix('.check.log').open('wb') as out:
            code = subprocess.run(check_command, stdout=out, stderr=subprocess.STDOUT,
                                  timeout=30, check=False).returncode
    records.append({'case': name, 'parse_command': command, 'check_command': check_command,
                    'parse_exit': parsed.returncode, 'check_exit': code,
                    'input_sha256': hashlib.sha256(inp.read_bytes()).hexdigest()})
    print(f'{name}: lowering={parsed.returncode}, FileCheck={code}', flush=True)
with opt.open('rb') as stream:
    tool_hash = hashlib.file_digest(stream, 'sha256').hexdigest()
(root / 'build/toolchain/results' / f'{a.label}-ir-status.json').write_text(
    json.dumps({'kgen_opt_sha256': tool_hash, 'cases': records}, indent=2) + '\n')
sys.exit(1 if any(r['parse_exit'] != 0 or r['check_exit'] != 0 for r in records) else 0)
