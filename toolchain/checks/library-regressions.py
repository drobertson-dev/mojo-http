#!/usr/bin/env python3
"""Check the standard-library and front-end faults patches 0054 to 0059, 0061, 0063, 0064 and 0067 to 0076 repair.

Builds and runs, with the compiler on trial, the source tree's test files
that those patches add or that test what they change (the standard
library's test files are in no other lane of a validation):

  - whole test files at -O1 and under the address sanitizer: float parsing,
    `os.listdir` (the read past readdir's buffer shows under the sanitizer
    only), `std.tempfile`, `Span`, `os.path.splitroot`, the default hasher
    and its key, tables made at compile time, a string's capacity after
    it is copied;
  - the files whose tests end the process on purpose, at -O1: the bounds
    checks of `List` and `Span`, and `unsafe_alloc`;
  - the integration tests of jumps from the `else` clause of a
    `comptime for`, of a field stored in a loop and again after it, and of
    a `finally` clause that always jumps, whose output is compared with
    their own CHECK lines.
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

STDLIB_TESTS = 'Mojo/stdlib/test'
# Whole test files: every test passes, at -O1 and under the sanitizer.
SUITES = ('collections/string/test_atof.mojo', 'os/test_listdir.mojo',
          'tempfile/test_tempfile.mojo', 'collections/test_span.mojo',
          'os/path/test_splitroot.mojo', 'hashlib/test_default_hasher.mojo',
          'collections/test_dict_compile_time.mojo',
          'collections/string/test_string_copy_capacity.mojo')
# Test files whose tests end the process on purpose: -O1 only.
ABORTING_SUITES = ('collections/test_span_bounds_abort.mojo',
                   'collections/test_list_bounds_abort.mojo',
                   'memory/test_alloc.mojo')
# A program whose output holds its `# CHECK:` lines, in order.
CHECKED = ('Mojo/test/mojo-integration/comptime_for_else_jumps.mojo',
           'Mojo/test/mojo-integration/loop_field_store_in_and_after.mojo',
           'Mojo/test/mojo-integration/finally_that_always_jumps.mojo')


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
    source = Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE',
                                 ROOT / 'build/toolchain/work/modular-1.2')).resolve(strict=True)
    tests = source / STDLIB_TESTS
    files = [*(tests / name for name in (*SUITES, *ABORTING_SUITES)),
             *(source / name for name in CHECKED), Path(__file__)]
    inputs = {str(path): sha(path) for path in files}
    record = dict(host=platform.platform(), manifest=json.loads(manifest.read_text()),
                  manifest_sha256=sha(manifest), inputs=inputs, cases=[], passed=False)
    base = [sys.executable, str(ROOT / 'toolchain/checks/candidate-mojo.py')]
    failed = 0

    def save():
        (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')

    def case(path, lane, judge, arguments=(), timeout=900):
        nonlocal failed
        env = dict(os.environ, MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest), ASAN_OPTIONS='detect_leaks=0')
        flags = ['-O1', '--num-threads', '2']
        if lane == 'ASAN':
            runtime = configure(ROOT, env)
            flags = ['-O1', '-g1', '--sanitize', 'address', '--num-threads', '2',
                     *link_flags(runtime)]
            record['asan_runtime'] = dict(path=str(runtime), sha256=sha(runtime))
        name = '-'.join([path.stem, lane, *arguments])
        binary = out / name
        log = out / (name + '.log')
        command = base + ['build', *flags, '-I', str(tests), str(path), '-o', str(binary)]
        with log.open('wb') as stream:
            built = subprocess.run(command, cwd=ROOT, env=env, stdout=stream,
                                   stderr=subprocess.STDOUT, timeout=900)
        row = dict(file=str(path.relative_to(source)), lane=lane, arguments=list(arguments),
                   command=command, compile_exit=built.returncode, log=log.name, passed=False)
        record['cases'].append(row)
        if built.returncode == 0:
            run = subprocess.run([str(binary), *arguments], cwd=out, env=env, text=True,
                                 errors='replace', stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, timeout=timeout)
            (out / (name + '.out')).write_text(run.stdout)
            row['run_exit'] = run.returncode
            row['passed'] = judge(run) and 'AddressSanitizer' not in run.stdout
        failed += not row['passed']
        save()
        print(path.stem, lane, *arguments, 'PASS' if row['passed'] else 'FAIL', flush=True)

    def suite_passed(run):
        summary = re.search(r'(\d+) tests run: (\d+) passed\s*, (\d+) failed', run.stdout)
        return (run.returncode == 0 and summary is not None
                and int(summary.group(1)) > 0 and summary.group(1) == summary.group(2))

    save()
    for name in SUITES:
        for lane in ('O1', 'ASAN'):
            case(tests / name, lane, suite_passed)
    for name in ABORTING_SUITES:
        case(tests / name, 'O1', suite_passed, timeout=1800)
    for name in CHECKED:
        path = source / name
        expected = re.findall(r'^\s*# CHECK: (.*)$', path.read_text(), re.M)

        def in_order(run, expected=expected):
            position = 0
            for line in expected:
                position = run.stdout.find(line, position)
                if position < 0:
                    return False
                position += len(line)
            return run.returncode == 0 and len(expected) > 0

        for lane in ('O1', 'ASAN'):
            case(path, lane, in_order)
    record['inputs_unchanged'] = all(sha(name) == value for name, value in inputs.items())
    record['passed'] = (failed == 0 and record['inputs_unchanged']
                        and sha(manifest) == record['manifest_sha256'])
    save()
    print('PASS library' if record['passed'] else f'FAIL library: {failed} case(s)')
    return 0 if record['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
