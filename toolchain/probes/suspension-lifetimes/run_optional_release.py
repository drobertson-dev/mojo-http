"""Record the Optional-before-await behavior on the unchanged release compiler
(Modular's Mojo 1.2.0, in the pixi environment `stock`)."""
import hashlib
import json
from pathlib import Path
import platform
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
source = ROOT/'toolchain/probes/suspension-lifetimes/optional_before_await.mojo'
out = ROOT/'build/toolchain/results'/sys.argv[1]
work = ROOT/'build/toolchain/work'/sys.argv[1]
out.mkdir(exist_ok=False)
work.mkdir(exist_ok=False)
mojo = ROOT/'.pixi/envs/stock/bin/mojo'
binary = work/'release-control'
# Pixi supplies the release stdlib search paths. Invoking the bare binary
# outside its environment would only test a broken launcher setup.
command = ['pixi','run','-e','stock',str(mojo),'build','-O3',str(source),'-o',str(binary)]
try:
    result = subprocess.run(command,cwd=ROOT,capture_output=True,text=True,timeout=90)
    code = result.returncode
    output = result.stdout+result.stderr
except subprocess.TimeoutExpired as error:
    code = 'timeout'
    output = str(error)
(out/'compile.log').write_text(output)
ran = None
if code == 0:
    ran = subprocess.run([str(binary)],cwd=ROOT,capture_output=True,text=True,timeout=30)
    (out/'run.log').write_text(ran.stdout+ran.stderr)
sha = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
record = {'host':platform.platform(),'release_compiler':str(mojo),
          'release_compiler_sha256':sha(mojo),'source_sha256':sha(source),
          'command':command,'compile_exit':code,'run_exit':ran.returncode if ran else None,
          'binary_sha256':sha(binary) if ran else None}
(out/'status.json').write_text(json.dumps(record,indent=2)+'\n')
print('release compile exit',code,'run exit',record['run_exit'])
