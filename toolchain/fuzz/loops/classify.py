import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen2, gen3, interp, drive
def classify(seed, lege, genmod=gen2):
    genmod.LEGE = lege
    t = genmod.generate(seed)
    path = f'cls_{seed}.mlir'; open(path, 'w').write(t)
    base = drive.behaviours(interp.parse_module(t), 'f', None)
    res = {}
    pipes = {
      'raise,lower': 'raise-for-loops, lower-loops',
      'canon,lower': 'canonicalize, lower-loops',
      'canon,raise,lower': 'canonicalize, raise-for-loops, lower-loops',
      'canon,raise,canon,lower': 'canonicalize, raise-for-loops, canonicalize, lower-loops',
      'raise,canon,lower': 'raise-for-loops, canonicalize, lower-loops',
      'canon,raise,unroll,canon,raise,lower': 'canonicalize, raise-for-loops, loop-unrolling{optimization-level=3}, canonicalize, raise-for-loops, lower-loops',
    }
    for k, p in pipes.items():
        for binname, binary in (('new', drive.B), ('old', drive.OLD)):
            rc, out, err = drive.run_tool(binary, path, ['-pass-pipeline=builtin.module(kgen.func(' + p + '))'])
            if rc: res[(k, binname)] = 'CRASH' if 'Assertion' in err else 'FAIL'; continue
            nb = drive.behaviours(interp.parse_module(out), 'f', None, limit=600000)
            same = all(x == y or x[0][0] in ('steplimit', 'undef') for x, y in zip(base, nb))
            res[(k, binname)] = 'same' if same else 'DIFF'
    return res
for seed, lege in [(40593, False), (130391, True), (130621, True), (130651, True)]:
    r = classify(seed, lege)
    print(seed, {f'{k[0]}/{k[1]}': v for k, v in r.items()})
