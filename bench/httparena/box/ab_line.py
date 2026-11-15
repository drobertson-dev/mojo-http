#!/usr/bin/env python3
"""One line of ab.sh's results: rate from the benchmark's log, per-request costs from perf's
per-second counts over the seconds under full load."""
import re, sys, statistics
p, r, fw, log, perf = sys.argv[1:6]
text = open(log, errors="ignore").read()
best = re.findall(r"=== Best: (\d+).*?Mem: ([^)]*)\)", text)
rates = [int(b[0]) for b in best]
mem = best[-1][1] if best else "?"
fixed = re.findall(r"=== Fixed-rate: (.*?) ===", text)
counts = {}
for line in open(perf, errors="ignore"):
    f = line.strip().split(",")
    if len(f) < 4 or not f[1].isdigit():
        continue
    counts.setdefault(f[3], {})[f[0]] = int(f[1])
u, k, c = (counts.get(n, {}) for n in ("instructions:u", "instructions:k", "cycles"))
cs = counts.get("context-switches", {})
cost = ""
if rates and len(rates) == 1 and c:
    top = max(c.values())
    busy = [t for t in c if c[t] > 0.8 * top and t in u and t in k]
    if busy:
        rate = rates[0]
        cost = " | instr/req u %.0f k %.0f | cycles/req %.0f | Gcycles/s %.1f | cs/kreq %.1f | n=%d" % (
            statistics.median(u[t] for t in busy) / rate,
            statistics.median(k[t] for t in busy) / rate,
            statistics.median(c[t] for t in busy) / rate,
            statistics.median(c[t] for t in busy) / 1e9,
            (statistics.median(cs[t] for t in busy if t in cs) * 1000 / rate) if any(t in cs for t in busy) else -1,
            len(busy),
        )
print(f"{p} r{r} {fw}: {' '.join(map(str, rates))} ({mem}){cost}" + (" | " + fixed[-1][:60] if fixed else ""))
