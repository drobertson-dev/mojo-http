#!/usr/bin/env python3
"""Exercise associated-field construction, lifetime tracking and diagnostics."""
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
from candidate_config import candidate_manifest
from sanitizer_runtime import configure, link_flags


def sha(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('label')
    parser.add_argument('manifest', nargs='?', type=Path)
    args = parser.parse_args()
    if not re.fullmatch(r'[A-Za-z0-9_-]+', args.label):
        parser.error('use a fresh simple result label')
    manifest = (args.manifest or candidate_manifest(ROOT)).resolve(strict=True)
    out = ROOT / 'build/toolchain/results' / args.label
    out.mkdir(parents=True, exist_ok=False)
    probes = ROOT / 'toolchain/probes'
    names = ('associated-field-lifetime', 'associated-field-uninitialized', 'associated-field-moved')
    inputs = {str((probes / (name + '.mojo')).relative_to(ROOT)): sha(probes / (name + '.mojo')) for name in names}
    inputs[str(Path(__file__).relative_to(ROOT))] = sha(__file__)
    record = dict(host=platform.platform(), manifest=json.loads(manifest.read_text()),
                  manifest_sha256=sha(manifest), inputs=inputs, cases=[], passed=False)
    def save():
        (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
    save()
    for lane in ('O0', 'O3', 'ASAN'):
        env = dict(os.environ, MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest))
        flags = ['-O', '0' if lane == 'O0' else '3', '--Werror', '--num-threads', '2']
        if lane == 'ASAN':
            runtime = configure(ROOT, env)
            flags += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
            record['asan_runtime'] = dict(path=str(runtime), sha256=sha(runtime))
        for name in names:
            binary = out / (lane + '-' + name)
            log = binary.with_suffix('.compile.log')
            command = [sys.executable, 'toolchain/checks/candidate-mojo.py', 'build', *flags,
                       str(probes / (name + '.mojo')), '-o', str(binary)]
            with log.open('wb') as stream:
                result = subprocess.run(command, cwd=ROOT, env=env, stdout=stream,
                                        stderr=subprocess.STDOUT, timeout=180)
            row = dict(lane=lane, name=name, command=command, compile_exit=result.returncode,
                       compile_log=log.name, passed=False)
            record['cases'].append(row)
            if name == names[0]:
                if result.returncode == 0:
                    runlog = binary.with_suffix('.run.log')
                    with runlog.open('wb') as stream:
                        result = subprocess.run([str(binary)], cwd=ROOT, env=env, stdout=stream,
                                                stderr=subprocess.STDOUT, timeout=60)
                    row.update(run_exit=result.returncode, binary_sha256=sha(binary), run_log=runlog.name)
                    row['passed'] = result.returncode == 0 and runlog.read_text().strip() == 'PASS associated fields; created 4000 destroyed 4000'
            else:
                field = 'h.sibling' if name.endswith('uninitialized') else 'h.value'
                diagnostic = "error: use of uninitialized value '" + field + "'"
                text = log.read_text()
                row['passed'] = result.returncode == 1 and diagnostic in text and 'Assertion failed' not in text and 'Stack dump' not in text
            save()
            print(lane, name, 'PASS' if row['passed'] else 'FAIL', flush=True)
            if not row['passed']:
                print(log.read_text()[-4000:], flush=True)
                return 1
    record['inputs_unchanged'] = all(sha(ROOT / name) == digest for name, digest in inputs.items())
    record['passed'] = record['inputs_unchanged'] and sha(manifest) == record['manifest_sha256']
    save()
    return 0 if record['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
