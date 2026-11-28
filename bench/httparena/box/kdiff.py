# kdiff.py A.txt B.txt [MIN]: kinstr.sh's two lists side by side, the symbols that differ by MIN instructions a request or more
import sys
def load(p):
    d = {}
    for l in open(p).read().splitlines()[1:]:
        v, s = l.split()
        d[s] = d.get(s, 0) + float(v)
    return d
a, b = load(sys.argv[1]), load(sys.argv[2]); lo = float(sys.argv[3]) if len(sys.argv) > 3 else 25
print(open(sys.argv[1]).readline().strip(), "|", open(sys.argv[2]).readline().strip())
rows = sorted(((a.get(s, 0) - b.get(s, 0), s) for s in set(a) | set(b)), reverse=True)
for d, s in rows:
    if abs(d) >= lo: print("%+8.2f  %8.2f %8.2f  %s" % (d, a.get(s, 0), b.get(s, 0), s))
print("sum of listed symbols: %.0f vs %.0f" % (sum(a.values()), sum(b.values())))
