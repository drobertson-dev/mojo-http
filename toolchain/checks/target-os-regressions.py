#!/usr/bin/env python3
"""Precompile a span package and exercise target predicates at O0/O3/ASAN."""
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
    if not re.fullmatch(r'[A-Za-z0-9_-]+', args.label): parser.error('use a fresh simple result label')
    manifest = (args.manifest or candidate_manifest(ROOT)).resolve(strict=True)
    out = ROOT/'build/toolchain/results'/args.label; out.mkdir(parents=True, exist_ok=False)
    inputs = {name: sha(ROOT/name) for name in ('toolchain/probes/target_os_package/__init__.mojo',
        'toolchain/probes/target-os.mojo', 'toolchain/checks/target-os-regressions.py')}
    record = dict(host=platform.platform(), manifest=json.loads(manifest.read_text()),
                  manifest_sha256=sha(manifest), inputs=inputs, commands=[], passed=False)
    environment = dict(os.environ, MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest))
    base = [sys.executable, 'toolchain/checks/candidate-mojo.py']
    def save(): (out/'status.json').write_text(json.dumps(record, indent=2)+'\n')
    def run(name, command, env=environment, expected=None):
        log = out/(name+'.log')
        with log.open('wb') as stream:
            result = subprocess.run(command, cwd=ROOT, env=env, stdout=stream,
                                    stderr=subprocess.STDOUT, timeout=180)
        passed = result.returncode == 0 and (expected is None or log.read_text().strip() == expected)
        record['commands'].append(dict(name=name, command=command, exit_code=result.returncode,
                                       log=log.name, log_sha256=sha(log), passed=passed));save()
        print(name, 'PASS' if passed else 'FAIL', flush=True)
        if not passed: raise RuntimeError(name+' failed; see '+str(log))
    save()
    run('precompile', base+['precompile', '--Werror', str(ROOT/'toolchain/probes/target_os_package'),
                           '-o', str(out/'target_os_package.mojoc')])
    record['package_sha256'] = sha(out/'target_os_package.mojoc')
    for lane in ('O0', 'O3', 'ASAN'):
        env = dict(environment)
        flags = ['-O', '0' if lane == 'O0' else '3', '--Werror', '--num-threads', '2', '-I', str(out)]
        if lane == 'ASAN':
            runtime = configure(ROOT, env)
            flags += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
            record['asan_runtime'] = dict(path=str(runtime), sha256=sha(runtime))
        binary = out/lane
        run(lane+'-build', base+['build', *flags, str(ROOT/'toolchain/probes/target-os.mojo'),
                                '-o', str(binary)], env)
        run(lane+'-run', [str(binary)], env,
            'PASS target OS predicates, C char ABI and precompiled span package')
        record.setdefault('binaries', {})[lane] = sha(binary)
    record['inputs_unchanged'] = all(sha(ROOT/name) == value for name, value in inputs.items())
    record['passed'] = record['inputs_unchanged'] and sha(manifest) == record['manifest_sha256']
    save()
    return 0 if record['passed'] else 1


if __name__ == '__main__': raise SystemExit(main())
