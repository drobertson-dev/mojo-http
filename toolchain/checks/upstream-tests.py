#!/usr/bin/env python3
"""Run upstream's own test suites against the source build.

The pinned compiler source carries its lit suites: the IR tests of every
pass (Mojo/test/kgen), programs through the whole compiler
(mojo-integration) and the parser's (mojo-parser). They run through the same Bazel configuration the
build used, so they test the tools the build made, and they include the
test files this project's patches add to and correct.

The tool suite (mojo-tool) is left out: it needs a debugger on the host and
compares timing reports.

    upstream-tests.py LABEL [--jobs N] [--memory-mib M]
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
TARGETS = ['//Mojo/test/kgen:all', '//Mojo/test/mojo-integration/...',
           '//Mojo/test/mojo-parser/...']


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('label')
    p.add_argument('--jobs', type=int, default=4)
    p.add_argument('--memory-mib', type=int, default=8192)
    a = p.parse_args()
    if not re.fullmatch(r'[A-Za-z0-9_-]+', a.label):
        p.error('use a fresh simple result label')
    source = Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE',
                                 ROOT / 'build/toolchain/work/modular-1.3')).resolve(strict=True)
    out = ROOT / 'build/toolchain/results' / a.label
    out.mkdir(parents=True, exist_ok=False)
    revision = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
    # The version flags are source-build.py's: others would build the compiler again.
    command = ['./bazelw', 'test', '--//:mojo_version_label=', f'--//:modular_version_sha={revision[:8]}',
               '--remote_downloader=', '--remote_cache=',
               '--remote_upload_local_results=false', '--bes_backend=', '--bes_results_url=',
               f'--jobs={a.jobs}', f'--local_resources=memory={a.memory_mib}',
               '--keep_going', '--test_output=errors', '--test_summary=terse', *TARGETS]
    env = {key: value for key, value in os.environ.items()
           if not key.startswith('MODULAR_MOJO_MAX_') and key != 'MODULAR_HOME'}
    log = out / 'bazel-test.log'
    started = time.monotonic()
    with log.open('wb') as stream:
        result = subprocess.run(command, cwd=source, env=env, stdout=stream,
                                stderr=subprocess.STDOUT)
    text = log.read_text(errors='replace')
    # Bazel keeps a test's result while its inputs (the compiler, the test) are
    # unchanged, and says how many it ran this time.
    summary = re.search(r'Executed (\d+) out of (\d+) tests?: (\d+) tests? pass', text)
    failed = sorted(set(re.findall(r'^(//\S+)\s+(?:FAILED|TIMEOUT|NO STATUS)', text, re.M)))
    record = dict(command=command, cwd=str(source), exit_code=result.returncode,
                  elapsed_seconds=round(time.monotonic() - started, 1),
                  tests=int(summary.group(2)) if summary else None,
                  tests_run_now=int(summary.group(1)) if summary else None,
                  tests_passed=int(summary.group(3)) if summary else None, failed=failed)
    record['passed'] = (result.returncode == 0 and summary is not None and not failed
                        and record['tests'] == record['tests_passed'] and record['tests'] > 0)
    (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
    for name in failed:
        print('FAILED', name, flush=True)
    if not record['passed']:
        print('FAIL upstream tests; see', log, flush=True)
        return 1
    kept = record['tests'] - record['tests_run_now']
    print(f"PASS upstream tests: {record['tests']} tests ({record['tests_run_now']} run now, "
          f"{kept} with the result kept from an earlier run on the same compiler)", flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
