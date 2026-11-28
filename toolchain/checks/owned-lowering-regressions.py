#!/usr/bin/env python3
"""Check owned argument and empty-access lowering, plus existing ABI fixtures."""
import argparse,hashlib,json,os,subprocess,sys
from pathlib import Path
root=Path(__file__).resolve().parents[2]
a=argparse.ArgumentParser();a.add_argument('label');args=a.parse_args()
source=Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE',root/'build/toolchain/work/modular-1.2'))
bins=source/'bazel-bin';opt=bins/'Mojo/tools/kgen-opt/kgen-opt';check=bins/'external/+llvm_configure+llvm-project/llvm/FileCheck'
out=root/'build/toolchain/results'/args.label;out.mkdir(exist_ok=False)
argflags=['-allow-unregistered-dialect','-lower-arg-conventions=mem-to-reg-size-limit=256','-verify-parameters']
popflags=['-pass-pipeline=builtin.module(lower-kgen-to-llvm,llvm.func(lower-pop-to-llvm))']
cases=[(root/'toolchain/probes/indirect-owned-arguments.mlir',argflags),(root/'toolchain/probes/owned-async-arguments.mlir',argflags),(root/'toolchain/probes/async-capture-arguments.mlir',argflags),(root/'toolchain/probes/zero-byte-memory-access.mlir',popflags)]
for name in ['lower-arg-conventions','lower-arg-conventions-debuginfo','lower-arg-conventions-mem2reg']:
 path=source/'Mojo/test/kgen/transforms'/(name+'.mlir')
 line=next(x for x in path.read_text().splitlines() if x.startswith('// RUN:'))
 import shlex
 flags=shlex.split(line.split('kgen-opt',1)[1].split('|',1)[0].replace('%s',''))
 cases.append((path,flags))
cases.append((source/'Mojo/test/kgen/pop-to-llvm/union.mlir',['-pass-pipeline=builtin.module(lower-kgen-to-llvm,llvm.func(lower-pop-to-llvm,canonicalize))']))
cases=[(path,flags,'CHECK') for path,flags in cases]
lifetime=root/'toolchain/probes/owned-async-lifetime.mlir'
cases.extend([(lifetime,['-allow-unregistered-dialect','-canonicalize'],'EARLY'),(lifetime,['-allow-unregistered-dialect','-canonicalize','-lower-arg-conventions=mem-to-reg-size-limit=256','-canonicalize','-verify-parameters'],'LOWER')])
rows=[]
for path,flags,prefix in cases:
 name=path.stem+('' if prefix=='CHECK' else '-'+prefix.lower());command=[str(opt),*flags,str(path)]
 with (out/(name+'.mlir')).open('w') as lowered,(out/(name+'.lower.log')).open('w') as log:
  code=subprocess.run(command,stdout=lowered,stderr=log,timeout=90).returncode
 checkcmd=[str(check),str(path),'--check-prefix='+prefix,'--input-file='+str(out/(name+'.mlir'))]
 checked=None
 if code==0:
  with (out/(name+'.check.log')).open('w') as log:checked=subprocess.run(checkcmd,stdout=log,stderr=subprocess.STDOUT,timeout=30).returncode
 rows.append(dict(input=str(path),sha256=hashlib.sha256(path.read_bytes()).hexdigest(),command=command,lower_exit=code,check_command=checkcmd,check_exit=checked));(out/(name+'.input.mlir')).write_bytes(path.read_bytes());(out/'status.json').write_text(json.dumps(rows,indent=2)+'\n');print(name,code,checked,flush=True)
raise SystemExit(any(r['lower_exit']!=0 or r['check_exit']!=0 for r in rows))
