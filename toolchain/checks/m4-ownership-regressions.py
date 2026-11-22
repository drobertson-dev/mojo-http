#!/usr/bin/env python3
"""Run pinned ownership fixtures using their retained upstream command shapes.

Both baseline and corrected lifetime passes process the same parser output.
Commands, source hashes, every diagnostic and actual exit code are retained.
"""
from pathlib import Path
import os
import argparse,hashlib,json,subprocess,time,re,sys
root=Path(__file__).resolve().parents[2]
source=Path(os.environ.get('MOJO_HTTP_TOOLCHAIN_SOURCE', root/'build/toolchain/work/modular-1.2')).resolve(strict=True)
bins=source/'bazel-bin'
baseline=root/'build/toolchain/work/m4-immediate-frozen-a564b6d2/bin'
parser=argparse.ArgumentParser()
parser.add_argument('label')
parser.add_argument('--after-only', action='store_true', help='Validate corrected fixtures without a retained before-toolchain snapshot.')
args=parser.parse_args()
label=args.label
assert re.fullmatch('[a-zA-Z0-9_-]+',label)
out=root/'build/toolchain/results'/label
work=root/'build/toolchain/work'/label
out.mkdir(exist_ok=False);work.mkdir(exist_ok=False)
files=sorted((source/'Mojo/test/mojo-parser/ownership').glob('*.mojo'))
records=[]
def run(cmd,log,output=None):
    with log.open('wb') as err:
        err.write(('COMMAND: '+repr(cmd)+'\n').encode());err.flush()
        if output:
            with output.open('wb') as stream:
                p=subprocess.run(cmd,stdout=stream,stderr=err,cwd=source,timeout=90)
        else:
            p=subprocess.run(cmd,stdout=err,stderr=err,cwd=source,timeout=90)
    return p.returncode
for file in files:
    name=file.stem
    parsed=work/(name+'.input.mlir')
    runs=[line[7:] for line in file.read_text().splitlines() if line.startswith('# RUN: ')]
    translate=[str(bins/'Mojo/tools/kgen-translate/kgen-translate'),'-import-mojo','-mojo-enable-prebuilt-packages','-mojo-search-paths='+str(source/'Mojo/test/test-packages'),str(file)]
    if 'mlir-print-debuginfo' in runs[0]:translate+=['--mlir-print-debuginfo']
    row={'file':str(file.relative_to(source)),'sha256':hashlib.sha256(file.read_bytes()).hexdigest(),'parse_command':translate,'parse_exit':run(translate,out/(name+'.parse.log'),parsed),'versions':{}}
    variants=[('after',bins)] if args.after_only else [('before',baseline),('after',bins)]
    for variant,base in variants:
        logbase=name+'.'+variant
        opt=[str(base/'Mojo/tools/kgen-opt/kgen-opt'),str(parsed),'-lower-semantic-cf','-check-lifetimes']
        if any('verify-parameters' in line for line in runs):opt+=['-verify-parameters']
        if any('verify-diagnostics' in line for line in runs):opt+=['-verify-diagnostics']
        lowered=work/(logbase+'.lowered.mlir')
        code=run(opt,out/(logbase+'.lower.log'),lowered) if row['parse_exit']==0 else None
        checkcmd=[str(base/'external/+llvm_configure+llvm-project/llvm/FileCheck'),str(file),'--input-file='+str(lowered)]
        check=run(checkcmd,out/(logbase+'.check.log')) if code==0 and any('FileCheck' in line for line in runs) else None
        row['versions'][variant]={'lower_command':opt,'lower_exit':code,'check_command':checkcmd,'check_exit':check}
    debug=[line for line in runs if 'debug-level full' in line]
    if debug:
        dcmd=translate+['--debug-level','full','-o','/dev/null']
        row['debug_command']=dcmd;row['debug_exit']=run(dcmd,out/(name+'.debug.log'))
    records.append(row)
    print(name,{v:(r['lower_exit'],r['check_exit']) for v,r in row['versions'].items()},flush=True)
(out/'status.json').write_text(json.dumps({'source_revision':subprocess.check_output(['git','rev-parse','HEAD'],cwd=source,text=True).strip(),'cases':records},indent=2)+'\n')
failed=any(row['parse_exit']!=0 or row.get('debug_exit',0)!=0 or any(r['lower_exit']!=0 or r['check_exit'] not in (None,0) for r in row['versions'].values()) for row in records)
sys.exit(1 if failed else 0)
