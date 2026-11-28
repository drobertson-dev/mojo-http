"""Locate this host's selected compiler without mixing platform artifacts."""
import os
from pathlib import Path
import platform
import sys


def candidate_manifest(root: Path) -> Path:
    override = os.environ.get('MOJO_HTTP_TOOLCHAIN_MANIFEST')
    if override:
        return root / override
    supported = ((sys.platform == 'darwin' and platform.machine() == 'arm64') or
                 (sys.platform.startswith('linux') and platform.machine() in ('aarch64', 'x86_64')))
    if not supported:
        raise RuntimeError('Supported compiler hosts are Apple Silicon macOS and Linux ARM64/x86-64')
    return root / 'build/toolchain/selected.json'
