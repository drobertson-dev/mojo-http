#!/usr/bin/env python3
"""Build the isolated source checkout on macOS or Linux.

Does not change xcode-select, installed toolchains, or compiler source. This is
development tooling; Python is not a dependency of the native runtime.
"""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import re
import shlex
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
REVISION = '10bc34d0f7556a865a901890a862fc7d1e4fe06b'
p = argparse.ArgumentParser()
p.add_argument('label')
p.add_argument('--checkout', type=Path, default=ROOT / 'build/toolchain/work/modular-1.3')
p.add_argument('--revision', default=REVISION, help='Exact expected source commit')
p.add_argument('--sdk', type=Path, default=Path('/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk'))
p.add_argument('--jobs', type=int, default=4)
p.add_argument('--memory-mib', type=int, default=10240)
p.add_argument('--target', default='//Mojo:mojo')
p.add_argument('--cache', choices=['public', 'none'], default='none',
               help='Use the upstream public cache, or fetch and build locally')
a = p.parse_args()
if not re.fullmatch(r'[a-zA-Z0-9_-]+', a.label):
    p.error('label must contain only letters, numbers, underscore or hyphen')
if a.jobs < 1 or a.memory_mib < 1:
    p.error('resource budgets must be positive')
checkout = a.checkout.resolve(strict=True)
host = platform.system()
if host not in ('Darwin', 'Linux'):
    p.error('source builds are supported on macOS and Linux')
sdk = a.sdk.resolve(strict=True) if host == 'Darwin' else None
if sdk is not None and not (sdk / 'SDKSettings.json').is_file():
    p.error('SDK must be an existing macOS SDK directory')

def git(*args):
    return subprocess.check_output(['git', '-C', str(checkout), *args], text=True).strip()

revision = git('rev-parse', 'HEAD')
if revision != a.revision:
    p.error(f'checkout must be pinned to {a.revision}; found {revision}')

def version_flags(revision):
    """The release tag's source is the release: `mojo --version` says so.
    Without these the build calls itself 1.3.0.dev0 at revision deadbeef."""
    return ['--//:mojo_version_label=', f'--//:modular_version_sha={revision[:8]}']


def write_if_changed(path, text):
    if not path.is_file() or path.read_text() != text:
        path.write_text(text)

platform_flags = []
if sdk is not None:
    # Copy the exact SDK BUILD definition from the pinned repository rule.
    rule = (checkout / 'bazel/internal/cc-toolchain/macos_sysroot_repository.bzl').read_text()
    marker = 'rctx.file("sysroot/BUILD.bazel", """\\\n'
    if rule.count(marker) != 2:
        p.error('pinned SDK repository rule has changed; inspect before building')
    build_text = rule.rsplit(marker, 1)[1].split('""")', 1)[0]
    sdk_hash = hashlib.sha256((sdk / 'SDKSettings.json').read_bytes()).hexdigest()[:12]
    override = ROOT / 'build/toolchain/work' / ('sdk-' + revision[:12] + '-' + sdk_hash)
    sysroot = override / 'sysroot'
    sysroot.mkdir(parents=True, exist_ok=True)
    for name in ('usr', 'System', 'SDKSettings.json', 'SDKSettings.plist'):
        link = sysroot / name
        target = sdk / name
        if link.is_symlink() and link.resolve() != target:
            p.error(f'{link} already points to another SDK; preserve it and use a separate checkout')
        if not link.is_symlink():
            if link.exists():
                p.error(f'refusing to replace existing file: {link}')
            link.symlink_to(target, target_is_directory=target.is_dir())
    write_if_changed(override / 'WORKSPACE.bazel', 'workspace(name = "local_macos_sdk")\n')
    write_if_changed(override / 'MODULE.bazel', 'module(name = "local_macos_sdk")\n')
    write_if_changed(sysroot / 'BUILD.bazel', build_text)
    platform_flags.append(f'--override_repository=sysroot-macos={override}')

