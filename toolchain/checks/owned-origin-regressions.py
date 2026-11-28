#!/usr/bin/env python3
"""Verify borrowed origins survive transfer of an outer owned container."""
import argparse,hashlib,json,subprocess
from pathlib import Path
root=Path(__file__).resolve().parents[2]
p=argparse.ArgumentParser();p.add_argument('label');p.add_argument('compiler',type=Path);a=p.parse_args()
out=root/'build/toolchain/results'/a.label;out.mkdir(exist_ok=False)
work=root/'build/toolchain/work'/a.label;work.mkdir(exist_ok=False)
rows=[]
for name,variable in [('positive_borrow',None),('negative_borrow','text'),('positive_embedded_origin',None),('negative_embedded_origin','number')]:
 source=root/'toolchain/probes/owned-arguments'/(name+'.mojo')
 command=[str(a.compiler.resolve(strict=True)),'build','-O','3','--num-threads','2','--Werror','-I',str(root/'toolchain/fixtures/server-corpus'),str(source),'-o',str(work/name)]
 with (out/(name+'.compile.log')).open('w') as log:code=subprocess.run(command,stdout=log,stderr=subprocess.STDOUT,timeout=90).returncode
 diagnostic=(out/(name+'.compile.log')).read_text();run=None
 if variable is None and code==0:
  with (out/(name+'.run.log')).open('w') as log:run=subprocess.run([str(work/name)],stdout=log,stderr=subprocess.STDOUT,timeout=30).returncode
 passed=(code==1 and f"use of uninitialized value '{variable}'" in diagnostic) if variable else (code==run==0)
 rows.append(dict(name=name,source_sha256=hashlib.sha256(source.read_bytes()).hexdigest(),command=command,expected='reject consumed borrowed origin' if variable else 'compile and run',compile_exit=code,run_exit=run,passed=passed))
 (out/(name+'.mojo')).write_bytes(source.read_bytes());(out/'status.json').write_text(json.dumps(rows,indent=2)+'\n');print(name,passed,flush=True)
raise SystemExit(not all(r['passed'] for r in rows))
