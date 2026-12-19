#!/usr/bin/env python3
"""Run upstream's ownership tests, and the ones this project's patches add,
as their own RUN lines say.

Each `# RUN:` line of a file in Mojo/test/mojo-parser/ownership is run with
the built tools in place of lit's substitutions. Commands, source hashes,
every diagnostic and each exit code are kept.
"""
from pathlib import Path
import os
import argparse, hashlib, json, re, shlex, subprocess, sys

root = Path(__file__).resolve().parents[2]
source = Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE', root / 'build/toolchain/work/modular-1.3')).resolve(strict=True)
bins = source / 'bazel-bin'
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('label')
parser.add_argument('--after-only', action='store_true', help='accepted for older callers; there is one toolchain to run')
args = parser.parse_args()
label = args.label
assert re.fullmatch('[a-zA-Z0-9_-]+', label)
out = root / 'build/toolchain/results' / label
work = root / 'build/toolchain/work' / label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
quote = shlex.quote
parse = ' '.join(map(quote, [
    str(bins / 'Mojo/tools/kgen-translate/kgen-translate'), '-import-mojo', '-mojo-enable-prebuilt-packages',
    '-mojo-search-paths=' + str(source / 'Mojo/test/test-packages')]))
tools = {'kgen-opt': str(bins / 'Mojo/tools/kgen-opt/kgen-opt'),
         'FileCheck': str(bins / 'external/+llvm_configure+llvm-project/llvm/FileCheck')}


def command(line, file):
    """A RUN line as a shell command: lit's substitutions, then the tools by
    their paths wherever one starts a command of the pipeline."""
    unknown = set(re.findall(r'%[\w-]+', line)) - {'%parse-mojo-isolated', '%s', '%t'}
    if unknown:
        raise RuntimeError(f'{file.name}: a RUN line uses {sorted(unknown)}, which this check does not know')
    line = line.replace('%parse-mojo-isolated', parse).replace('%s', quote(str(file)))
    line = line.replace('%t', quote(str(work / file.stem) + '.tmp'))
    stages = []
    for stage in line.split('|'):
        words = stage.split(None, 1)
        if words and words[0] in tools:
            stage = ' ' + quote(tools[words[0]]) + (' ' + words[1] if len(words) > 1 else '') + ' '
        stages.append(stage)
    return '|'.join(stages)


files = sorted((source / 'Mojo/test/mojo-parser/ownership').glob('*.mojo'))
records = []
for file in files:
    runs = [line[7:] for line in file.read_text().splitlines() if line.startswith('# RUN: ')]
    if not runs:
        raise RuntimeError(f'{file.name}: no RUN line')
    row = {'file': str(file.relative_to(source)), 'sha256': hashlib.sha256(file.read_bytes()).hexdigest(), 'runs': []}
    for number, line in enumerate(runs):
        shell = command(line, file)
        log = out / f'{file.stem}.{number}.log'
        with log.open('wb') as stream:
            stream.write(('COMMAND: ' + shell + '\n').encode())
            stream.flush()
            code = subprocess.run(['bash', '-o', 'pipefail', '-c', shell], stdout=stream, stderr=stream,
                                  cwd=source, timeout=180).returncode
        row['runs'].append({'run': line, 'command': shell, 'exit': code})
    records.append(row)
    print(file.stem, [run['exit'] for run in row['runs']], flush=True)
(out / 'status.json').write_text(json.dumps({
    'source_revision': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=source, text=True).strip(),
    'cases': records}, indent=2) + '\n')
sys.exit(1 if any(run['exit'] != 0 for row in records for run in row['runs']) else 0)
