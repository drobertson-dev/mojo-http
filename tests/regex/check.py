#!/usr/bin/env python3
"""Run tests/regex/corpus.jsonl through this core's engine (the fuzz
oracle's `regex` command, mojo_http/regex/engine.mojo) and report every row
it answers differently from Pydantic, and every row its two matchers (the
NFA and the lazy DFA) answer differently from each other.

    pixi run regex-check          (builds the oracle, then runs this)
    python3 tests/regex/check.py build/fuzz/oracle [--show N]

Compilation is compared exactly: `ok`, `syntax` and `size` must each be
Pydantic's. A size refusal here where Pydantic compiles, or the reverse, is
a size-limit difference (each core has its own limit, limits.jsonl): it is
reported apart and fails the check, as nothing records one today. The
oracle must exit with status 0 too.
"""
import json
import subprocess
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent


def main():
    oracle = sys.argv[1]
    show = int(sys.argv[sys.argv.index("--show") + 1]) if "--show" in sys.argv else 15
    p = subprocess.Popen([oracle], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    rows = [json.loads(line) for line in (HERE / "corpus.jsonl").open()]
    bad, kinds = [], Counter()
    for row in rows:
        text = "-" if row["input"] is None else row["input"].encode().hex()
        p.stdin.write(f"regex {row['pattern'].encode().hex()} {text}\n".encode())
        line = p.stdout.readline()
        if not line:
            sys.exit(f"the oracle stopped on {row}")
        got = json.loads(line)
        want, have = row["compile"], got["compile"]
        if want != have:
            sized = {want, have} == {"ok", "size"}
            kind = f"size-limit difference: Pydantic {want}, here {have}" if sized else f"compile {want} vs {have}"
            kinds[kind] += 1
            bad.append((row, got))
            continue
        if want != "ok":
            continue  # the same refusal
        if got["engines_agree"] is False:
            kinds["NFA and DFA disagree"] += 1
            bad.append((row, got))
        elif got["match"] != row["match"]:
            kinds[f"match {row['match']} vs {got['match']}"] += 1
            bad.append((row, got))
    p.stdin.close()
    status = p.wait()
    print(f"{len(rows) - len(bad)} of {len(rows)} rows agree with Pydantic")
    if status != 0:
        print(f"  the oracle exited with status {status}")
    for k, n in kinds.most_common():
        print(f"  {n:5d}  {k}")
    for row, got in bad[:show]:
        print("  ", json.dumps({"pattern": row["pattern"], "input": row["input"], "pydantic": [row["compile"], row["match"]], "ours": [got["compile"], got["match"], got["why"]]}, ensure_ascii=False))
    sys.exit(1 if bad or status != 0 else 0)


if __name__ == "__main__":
    main()
