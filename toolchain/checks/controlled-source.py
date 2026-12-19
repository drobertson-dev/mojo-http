#!/usr/bin/env python3
"""Serialize source-toolchain work and reject artifact drift during test batches.

Host development tool only. Build batches permit artifact changes; test batches
record and compare the exact compiler, tools, runtime libraries and effective
stdlib before and after execution. The child alone is killed on timeout.
"""
import os
import argparse
import datetime
import fcntl
import hashlib
import json
import platform
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
CHECKOUT = Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE', ROOT / 'build/toolchain/work/modular-1.3')).resolve(strict=True)
BINS = CHECKOUT / 'bazel-bin'
p = argparse.ArgumentParser()
p.add_argument('label')
p.add_argument('--mode', choices=['build', 'test'], default='test')
p.add_argument('--timeout', type=int, default=600)
if '--' not in sys.argv:
    p.error('separate the child command with --')
split = sys.argv.index('--')
command = sys.argv[split + 1:]
a = p.parse_args(sys.argv[1:split])
if not re.fullmatch(r'[a-zA-Z0-9_-]+', a.label):
    p.error('use a fresh label containing letters, numbers, underscores, hyphens')
if not command:
    p.error('supply a command after --')
out = ROOT / 'build/toolchain/results' / ('controlled-' + a.label)
if out.exists():
    p.error('label already exists; preserve old evidence and choose a new label')
lock_path = ROOT / 'build/toolchain/work/source-work.lock'
lock_path.parent.mkdir(parents=True, exist_ok=True)
lock = lock_path.open('a+')
try:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    p.error('another controlled source build/test batch is active')


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def fingerprint():
    suffix = 'dylib' if platform.system() == 'Darwin' else 'so'
    fixed = ['Mojo/tools/mojo/mojo-full', 'Mojo/tools/kgen-opt/kgen-opt',
             'Mojo/tools/kgen/kgen',
             'Mojo/tools/kgen-translate/kgen-translate',
             f'Mojo/libKGENCompilerRTShared.{suffix}',
             f'Support/libMSupportGlobals.{suffix}',
             f'AsyncRT/libAsyncRTRuntimeGlobals.{suffix}',
             # The shared libraries the compiler and its tools are linked
             # against (the runtime library loads the first of them too).
             f'bazel/internal/libLLVMSupport.{suffix}',
             f'bazel/internal/libMLIR.{suffix}',
             f'external/+llvm_configure+llvm-project/llvm/libLLVM.{suffix}',
             f'external/+llvm_configure+llvm-project/clang/libclangBasic.{suffix}',
             f'Mojo/libKGENPassCLOptions.{suffix}',
             f'MLRT/libMDriverCompilation.{suffix}',
             'external/+llvm_configure+llvm-project/llvm/FileCheck']
    files = {}
    for relative in fixed:
        file = BINS / relative
        files[relative] = {'path': str(file.resolve()), 'sha256': digest(file)} if file.is_file() else None
    # This is the import directory actually selected by the source launcher.
    stdlib = BINS / 'Mojo/tools/mojo/mojo-full.runfiles/_main/Mojo/stdlib/std'
    if not stdlib.is_dir():
        raise RuntimeError('effective source-launcher stdlib is missing')
    stdfiles = {str(file.relative_to(stdlib)): digest(file)
                for file in sorted(stdlib.rglob('*')) if file.is_file()}
    gitdiff = subprocess.check_output(['git', '-C', str(CHECKOUT), 'diff', '--binary'])
    return {'artifacts': files, 'stdlib_root': str(stdlib),
            'source_checkout': str(CHECKOUT),
            'stdlib_files': stdfiles,
            'stdlib_tree_sha256': hashlib.sha256(json.dumps(stdfiles, sort_keys=True).encode()).hexdigest(),
            'source_revision': subprocess.check_output(['git', '-C', str(CHECKOUT), 'rev-parse', 'HEAD'], text=True).strip(),
            'source_diff_sha256': hashlib.sha256(gitdiff).hexdigest()}

out.mkdir(parents=True)
record = {'mode': a.mode, 'command': command, 'cwd': str(ROOT),
          'started_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
          'timeout_seconds': a.timeout}
record['before'] = fingerprint()
(out / 'identity.json').write_text(json.dumps(record, indent=2) + '\n')
print('Controlled source batch:', out, flush=True)
started = time.monotonic()
code = 1
try:
    with (out / 'output.log').open('wb') as stream:
        try:
            result = subprocess.run(command, cwd=ROOT, stdout=stream,
                                    stderr=subprocess.STDOUT, timeout=a.timeout)
            code = result.returncode
        except subprocess.TimeoutExpired:
            stream.write(b'\nCONTROLLED BATCH TIMEOUT: direct child terminated.\n')
            code = 124
finally:
    record['after'] = fingerprint()
    record['identity_unchanged'] = record['before'] == record['after']
    record['command_exit'] = code
    record['elapsed_seconds'] = round(time.monotonic() - started, 3)
    record['valid_comparison'] = a.mode == 'build' or record['identity_unchanged']
    (out / 'identity.json').write_text(json.dumps(record, indent=2) + '\n')
if not record['valid_comparison']:
    print('REJECTED: source-toolchain artifacts changed during test batch', flush=True)
    sys.exit(98)
print('Exit:', code, 'Identity unchanged:', record['identity_unchanged'], flush=True)
sys.exit(code if code >= 0 else 128 - code)
