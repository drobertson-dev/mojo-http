#!/usr/bin/env python3
"""Run O0 ASAN ownership controls through an immutable candidate manifest."""
import argparse,hashlib,json,os,subprocess,sys,time
from pathlib import Path
root=Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / 'toolchain/checks'))
from sanitizer_runtime import configure as configure_sanitizer, link_flags
p=argparse.ArgumentParser();p.add_argument('label');p.add_argument('manifest',type=Path);a=p.parse_args()
out=root/'build/toolchain/results'/a.label;out.mkdir(exist_ok=False)
work=root/'build/toolchain/work'/a.label;work.mkdir(exist_ok=False)
manifest=a.manifest.resolve(strict=True)
def sha(path):return hashlib.sha256(path.read_bytes()).hexdigest()
env=os.environ.copy();env.update(MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest),ASAN_OPTIONS='detect_stack_use_after_return=1:abort_on_error=1')
rt=configure_sanitizer(root,env)
record=dict(manifest=str(manifest),manifest_sha256=sha(manifest),asan_options=env['ASAN_OPTIONS'],cases=[])
paths=[root/'toolchain/fixtures/server-corpus/tests'/(name+'.mojo') for name in ['test_coroutines','test_executor_lifetimes','test_channel_lifetimes','test_raising_await','test_owned_async_arguments']]+[root/'toolchain/probes/asan_negative.mojo']
for source in paths:
 name=source.stem;command=[sys.executable,'toolchain/checks/candidate-mojo.py','build','-O','0','--num-threads','2','--Werror','-g1','--sanitize','address',*link_flags(rt),'-I',str(root/'toolchain/fixtures/server-corpus'),str(source),'-o',str(work/name)];start=time.monotonic()
 with (out/(name+'.compile.log')).open('w') as log:code=subprocess.run(command,cwd=root,env=env,stdout=log,stderr=subprocess.STDOUT,timeout=180).returncode
 run=None
 if code==0:
  with (out/(name+'.run.log')).open('w') as log:run=subprocess.run([str(work/name)],env=env,stdout=log,stderr=subprocess.STDOUT,timeout=120).returncode
 if name=='asan_negative':passed=code==0 and run==-6 and 'ERROR: AddressSanitizer: heap-buffer-overflow' in (out/(name+'.run.log')).read_text()
 else:passed=code==run==0
 row=dict(source=str(source.relative_to(root)),source_sha256=sha(source),command=command,compile_exit=code,run_exit=run,expected='ASAN heap-buffer-overflow' if name=='asan_negative' else 'success',passed=passed,seconds=round(time.monotonic()-start,3));record['cases'].append(row);(out/(name+'.mojo')).write_bytes(source.read_bytes());(out/'status.json').write_text(json.dumps(record,indent=2)+'\n');print(name,code,run,passed,flush=True)
assert sha(manifest)==record['manifest_sha256']
record['passed']=all(r['passed'] for r in record['cases']);(out/'status.json').write_text(json.dumps(record,indent=2)+'\n')
raise SystemExit(not record['passed'])
