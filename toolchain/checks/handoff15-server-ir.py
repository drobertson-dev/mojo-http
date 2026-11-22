#!/usr/bin/env python3
"""Retain and check the IR of this project's servers at O0 and O3.

Each program is built with the candidate and its own seam
(toolchain/patched), and its IR is scanned for the two shapes Mojo 1.2
miscompiles without saying so: an LLVM tail call that receives an address of
the caller's stack, and a use of a stack slot after its lifetime ended.
scripts/tail-scan.sh makes the same scans on the stock release; here no
finding at all is accepted.
"""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
PROGRAMS = ('examples/hello_server.mojo', 'examples/echo_server.mojo',
            'examples/app_server.mojo', 'examples/portable_app.mojo',
            'tests/ws/ws_server.mojo', 'tests/tls/bogo/shim.mojo')
p = argparse.ArgumentParser(description=__doc__)
p.add_argument('label')
p.add_argument('manifest', type=Path)
a = p.parse_args()
manifest = a.manifest.resolve(strict=True)
out = ROOT / 'build/toolchain/results' / a.label
work = ROOT / 'build/toolchain/work' / a.label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
env = os.environ.copy()
env['MOJO_HTTP_TOOLCHAIN_MANIFEST'] = str(manifest)

def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def inputs():
    files = [ROOT / name for name in PROGRAMS]
    for folder in ('mojo_http', 'mojo_http_toolchain', 'toolchain/patched', 'examples'):
        files += sorted((ROOT / folder).rglob('*.mojo'))
    return {str(f.relative_to(ROOT)): sha(f) for f in sorted(set(files))}

scanners = {name: ROOT / 'toolchain/checks' / (name + '.py')
            for name in ('lifetime_scan', 'tail_alloca_scan')}
record = dict(manifest=str(manifest), manifest_sha256=sha(manifest), inputs=inputs(),
              scanners={name: sha(path) for name, path in scanners.items()}, cases=[])

def save():
    (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')

save()
for program in PROGRAMS:
    for level in ('0', '3'):
        stem = Path(program).stem + '-o' + level
        ir = work / (stem + '.ll')
        command = [sys.executable, '-B', str(ROOT / 'toolchain/checks/candidate-mojo.py'), 'build',
                   '-O' + level, '--num-threads', '2', '-I', str(ROOT / 'toolchain/patched'),
                   '-I', str(ROOT), '--emit', 'llvm', str(ROOT / program), '-o', str(ir)]
        with (out / (stem + '.log')).open('wb') as log:
            built = subprocess.run(command, cwd=ROOT, env=env, stdout=log,
                                   stderr=subprocess.STDOUT, timeout=900)
        row = dict(name=stem, command=command, build_exit=built.returncode, scans=[])
        record['cases'].append(row)
        save()
        built.check_returncode()
        raw = ir.read_bytes()
        row['ir_sha256'] = sha(ir)
        packed = gzip.compress(raw, mtime=0)
        (out / (stem + '.ll.gz')).write_bytes(packed)
        row['gzip_sha256'] = hashlib.sha256(packed).hexdigest()
        for scanner, path in scanners.items():
            command = [sys.executable, '-B', str(path), str(ir), '--require-zero',
                       '--json', str(out / (stem + '-' + scanner + '.json'))]
            with (out / (stem + '-' + scanner + '.log')).open('wb') as log:
                result = subprocess.run(command, cwd=ROOT, stdout=log,
                                        stderr=subprocess.STDOUT, timeout=600)
            row['scans'].append(dict(scanner=scanner, exit=result.returncode))
            save()
            result.check_returncode()
        print(stem, 'PASS', flush=True)
assert record['inputs'] == inputs(), 'server sources changed during the scan'
assert record['manifest_sha256'] == sha(manifest)
record['passed'] = True
save()
