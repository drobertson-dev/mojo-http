#!/usr/bin/env python3
"""Check the coroutine and control-flow shapes patches 0047 to 0053, 0060, 0062, 0063, 0065 to 0069 and 0074 repair.

Builds and runs probes p32 to p42 and crashers c17 to c25 (probes/,
probes/crashers/) with the compiler on trial: each at the levels its
`# LEVELS:` line names, and once more under the address sanitizer. A probe
must exit 0, say `-> OK` and never `BROKEN`; a crasher must build and end
with the line its `# FIXED:` line gives. These are the programs
probes/run.sh runs too; here every level is a recorded case of a
validation.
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
from candidate_config import candidate_manifest
from sanitizer_runtime import configure, link_flags

PROBES = ('p32_hot_child_loop_before_first_await', 'p33_resume_after_unreached_await',
          'p34_many_awaits_through_a_value', 'p35_jump_before_the_first_await',
          'p36_suspension_body_with_a_branch', 'p37_field_store_in_and_after_loop',
          'p38_many_awaits_each_under_an_if', 'p39_suspension_that_ends_in_a_branch',
          'p40_comptime_for_jump_from_inner_else', 'p42_finally_that_always_jumps')
CRASHERS = ('c17_hot_child_try_raise_after_suspension',
            'c18_hot_child_suspends_in_both_arms_of_a_loop',
            'c19_two_suspensions_awaited_and_called',
            'c20_await_in_a_try_that_always_raises',
            'c21_finally_awaits_after_a_try_that_always_raises',
            'c22_try_after_a_loop_that_returns',
            'c23_hot_child_loop_before_first_await',
            'c24_comptime_if_arm_that_ends_in_a_jump',
            'c25_comptime_for_in_cut_off_code')


def sha(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def header(path, key):
    found = re.search(r'^# ' + key + r': (.*)$', path.read_text(), re.M)
    return found.group(1).strip() if found else ''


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
    crashers = ROOT / 'probes/crashers'
    files = [*(ROOT / 'probes' / (name + '.mojo') for name in PROBES),
             *(crashers / (name + '.mojo') for name in CRASHERS)]
    shared = [crashers / '_common.mojo', crashers / '_drive.mojo', Path(__file__)]
    inputs = {str(path.relative_to(ROOT)): sha(path) for path in (*files, *shared)}
    record = dict(host=platform.platform(), manifest=json.loads(manifest.read_text()),
                  manifest_sha256=sha(manifest), inputs=inputs, cases=[], passed=False)
    base = [sys.executable, str(ROOT / 'toolchain/checks/candidate-mojo.py')]

    def save():
        (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')

    save()
    failed = 0
    for path in files:
        crasher = path.parent == crashers
        fixed = header(path, 'FIXED')
        levels = header(path, 'LEVELS').split()
        if not levels or (crasher and not fixed):
            raise RuntimeError(f'{path.name} needs a LEVELS line, and a crasher a FIXED line')
        for lane in (*levels, 'ASAN'):
            env = dict(os.environ, MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest))
            flags = [lane, '--num-threads', '2']
            if lane == 'ASAN':
                runtime = configure(ROOT, env)
                flags = ['-O3', '-g1', '--sanitize', 'address', '--num-threads', '2',
                         *link_flags(runtime)]
                record['asan_runtime'] = dict(path=str(runtime), sha256=sha(runtime))
            name = path.stem + lane.replace('-', '_')
            binary = out / name
            log = out / (name + '.log')
            command = base + ['build', *flags, '-I', str(crashers), '-I', str(ROOT),
                              str(path), '-o', str(binary)]
            with log.open('wb') as stream:
                built = subprocess.run(command, cwd=ROOT, env=env, stdout=stream,
                                       stderr=subprocess.STDOUT, timeout=600)
            row = dict(file=str(path.relative_to(ROOT)), lane=lane, command=command,
                       compile_exit=built.returncode, log=log.name, passed=False)
            record['cases'].append(row)
            if built.returncode == 0:
                run = subprocess.run([str(binary)], cwd=out, env=env, text=True, errors='replace',
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=600)
                (out / (name + '.out')).write_text(run.stdout)
                lines = run.stdout.strip().splitlines()
                row['run_exit'] = run.returncode
                row['last_line'] = lines[-1] if lines else ''
                if crasher:
                    row['passed'] = run.returncode == 0 and row['last_line'] == fixed
                else:
                    row['passed'] = (run.returncode == 0 and 'BROKEN' not in run.stdout
                                     and '-> OK' in run.stdout)
                row['passed'] &= 'AddressSanitizer' not in run.stdout
            failed += not row['passed']
            save()
            print(path.stem, lane, 'PASS' if row['passed'] else 'FAIL', flush=True)
    record['inputs_unchanged'] = all(sha(ROOT / name) == value for name, value in inputs.items())
    record['passed'] = (failed == 0 and record['inputs_unchanged']
                        and sha(manifest) == record['manifest_sha256'])
    save()
    print('PASS coroutine shapes' if record['passed'] else f'FAIL coroutine shapes: {failed} case(s)')
    return 0 if record['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
