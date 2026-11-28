#!/usr/bin/env python3
"""Rename unstable coroutine keywords in explicit source files, preserving text.

This host-side migration helper leaves comments and string literals unchanged.
Never point it at historical result snapshots or installed toolchains.
"""
import argparse
import re
from pathlib import Path

PROTECTED = re.compile(r'''("""[\s\S]*?"""|\x27\x27\x27[\s\S]*?\x27\x27\x27|"(?:\\.|[^"\\])*"|\x27(?:\\.|[^\x27\\])*\x27|\#[^\n]*)''')

def migrate(text):
    parts = PROTECTED.split(text)
    for index in range(0, len(parts), 2):
        parts[index] = re.sub(r'(?<![\w.])async(?=\s+def\b)', '__async', parts[index])
        parts[index] = re.sub(r'(?<![\w.])await\b', '__await', parts[index])
    return ''.join(parts)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('files', type=Path, nargs='+')
    args = parser.parse_args()
    for path in args.files:
        before = path.read_text()
        after = migrate(before)
        if after != before:
            path.write_text(after)
            print(path)
