#!/usr/bin/env python3
"""Each run in a fixed-rate profile's logs: its mean latency, percentiles and worst, and how far the
load generator fell behind its schedule.  latdist.py PROFILE LOG..."""
import re, sys
prof = sys.argv[1]
for path in sys.argv[2:]:
    txt = open(path, errors="replace").read()
    name = path.split("/")[-1]
    # split at run markers within the profile section
    sec = txt.split("/ %s /" % prof, 1)
    if len(sec) < 2:
        continue
    body = sec[1]
    runs = re.split(r"\[run (\d)/\d\]", body)
    for i in range(1, len(runs) - 1, 2):
        r = runs[i + 1]
        m = re.search(r'"min": *(\d+), *"mean": *([\d.]+), *"stdev": *([\d.]+), *"max": *(\d+)', r)
        p = re.search(r'"p50": *(\d+), *"p75": *(\d+), *"p90": *(\d+), *"p99": *(\d+), *"p99_9": *(\d+), *"p99_99": *(\d+)', r)
        lag = re.search(r'"max_schedule_lag_us": *(\d+)', r)
        rate = re.search(r'"requests_per_sec": *([\d.]+)', r) or re.search(r'"rps": *([\d.]+)', r)
        if not (m and p):
            continue
        print("%-42s run%s mean %7.1f p50 %4s p75 %4s p90 %4s p99 %5s p99.9 %6s p99.99 %6s max %6s lag %6s" % (
            name, runs[i], float(m.group(2)), p.group(1), p.group(2), p.group(3), p.group(4), p.group(5), p.group(6), m.group(4), lag.group(1) if lag else "?"))
