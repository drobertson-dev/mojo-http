#!/usr/bin/env python3
"""The launcher (python/mojo_http_asgi): the application, served through it
from a venv, must see that venv's interpreter, as it would under uvicorn.

    python3 tests/asgi/launch_check.py http://127.0.0.1:8000 VENV/bin/python

Asks tests/asgi/asgi_app.py's /interpreter, and compares it with what
VENV/bin/python reports of itself. Standard library only.
"""

import json
import os
import subprocess
import sys
import urllib.request

failures = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else "  " + detail))
    if not cond:
        failures.append(name)


def main():
    base, python = sys.argv[1], sys.argv[2]
    with urllib.request.urlopen(base + "/interpreter", timeout=10) as r:
        seen = json.load(r)
    want = json.loads(subprocess.check_output([python, "-c", (
        "import json, sys; print(json.dumps({'executable': sys.executable, 'prefix': sys.prefix, "
        "'base_prefix': sys.base_prefix, 'path': sys.path[1:]}))"
    )]))
    # The console script may run as bin/python3.14 where this asks bin/python.
    same = (os.path.dirname(seen["executable"]) == os.path.dirname(want["executable"])
            and os.path.realpath(seen["executable"]) == os.path.realpath(want["executable"]))
    check("sys.executable is the venv's python", same, f"{seen['executable']} != {want['executable']}")
    check("sys.prefix is the venv", seen["prefix"] == want["prefix"], f"{seen['prefix']} != {want['prefix']}")
    check("sys.base_prefix is its base", seen["base_prefix"] == want["base_prefix"],
          f"{seen['base_prefix']} != {want['base_prefix']}")
    missing = [p for p in want["path"] if p not in seen["path"]]
    check("sys.path has the venv's entries", not missing, f"missing {missing}")
    check("its .pth files ran (an editable install's import hook)", seen["launcher_importable"])
    left = {k: v for k, v in seen["environ"].items() if k != "PYTHON_GIL" and v is not None}
    check("the launcher's variables are gone from the environment", not left, f"{left}")
    if failures:
        print(f"{len(failures)} failed")
        return 1
    print("all passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
