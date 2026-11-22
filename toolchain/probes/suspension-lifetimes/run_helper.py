"""Build the native synchronous-helper control under the selected ASAN compiler."""
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT/'toolchain/checks'))
from candidate_config import candidate_manifest
from sanitizer_runtime import configure, link_flags

label = sys.argv[1]
source = ROOT/'toolchain/probes/suspension-lifetimes/native_list_stack_helper.mojo'
out = ROOT/'build/toolchain/results'/label
work = ROOT/'build/toolchain/work'/label
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
env = os.environ.copy()
env.pop('ASAN_OPTIONS', None)
runtime = configure(ROOT, env)
manifest = candidate_manifest(ROOT)
binary = work/'control'
command = [sys.executable,'-B','toolchain/checks/candidate-mojo.py','build','-O3',
           '--num-threads','2','-g1','--sanitize','address',*link_flags(runtime),
           '-I',str(ROOT),str(source),'-o',str(binary)]
compiled = subprocess.run(command,cwd=ROOT,env=env,capture_output=True,text=True,timeout=180)
(out/'compile.log').write_text(compiled.stdout+compiled.stderr)
ran = None
if compiled.returncode == 0:
    ran = subprocess.run([str(binary)],cwd=ROOT,env=env,capture_output=True,text=True,timeout=60)
    (out/'run.log').write_text(ran.stdout+ran.stderr)
sha = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
record = {'host':platform.platform(),'manifest':str(manifest),
          'manifest_sha256':sha(manifest),'source_sha256':sha(source),
          'asan_runtime_sha256':sha(runtime),'asan_options':env['ASAN_OPTIONS'],
          'command':command,'compile_exit':compiled.returncode,
          'run_exit':ran.returncode if ran else None,
          'binary_sha256':sha(binary) if ran else None,
          'passed':compiled.returncode == 0 and ran is not None and ran.returncode == 0}
(out/'status.json').write_text(json.dumps(record,indent=2)+'\n')
print('PASS' if record['passed'] else 'FAIL',label)
raise SystemExit(not record['passed'])
