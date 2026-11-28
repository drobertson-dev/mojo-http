#!/usr/bin/env python3
"""Summarise ~/diag for one profile: per-request counters for each framework."""
import re, sys, os
D = os.path.expanduser("~/diag"); prof = sys.argv[1]; fws = sys.argv[2:]
for fw in fws:
    b = f"{D}/{fw}-{prof}"
    rate = int(re.search(r"Best: (\d+)", open(b + ".rates.txt").read()).group(1))
    st = {}
    for line in open(b + ".stat.txt"):
        p = line.strip().split(",")
        if len(p) > 3 and p[0].isdigit(): st[p[2]] = int(p[0])
    per = lambda k: st.get(k, 0) / 3 / rate
    bpf = open(b + ".bpf.txt").read()
    g = lambda k: int(m.group(1)) if (m := re.search(rf"@{k}: (\d+)", bpf)) else 0
    mp = [l.split() for l in open(b + ".mpstat.txt") if l.startswith("Average:")]
    srv = [r for r in mp if r[1].isdigit() and int(r[1]) < 16]; cli = [r for r in mp if r[1].isdigit() and int(r[1]) >= 16]
    avg = lambda rows, i: sum(float(r[i]) for r in rows) / max(1, len(rows))
    print(f"{fw:10} {prof}: {rate:>9} req/s | instr/req u {per('instructions:u'):7.0f} k {per('instructions:k'):7.0f} | cycles/req {per('cycles'):7.0f} | cache-miss/req {per('cache-misses'):6.1f} dTLB {per('dTLB-load-misses'):5.2f} | cs/kreq {1000*per('context-switches'):5.1f} | enters/req {per('syscalls:sys_enter_io_uring_enter'):.3f} syscalls/req {per('raw_syscalls:sys_enter'):.3f}")
    print(f"{'':10} sends/req {g('sends')/3/rate:.3f} ({g('sbytes')/max(1,g('sends')):.0f} B each, {g('sbytes')/3/rate:.0f} B/req) recvs/req {g('recvs')/3/rate:.3f} ({g('rbytes')/max(1,g('recvs')):.0f} B each) | server cores usr {avg(srv,2):.1f} sys {avg(srv,4):.1f} soft {avg(srv,7):.1f} idle {avg(srv,11):.1f} | client cores usr {avg(cli,2):.1f} sys {avg(cli,4):.1f} soft {avg(cli,7):.1f} idle {avg(cli,11):.1f}")
