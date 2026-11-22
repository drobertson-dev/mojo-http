#!/usr/bin/env python3
"""Copy matched candidate artifacts without changing bytes; outer EX lock required."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import re
import platform

ROOT = Path(__file__).resolve().parents[2]
p = argparse.ArgumentParser()
p.add_argument('--manifest', type=Path, required=True)
p.add_argument('--name', required=True)
p.add_argument('--label', required=True)
a = p.parse_args()
if not all(re.fullmatch(r'[a-zA-Z0-9_-]+', value) for value in (a.name, a.label)):
    p.error('use simple fresh snapshot/result labels')
old = json.loads(a.manifest.read_text())
snapshot = ROOT/'build/toolchain/work'/a.name
snapshot.mkdir(exist_ok=False)
bins = snapshot/'bin'
def digest(p):
    with Path(p).open('rb') as f: return hashlib.file_digest(f,'sha256').hexdigest()
new = dict(old)
new['artifacts'] = {}
new['artifact_copy_methods'] = {}

def copy_artifact(source, destination):
    # CoW clones remain independent files while avoiding another full compiler
    # copy on APFS/Btrfs. Other filesystems retain the existing copy behavior.
    command = (['/bin/cp', '-c'] if platform.system() == 'Darwin'
               else ['cp', '--reflink=always', '--'])
    result = subprocess.run([*command, str(source), str(destination)],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if result.returncode:
        shutil.copy2(source, destination)
        return 'copy'
    shutil.copystat(source, destination)
    return 'copy-on-write'

for name,item in old['artifacts'].items():
    assert digest(item['path']) == item['sha256'], name
    destination = bins/name
    destination.parent.mkdir(parents=True, exist_ok=True)
    new['artifact_copy_methods'][name] = copy_artifact(item['path'], destination)
    assert digest(destination) == item['sha256'],name
    new['artifacts'][name] = dict(path=str(destination),sha256=item['sha256'])
stdlib = bins/'Mojo/stdlib/std'
for name,sha in old['stdlib_files'].items():
    src=Path(old['stdlib_root'])/name
    assert digest(src)==sha
    dest=stdlib/name;dest.parent.mkdir(parents=True,exist_ok=True)
    new['artifact_copy_methods']['stdlib/' + name] = copy_artifact(src, dest)
    assert digest(dest)==sha
new['stdlib_root']=str(stdlib)
# Preserve the existing loader-relative rpath layout, using only local links.
suffix = 'dylib' if platform.system() == 'Darwin' else 'so'
if suffix == 'dylib':
    for directory,lib in [('Support','libMSupportGlobals.dylib'),('AsyncRT','libAsyncRTRuntimeGlobals.dylib'),('Mojo','libKGENCompilerRTShared.dylib')]:
        dst=bins/'_solib_darwin_arm64'/('_U'+directory)/lib
        dst.parent.mkdir(parents=True,exist_ok=True)
        dst.symlink_to(os.path.relpath(bins/directory/lib,dst.parent))
else:
    source_bins = Path(old['source_checkout'])/'bazel-bin'
    artifacts = {Path(item['path']).resolve(): name for name,item in old['artifacts'].items()}
    links = {}
    for directory in source_bins.glob('_solib*'):
        for link in directory.rglob('*'):
            if link.is_symlink() and link.resolve() in artifacts:
                relative = link.relative_to(source_bins)
                destination = bins/relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                target = bins/artifacts[link.resolve()]
                destination.symlink_to(os.path.relpath(target, destination.parent))
                links[str(relative)] = str(target.relative_to(bins))
    if not links:
        raise RuntimeError('no source-build Linux solib links found; inspect ELF RPATH before freezing')
    new['loader_links'] = links
launcher=snapshot/'mojo'
q=shlex.quote
compiler=bins/'Mojo/tools/mojo/mojo-full'
runtime=bins/f'Mojo/libKGENCompilerRTShared.{suffix}'
launcher.write_text('#!/bin/bash\n'+
    'export MODULAR_MOJO_MAX_COMPILERRT_PATH='+q(str(runtime))+'\n'+
    'export MODULAR_MOJO_MAX_SHARED_LIBS='+q(str(runtime)+',-Xlinker,-rpath,-Xlinker,'+str(runtime.parent))+'\n'+
    'export MODULAR_MOJO_MAX_IMPORT_PATH='+q(str(stdlib))+'\n'+
    'export MODULAR_CRASH_REPORTING_ENABLED=0\n'+
    'export BUILD_WORKING_DIRECTORY='+q(str(ROOT))+'\n'+
    'export BUILD_WORKSPACE_DIRECTORY='+q(old.get('source_checkout', str(ROOT/'build/toolchain/work/modular')))+'\n'+
    'export BUILD_EXECROOT='+q(str(bins))+'\n'+
    'export BUILD_ID='+q(a.name)+'\n'+
    'export RUNNING_DIRECTLY=true\n'+
    'cd '+q(str(ROOT))+'\n'+
    'exec '+q(str(compiler))+' "$@"\n')
launcher.chmod(0o755)
new['launcher']=str(launcher.relative_to(ROOT));new['launcher_sha256']=digest(launcher)
new['base_launcher']=old['launcher'];new['base_launcher_sha256']=old['launcher_sha256']
new['launcher_adjustment']='Copied artifacts retain exact bytes. Local solib links preserve loader-relative rpaths; launcher points compiler/runtime/stdlib at frozen snapshot, working directory remains project root. No install_name_tool or binary edits.'
new['lock_file']=str((snapshot/'use.lock').relative_to(ROOT))
new['preserved_from']='build/toolchain/results/'+a.label+'-original-manifest.json'
(ROOT/new['preserved_from']).write_text(json.dumps(old,indent=2)+'\n')
(ROOT/('build/toolchain/results/'+a.label+'-candidate-manifest.json')).write_text(json.dumps(new,indent=2)+'\n')
loader_tool = 'otool' if suffix == 'dylib' else 'readelf'
report={'original':old,'frozen':new,loader_tool:{}}
for name,item in new['artifacts'].items():
    command = ['otool','-L',item['path']] if suffix == 'dylib' else ['readelf','-d',item['path']]
    report[loader_tool][name]=subprocess.check_output(command,text=True)
    if suffix == 'so':
        report.setdefault('ldd', {})[name] = subprocess.check_output(['ldd',item['path']], text=True)
        if 'not found' in report['ldd'][name] or old['source_checkout'] in report['ldd'][name]:
            raise RuntimeError('frozen loader still needs missing/source artifacts: ' + name)
(ROOT/('build/toolchain/results/'+a.label+'.json')).write_text(json.dumps(report,indent=2)+'\n')
print(launcher)
