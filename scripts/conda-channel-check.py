#!/usr/bin/env python3
"""Check that a conda channel on disk describes the packages in it.

    python3 scripts/conda-channel-check.py build/conda/linux-64

rattler-build keeps the index entry of a package it finds again under the
same file name, so after a rebuild of one version the channel can describe
a file that is no longer there (another SHA-256, other dependencies). The
packaging scripts remove the earlier build first; this is the check that
the index and the files agree afterwards.
"""
import hashlib
import json
from pathlib import Path
import sys

channel = Path(sys.argv[1])
index = json.loads((channel / "repodata.json").read_text()).get("packages.conda", {})
files = sorted(path.name for path in channel.glob("*.conda"))
if sorted(index) != files:
    sys.exit(f"FAIL the channel's index lists {sorted(index)}, the directory holds {files}")
for name in files:
    if index[name]["sha256"] != hashlib.sha256((channel / name).read_bytes()).hexdigest():
        sys.exit(f"FAIL the channel's index does not describe {name} as it is")
print(f"ok   the channel {channel} describes its {len(files)} packages as they are")