command = ['./bazelw', 'build',
           '--remote_upload_local_results=false', '--bes_backend=', '--bes_results_url=',
           f'--jobs={a.jobs}', f'--local_resources=memory={a.memory_mib}',
           *version_flags(revision), *platform_flags, a.target]
command[2:2] = (['--config=public-cache'] if a.cache == 'public' else
                ['--remote_downloader=', '--remote_cache='])
output = ROOT / 'build/toolchain/results'
output.mkdir(parents=True, exist_ok=True)
log_path = output / f'{a.label}-build.log'
metadata_path = output / f'{a.label}-build.json'
if log_path.exists() or metadata_path.exists():
    p.error('result label already exists; choose a new label to preserve prior evidence')
metadata = {'source_revision': revision, 'source_status': git('status', '--short'),
            'source_diff': git('diff', '--binary'), 'host': platform.platform(),
            'sdk': str(sdk) if sdk else None,
            'sdk_settings_sha256': hashlib.sha256((sdk / 'SDKSettings.json').read_bytes()).hexdigest() if sdk else None,
            'command': command, 'cwd': str(checkout), 'started_unix': time.time()}
metadata_path.write_text(json.dumps(metadata, indent=2) + '\n')
print(f'Build log: {log_path}', flush=True)
started = time.monotonic()
with log_path.open('wb') as stream:
    result = subprocess.run(command, cwd=checkout, stdout=stream, stderr=subprocess.STDOUT, check=False)
    # Bazel supplies the matching stdlib and runtime/tool search paths. Retain
    # that launch environment rather than borrowing paths from installed Mojo.
    if result.returncode == 0 and a.target == '//Mojo:mojo':
        launcher = ROOT / 'build/toolchain/work' / f'{a.label}-mojo'
        launch_command = ['./bazelw', 'run', *command[2:-1],
                          f'--script_path={launcher}', a.target]
        metadata['launcher_command'] = launch_command
        result = subprocess.run(launch_command, cwd=checkout, stdout=stream,
                                stderr=subprocess.STDOUT, check=False)
        if result.returncode == 0:
            # The exported run target provides the stdlib but leaves the
            # package-relative runtime rpath at /lib. Bind both JIT lookup and
            # standalone program linkage to this source build explicitly.
            suffix = 'dylib' if host == 'Darwin' else 'so'
            runtime = (checkout / f'bazel-bin/Mojo/libKGENCompilerRTShared.{suffix}').resolve(strict=True)
            shared_args = f'{runtime},-Xlinker,-rpath,-Xlinker,{runtime.parent}'
            launch_text = launcher.read_text()
            header, body = launch_text.split('\n', 1)
            exports = '\n'.join([
                'export MODULAR_MOJO_MAX_COMPILERRT_PATH=' + shlex.quote(str(runtime)),
                'export MODULAR_MOJO_MAX_SHARED_LIBS=' + shlex.quote(shared_args),
            ])
            launcher.write_text(header + '\n' + exports + '\n' + body)
            metadata['runtime_library'] = str(runtime)
            with runtime.open('rb') as runtime_stream:
                metadata['runtime_sha256'] = hashlib.file_digest(runtime_stream, 'sha256').hexdigest()
            metadata['launcher'] = str(launcher)
            binary = checkout / 'bazel-bin/Mojo/tools/mojo/mojo-full'
            with binary.open('rb') as binary_stream:
                metadata['compiler_sha256'] = hashlib.file_digest(binary_stream, 'sha256').hexdigest()
metadata.update(exit_code=result.returncode, elapsed_seconds=round(time.monotonic() - started, 3))
metadata_path.write_text(json.dumps(metadata, indent=2) + '\n')
print(f'Build exited {result.returncode} after {metadata["elapsed_seconds"]}s', flush=True)
sys.exit(result.returncode if result.returncode >= 0 else 128 - result.returncode)
