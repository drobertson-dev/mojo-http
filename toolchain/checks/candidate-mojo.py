#!/usr/bin/env python3
"""Use the explicitly validated local compiler, rejecting missing/drifted bits.

A shared lock allows concurrent example server/client runs but prevents a
controlled compiler rebuild from replacing their matched toolchain artifacts.
No installed Pixi package is edited. Python is only a development launcher.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from candidate_config import candidate_manifest

ROOT = Path(__file__).resolve().parents[2]
manifest = candidate_manifest(ROOT)
if not manifest.is_file():
    raise SystemExit('No validated compiler is selected. Run pixi run toolchain-setup; see docs/BUILDING.md.')
config = json.loads(manifest.read_text())
lock_path = ROOT / config.get('lock_file', 'build/toolchain/work/source-work.lock')
lock_path.parent.mkdir(parents=True, exist_ok=True)
lock = lock_path.open('a+')
try:
    fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
except BlockingIOError:
    raise SystemExit('A source compiler build/test batch is active. Retry after that batch finishes.')

def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def verify():
    recipe = ROOT / 'toolchain/toolchain.lock.json'
    if config.get('recipe_sha256') != digest(recipe):
        raise SystemExit('Compiler source recipe changed. Run pixi run toolchain-setup to rebuild and validate it.')
    for name, item in config['artifacts'].items():
        if item is None:
            continue
        path = Path(item['path'])
        if not path.is_file() or digest(path) != item['sha256']:
            raise SystemExit(f'Validated compiler artifact missing or changed: {name}. Revalidate before using it.')
    stdlib = Path(config['stdlib_root'])
    files = {str(file.relative_to(stdlib)): digest(file)
             for file in sorted(stdlib.rglob('*')) if file.is_file()}
    tree = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()
    if tree != config['stdlib_tree_sha256']:
        raise SystemExit('Validated standard library changed. Revalidate the matched toolchain before using it.')
    launcher = ROOT / config['launcher']
    if not launcher.is_file() or digest(launcher) != config['launcher_sha256']:
        raise SystemExit('Validated compiler launcher is missing or changed.')
    return launcher

launcher = verify()
# Pixi may activate the release package around this development command. The
# Bazel launcher supplies its own complete package/stdlib/runtime environment.
env = {key: value for key, value in os.environ.items()
       if not key.startswith('MODULAR_MOJO_MAX_') and key != 'MODULAR_HOME'}
try:
    result = subprocess.run([str(launcher), *sys.argv[1:]], cwd=ROOT, env=env, check=False)
    code = result.returncode
finally:
    verify()
raise SystemExit(code if code >= 0 else 128 - code)
