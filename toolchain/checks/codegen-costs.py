#!/usr/bin/env python3
"""Reproduce the cost of coroutine storage, aggregate arguments and copy tails.

The same programs must give the same answers with and without the patches.
--observe reports the generated code on a release under consideration. If a
new compiler emits different IR, inspect it before changing these checks.
"""
import argparse
from pathlib import Path
import re
import resource
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def function(ir, name):
    match = re.search(r'^define [^\n]*@"' + name + r'\([^\n]*?\n.*?^}', ir, re.M | re.S)
    if not match:
        raise SystemExit(f'cannot find {name} in emitted LLVM')
    return match.group()


def storage(ir, exe):
    failure = subprocess.run([exe, 'null'], capture_output=True, text=True, timeout=10)
    message = failure.stdout + failure.stderr
    if not failure.returncode or 'cannot create a Pointer from address 0' not in message:
        raise SystemExit('null conversion did not abort with the expected diagnostic')
    ramp = function(ir, r'frame_storage::probe[^"\n]*_ramp"')
    match = re.search(r'@KGEN_CompilerRT_AlignedAlloc\(i64 \d+, i64 (\d+)\)', ramp)
    if not match:
        raise SystemExit('cannot identify frame allocation')
    size = int(match[1])
    print(f'0080  {size} frame bytes, on the three-resume loop')
    # Allow for changes in layout, but catch the return of a 472-byte frame.
    return size <= 128


def arguments(ir, exe):
    passed = True
    for name in ('push', 'oldest'):
        signature = function(ir, f'queue_arguments::Window::{name}').splitlines()[0]
        by_address = '"(ptr ' in signature and 'define internal i64 ' in signature
        print(f'0081  {signature}')
        passed &= by_address
    return passed


def copy(ir, exe):
    body = function(ir, r'copy_tail::copy_bytes[^"\n]*')
    intrinsic = re.search(r'call void @llvm\.memcpy\.[^\n]*, i64 %', body)
    print('0082  variable length memcpy intrinsic', 'present' if intrinsic else 'absent')
    return bool(intrinsic)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('compiler', type=Path)
    parser.add_argument('--observe', action='store_true')
    args = parser.parse_args()
    compiler = args.compiler.absolute()
    # One control deliberately triggers the null-pointer diagnostic.
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    checks = (
        ('frame_storage', '126', storage),
        ('queue_arguments', '0 1048456 2146467960', arguments),
        ('copy_tail', 'OK', copy),
    )
    failed = []
    with tempfile.TemporaryDirectory() as directory:
        for name, expected, check in checks:
            source = ROOT / 'toolchain/probes' / (name + '.mojo')
            command = [compiler, 'build', '-I', ROOT, source]
            exe = Path(directory) / name
            ir = exe.with_suffix('.ll')
            subprocess.run([*command, '-o', exe], check=True, timeout=180)
            result = subprocess.check_output([exe], text=True, timeout=10).strip()
            if result != expected:
                raise SystemExit(f'{name} returned {result!r}, expected {expected!r}')
            subprocess.run([*command, '--emit', 'llvm', '-o', ir], check=True, timeout=180)
            if not check(ir.read_text(), exe):
                failed.append(name)
    if failed and not args.observe:
        raise SystemExit('unexpected code generation for ' + ', '.join(failed))
    print('All code generation probes returned the expected answers.')


if __name__ == '__main__':
    main()
