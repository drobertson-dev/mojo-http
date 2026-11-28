#!/usr/bin/env python3
"""Check contextual conditional inference, lifetimes and incompatible joins."""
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
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('label')
    p.add_argument('manifest', nargs='?', type=Path)
    args = p.parse_args()
    if not re.fullmatch(r'[A-Za-z0-9_-]+', args.label):
        p.error('use a fresh simple result label')
    manifest = (args.manifest or candidate_manifest(ROOT)).resolve(strict=True)
    out = ROOT / 'build/toolchain/results' / args.label
    out.mkdir(parents=True, exist_ok=False)
    positive = ROOT / 'toolchain/probes/contextual-conditional.mojo'
    negative = ROOT / 'toolchain/probes/contextual-conditional-incompatible.mojo'
    inputs = {str(path.relative_to(ROOT)): sha(path) for path in (positive, negative, Path(__file__))}
    record = dict(host=platform.platform(), manifest=json.loads(manifest.read_text()),
                  manifest_sha256=sha(manifest), inputs=inputs, commands=[], passed=False)
    env = dict(os.environ, MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest))
    base = [sys.executable, str(ROOT / 'toolchain/checks/candidate-mojo.py')]

    def save():
        (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')

    def run(name, command, environment, expected=None, reject=False):
        log = out / (name + '.log')
        with log.open('wb') as stream:
            result = subprocess.run(command, cwd=ROOT, env=environment, stdout=stream,
                                    stderr=subprocess.STDOUT, timeout=180)
        text = log.read_text()
        passed = (result.returncode > 0 if reject else result.returncode == 0)
        passed &= expected is None or expected in text
        passed &= 'Assertion failed:' not in text and 'Stack dump:' not in text
        record['commands'].append(dict(name=name, command=command, exit_code=result.returncode,
                                       log=log.name, log_sha256=sha(log), passed=passed))
        save()
        print(name, 'PASS' if passed else 'FAIL', flush=True)
        if not passed:
            raise RuntimeError(name + ' failed; see ' + str(log))

    save()
    for lane in ('O0', 'O3', 'ASAN'):
        environment = dict(env)
        flags = ['-O', '0' if lane == 'O0' else '3', '--Werror', '--num-threads', '2']
        if lane == 'ASAN':
            runtime = configure(ROOT, environment)
            flags += ['-g1', '--sanitize', 'address', *link_flags(runtime)]
            record['asan_runtime'] = dict(path=str(runtime), sha256=sha(runtime))
        binary = out / lane
        run(lane + '-build', base + ['build', *flags, str(positive), '-o', str(binary)], environment)
        run(lane + '-run', [str(binary)], environment,
            'PASS contextual conditional inference, literals and borrowed origins')
        record.setdefault('binaries', {})[lane] = sha(binary)
    run('incompatible', base + ['build', '-O', '3', str(negative), '-o', str(out / 'invalid')],
        env, "value of type 'Box[Int]' is not compatible with value of type 'Box[Float64]'", True)
    record['inputs_unchanged'] = all(sha(ROOT / name) == value for name, value in inputs.items())
    record['passed'] = record['inputs_unchanged'] and sha(manifest) == record['manifest_sha256']
    save()
    return 0 if record['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
