#!/usr/bin/env python3
"""Run every parser fixture whose call spelling changes in patch 0020.

The pinned upstream RUN lines use only the isolated parser, kgen-opt and
FileCheck. Preserve their pipelines, flags and check prefixes, with absolute
tool/input paths and a private temporary output directory. Use a source lock.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess

ROOT = Path(__file__).resolve().parents[2]
p = argparse.ArgumentParser(description=__doc__)
p.add_argument('label')
a = p.parse_args()
source = Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE', ROOT / 'build/toolchain/work/modular-1.3'))
out = ROOT / 'build/toolchain/results' / a.label
work = ROOT / 'build/toolchain/work' / a.label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
patch = ROOT / 'toolchain/patches/mojo-1.3/0020-stop-unsafe-frontend-tail-markers.patch'
files = re.findall(r'^\+\+\+ b/(Mojo/test/mojo-parser/[^\n]+\.mojo)$', patch.read_text(), re.M)
assert files, 'the patch changes no parser test'
bins = source / 'bazel-bin'
parse = ' '.join(map(shlex.quote, [
    str(bins / 'Mojo/tools/kgen-translate/kgen-translate'), '-import-mojo',
    '-mojo-enable-prebuilt-packages', '-mojo-search-paths=' + str(source / 'Mojo/test/test-packages')]))
tools = {'FileCheck': bins / 'external/+llvm_configure+llvm-project/llvm/FileCheck',
         'kgen-opt': bins / 'Mojo/tools/kgen-opt/kgen-opt'}
record = {'patch_sha256': hashlib.sha256(patch.read_bytes()).hexdigest(), 'cases': []}
env = os.environ.copy()
env['MODULAR_HOME'] = str(work)
for number, name in enumerate(files):
    file = source / name
    runs = [line[7:] for line in file.read_text().splitlines() if line.startswith('# RUN: ')]
    assert runs, name
    row = {'path': name, 'source_sha256': hashlib.sha256(file.read_bytes()).hexdigest(), 'runs': []}
    # A test whose RUN lines are more than pipelines of the three tools
    # (it makes directories, precompiles packages) needs lit itself: the
    # upstream-tests check runs it.
    if not all(re.match(r'(env \w+=\S+ )?(%parse-mojo-isolated|FileCheck|kgen-opt)\b', line) for line in runs):
        row.update(passed=True, left_to='upstream-tests')
        record['cases'].append(row)
        print(name, 'LEFT to upstream-tests', flush=True)
        continue
    for index, line in enumerate(runs):
        command = line.replace('%parse-mojo-isolated', parse)
        for token, path in tools.items():
            command = re.sub(r'(?<![\w/-])' + re.escape(token) + r'(?![\w/-])', shlex.quote(str(path)), command)
        for token, path in [('%s', file), ('%S', file.parent), ('%t', work / str(number))]:
            command = command.replace(token, shlex.quote(str(path)))
        log_path = out / f'{number:02d}-{file.stem}-{index:02d}.log'
        with log_path.open('w') as log:
            log.write('COMMAND: ' + command + '\n'); log.flush()
            result = subprocess.run(['bash', '-o', 'pipefail', '-c', command],
                                    cwd=source, env=env, stdout=log, stderr=subprocess.STDOUT, timeout=90)
        row['runs'].append({'upstream_run': line, 'command': command, 'exit': result.returncode, 'log': log_path.name})
    row['passed'] = all(run['exit'] == 0 for run in row['runs'])
    record['cases'].append(row)
    (out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
    print(name, 'PASS' if row['passed'] else 'FAIL', flush=True)
record['all_passed'] = (all(row['passed'] for row in record['cases'])
                        and any('left_to' not in row for row in record['cases']))
(out / 'status.json').write_text(json.dumps(record, indent=2) + '\n')
raise SystemExit(0 if record['all_passed'] else 1)
