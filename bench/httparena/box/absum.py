# absum.py RESULTS: ab.sh's results as a line a profile and round, old against new.
import re, sys
rows={}
for l in open(sys.argv[1]):
    m=re.match(r"(\S+) r(\d) (mojo-old|mojo-http): (\d+)(?: (\d+))? \((\d+)MiB\)(?: \| instr/req u (\d+) k (\d+) \| cycles/req (\d+))?",l)
    if not m: continue
    c=re.search(r"cpu/req ([\d.]+)us \| p99 ([\d.]+)us \| p99.9 ([\d.]+)us",l)
    rows[(m.group(1),m.group(2),m.group(3))]=(int(m.group(4)),int(m.group(7) or 0),int(m.group(9) or 0),float(c.group(1)) if c else None,float(c.group(2)) if c else None,float(c.group(3)) if c else None,int(m.group(6)))
for (p,r,fw),v in sorted(rows.items()):
    if fw!="mojo-old": continue
    n=rows.get((p,r,"mojo-http"))
    if not n: continue
    s="%-18s r%s rate %8d -> %8d (%+.1f%%)"%(p,r,v[0],n[0],100*(n[0]/v[0]-1))
    if v[3]: s+="  cpu/req %.2f -> %.2f us (%+.1f%%)  p99 %.0f -> %.0f  p99.9 %.0f -> %.0f"%(v[3],n[3],100*(n[3]/v[3]-1),v[4],n[4],v[5],n[5])
    else: s+="  instr u %d -> %d (%+.1f%%)  cycles %d -> %d (%+.1f%%)  mem %d -> %d MiB"%(v[1],n[1],100*(n[1]/max(v[1],1)-1),v[2],n[2],100*(n[2]/max(v[2],1)-1),v[6],n[6])
    print(s)
