#!/usr/bin/env python3
"""Print selected toolchain identity; candidate-mojo verifies its actual bytes."""
import hashlib
import json
from pathlib import Path

from candidate_config import candidate_manifest

root = Path(__file__).resolve().parents[2]
manifest = candidate_manifest(root)
print(
    json.dumps(
        {
            "lane": "selected",
            "manifest": str(manifest.relative_to(root)),
            "manifest_sha256": hashlib.sha256(
                manifest.read_bytes()
            ).hexdigest(),
            "selected": json.loads(manifest.read_text()),
        },
        indent=2,
    )
)
