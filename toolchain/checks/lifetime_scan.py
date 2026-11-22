# Adapted from mojo-http 4506f1fe11518c52f2bb06a46d8944b349491e6d,
# tools/lifetime_scan.py; see licenses/mojo-http.txt. Adds strict CLI/JSON output.
# The analysis follows direct GEP/cast aliases, not arbitrary memory, integer,
# phi/select or interprocedural address flows. Zero findings is a regression
# guard, not a proof of all lifetimes.
"""List loads, stores and calls on a stack slot after its lifetime ended (C17).

Mojo 1.2 can emit `llvm.lifetime.end` for a local's alloca while the local
is still used (probe p20: a field store after a `mut self` call), and LLVM
may treat what follows as undefined: loads become anything, stores vanish.
Reads unoptimized IR from `mojo build --emit llvm`; per function, a forward
may-analysis over the blocks (dead after lifetime.end until a
lifetime.start, on any path) prints each access through the alloca or a
pointer derived from it by GEP while it may be dead.

    python3 tools/lifetime_scan.py build/x.ll [function-name-substring]
"""
import re


def blocks_of(body):
    """[(label, lines)]; the entry block is 'entry'."""
    out = [("entry", [])]
    for line in body.split("\n"):
        m = re.match(r"^([\w.\"-]+):", line)
        if m:
            out.append(("%" + m.group(1), []))
        else:
            out[-1][1].append(line)
    return out


def scan(text, only=""):
    found = {}
    for fn in re.finditer(r"^define [^\n]*@(\"[^\"]+\"|[\w.$]+)[^\n]*\{\n(.*?)\n\}", text, re.S | re.M):
        name, body = fn.group(1).strip('"'), fn.group(2)
        if only and only not in name:
            continue
        if "llvm.lifetime.end" not in body:
            continue
        # Pointers into each alloca: the alloca, and GEPs/casts of those.
        base = {v: v for v in re.findall(r"(%[\w.]+) = alloca", body)}
        changed = True
        while changed:
            changed = False
            for m in re.finditer(r"(%[\w.]+) = (?:getelementptr|bitcast|addrspacecast)\b[^\n]*", body):
                if m.group(1) in base:
                    continue
                ops = [o for o in re.findall(r"%[\w.]+", m.group(0)[len(m.group(1)) :]) if o in base]
                if ops:
                    base[m.group(1)] = base[ops[0]]
                    changed = True
        blocks = blocks_of(body)
        succ = {label: re.findall(r"label (%[\w.\"-]+)", "\n".join(lines)) for label, lines in blocks}
        dead_in = {label: set() for label, _ in blocks}
        hits = {}

        def run(label, lines, record):
            dead = set(dead_in[label])
            for line in lines:
                s = line.strip()
                m = re.search(r"@llvm\.lifetime\.(start|end)[^(]*\((?:i64 \d+, )?ptr (%[\w.]+)\)", s)
                if m:
                    a = base.get(m.group(2))
                    if a:
                        if m.group(1) == "end":
                            dead.add(a)
                        else:
                            dead.discard(a)
                    continue
                if not dead:
                    continue
                if re.match(r"(%[\w.]+ = )?(load|store|call|invoke|tail call|musttail call|atomicrmw|cmpxchg)\b", s):
                    rhs = s.split("=", 1)[1] if re.match(r"%[\w.]+ =", s) else s
                    for u in re.findall(r"%[\w.]+", rhs):
                        if base.get(u) in dead and record:
                            hits.setdefault((base[u], label), s[:140])
            return dead

        changed = True
        while changed:
            changed = False
            for label, lines in blocks:
                out = run(label, lines, False)
                for t in succ[label]:
                    if t in dead_in and not out <= dead_in[t]:
                        dead_in[t] |= out
                        changed = True
        for label, lines in blocks:
            run(label, lines, True)
        if hits:
            found[name] = hits
    return found


def main():
    import argparse
    import json
    from pathlib import Path
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ir', type=Path)
    parser.add_argument('--function', default='')
    parser.add_argument('--json', type=Path)
    parser.add_argument('--require-zero', action='store_true')
    args = parser.parse_args()
    found = scan(args.ir.read_text(), args.function)
    records = []
    for name in sorted(found):
        hits = found[name]
        print(f'{len(hits):3d}  {name[:160]}')
        for (alloca, block), access in sorted(hits.items()):
            records.append(dict(function=name, alloca=alloca, block=block, access=access))
            print(f'       {alloca} in block {block}: {access}')
    print(f'== {len(records)} access(es) to stack slots after their lifetime ended, in {len(found)} function(s)')
    if args.json:
        args.json.write_text(json.dumps(records, indent=2) + '\n')
    if args.require_zero and records:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
