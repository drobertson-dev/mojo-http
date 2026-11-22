"""Audit direct SSA paths from caller allocas to LLVM tail-call arguments.

Adapted from mojo-http c57301f366bf2595a2ecfac320e7b277b7fde133,
tools/tail_alloca_scan.py (licenses/mojo-http.txt). Adds named SSA values,
phi/select/aggregate propagation, musttail/notail distinction and strict exits.
This is a regression guard, not whole-program alias or memory-flow analysis.
"""
import argparse
import json
from pathlib import Path
import re

VALUE = r'%(?:[-a-zA-Z$._0-9]+|"[^"\n]+")'
DERIVED = {'getelementptr', 'ptrtoint', 'inttoptr', 'bitcast', 'addrspacecast',
           'add', 'sub', 'or', 'and', 'xor', 'shl', 'lshr', 'ashr', 'trunc',
           'zext', 'sext', 'phi', 'select', 'freeze', 'insertvalue', 'extractvalue'}


def scan(text):
    found = []
    function = None
    lines = []
    blocks = []
    for number, line in enumerate(text.splitlines(), 1):
        if line.startswith('define ') and line.rstrip().endswith('{'):
            function = line; lines = []
        elif function and line == '}':
            blocks.append((function, lines)); function = None
        elif function:
            lines.append((number, line))
    for function, lines in blocks:
        derived = set()
        assignments = []
        for number, line in lines:
            match = re.match(r'\s*(' + VALUE + r')\s*=\s*(\w+)\b(.*)', line)
            if not match:
                continue
            value, op, rest = match.groups()
            if op == 'alloca':
                derived.add(value)
            elif op in DERIVED:
                assignments.append((value, set(re.findall(VALUE, rest))))
        changed = True
        while changed:
            changed = False
            for value, inputs in assignments:
                if value not in derived and inputs & derived:
                    derived.add(value); changed = True
        for number, line in lines:
            call = re.search(r'\b(?:tail|musttail)\s+call\b', line)
            if not call or '@llvm.' in line:
                continue
            args = line[call.end():]
            passed = sorted(set(re.findall(VALUE, args)) & derived)
            if passed:
                found.append({'function':function, 'line':number,
                              'stack_values':passed, 'call':line.strip()})
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ir', type=Path)
    parser.add_argument('--json', type=Path)
    parser.add_argument('--require-zero', action='store_true')
    args = parser.parse_args()
    findings = scan(args.ir.read_text())
    for item in findings:
        print(f"{args.ir}:{item['line']}: {item['call']}")
    print(f'{len(findings)} tail/musttail calls pass caller stack addresses')
    if args.json:
        args.json.write_text(json.dumps(findings, indent=2)+'\n')
    if args.require_zero and findings:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
