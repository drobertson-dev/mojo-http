#!/usr/bin/env python3
"""Run tests/regex/corpus.jsonl through this core's engine (the fuzz
oracle's `regex` command, mojo_http/api/regex.mojo) and report every row
it answers differently from Pydantic, and every row its two matchers (the
NFA and the lazy DFA) answer differently from each other.

    pixi run regex-check          (builds the oracle, then runs this)
    python3 tests/regex/check.py build/fuzz/oracle [--show N]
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
        # A size refusal is per core: only syntax refusals must agree.
        want_ok = row["compile"] == "ok"
        if got["compile"] == "size" and row["compile"] == "size":
            continue
        if want_ok and got["compile"] == "ok" and got["engines_agree"] is False:
            kinds["NFA and DFA disagree"] += 1
            bad.append((row, got))
            continue
        if (got["compile"] == "ok") != want_ok or (want_ok and got["match"] != row["match"]):
            kind = f"compile {row['compile']} vs {got['compile']}" if (got["compile"] == "ok") != want_ok else f"match {row['match']} vs {got['match']}"
            kinds[kind] += 1
            bad.append((row, got))
    p.stdin.close()
    p.wait()
    print(f"{len(rows) - len(bad)} of {len(rows)} rows agree with Pydantic")
    for k, n in kinds.most_common():
        print(f"  {n:5d}  {k}")
    for row, got in bad[:show]:
        print("  ", json.dumps({"pattern": row["pattern"], "input": row["input"], "pydantic": [row["compile"], row["match"]], "ours": [got["compile"], got["match"], got["why"]]}, ensure_ascii=False))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
