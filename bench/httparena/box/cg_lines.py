#!/usr/bin/env python3
"""Source lines from cg_run.sh's cg-NAME.lines.txt, per request.

  cg_lines.py FILE REQUESTS SOURCE_SUFFIX [MIN]   instructions on each line of one source file
  cg_lines.py FILE REQUESTS --misses [MIN]        (CG_CACHE=1) the lines that miss the cache most
"""
import re, sys

f, reqs = sys.argv[1], int(sys.argv[2])
misses = sys.argv[3] == "--misses"
lo = float(sys.argv[4]) if len(sys.argv) > 4 else (0.4 if misses else 50)
cols = 3 if misses else 1  # misses: last-level reads, writes, then instructions
pat = re.compile(r"\s*" + r"\s+".join([r"([\d,]+|\.)"] * cols) + r"\s?(.*)")
src, lineno, rows = None, 0, []
for line in open(f, errors="replace"):
    m = re.match(r"-- Auto-annotated source: (.*)", line)
    if m:
        src = m.group(1).strip()
        continue
    if src is None:
        continue
    m = re.match(r"-- line (\d+) -+", line)
    if m:
        lineno = int(m.group(1)) - 1
        continue
    if line.startswith("--"):
        continue
    m = pat.match(line.rstrip("\n"))
    if not m:
        continue
    lineno += 1
    v = [0 if m.group(i) == "." else int(m.group(i).replace(",", "")) for i in range(1, cols + 1)]
    text = m.group(cols + 1).strip()
    if text.startswith("=>") and misses:
        continue  # a call's line: its callee's misses, counted where they happen
    if misses:
        if (v[0] + v[1]) / reqs >= lo:
            rows.append(((v[0] + v[1]) / reqs, "%5.1f %5.1f  %s:%d  %s" % (v[0] / reqs, v[1] / reqs, src.replace("/work/", ""), lineno, text[:100])))
    elif src.endswith(sys.argv[3]) and v[0] / reqs >= lo:
        rows.append((-lineno, "%5d %9.0f  %s" % (lineno, v[0] / reqs, text[:120])))
for _, row in sorted(rows, reverse=True):
    print(row)
