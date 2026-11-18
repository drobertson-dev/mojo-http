# lat_field.py DIR PROFILE ROUND FW[,FW...]: HttpArena's fixed-rate score for each entry, against the field given
# (scripts/latency_score.py's formula; the run benchmark.sh kept is found by its p99).
import math, re, sys, os
FULL={"latency-1m":950000.0,"latency-10k":9500.0,"latency-500k-8cpu":475000.0,"8gbit":47500.0}
d,p,r,fws=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4].split(",")
pat=sys.argv[5] if len(sys.argv)>5 else "%s/%s-%s-%s.log"
rows=[]
for fw in fws:
    try: t=open(pat%(d,fw,p,r)).read()
    except Exception: continue
    m=re.search(r"=== Fixed-rate: cpu/req ([\d.]+)us \| p99 ([\d.]+)us \| p99.9 ([\d.]+)us \| rate_ratio ([\d.]+)",t)
    b=re.search(r"=== Best: (\d+) req/s",t)
    if not m or not b: continue
    cpu,p99=float(m.group(1)),float(m.group(2))
    mean=None
    for blk in re.finditer(r'"mean": ([\d.]+), "stdev".*?"p99": (\d+)',t,re.S):
        if float(blk.group(2))==p99: mean=float(blk.group(1))
    rows.append(dict(fw=fw,rps=float(b.group(1)),cpu=cpu,p99=p99,mean=mean))
def best(k): 
    v=[x[k] for x in rows if x.get(k)]; return min(v) if v else None
bc,bp,bm=best("cpu"),best("p99"),best("mean")
cl=lambda v:0.0 if v<0 else 1.0 if v>1 else v
for x in rows:
    rf=cl(x["rps"]/FULL[p]); cs=cl(bc/x["cpu"]); ps=cl(1-math.log10(max(x["p99"],bp)/bp)/3); ms=cl(1-math.log10(max(x["mean"],bm)/bm)) if x["mean"] else 0
    x["score"]=100*rf*(0.5*cs+0.25*ps+0.25*ms); x["parts"]=(rf,cs,ps,ms)
top=max(x["score"] for x in rows)
for x in sorted(rows,key=lambda x:-x["score"]):
    print("%-18s r%s %-19s score %5.1f (%5.1f%% of best) | cpu %6.2f us  p99 %8.0f us  mean %8.1f us | rate %.3f cpu %.3f p99 %.3f mean %.3f"%(p,r,x["fw"],x["score"],100*x["score"]/top,x["cpu"],x["p99"],x["mean"] or 0,*x["parts"]))
