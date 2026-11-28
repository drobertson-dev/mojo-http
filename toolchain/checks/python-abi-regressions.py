#!/usr/bin/env python3
"""Run one bindings binary against regular and free-threaded CPython.

Pass installed interpreters with --python. No interpreters are downloaded and
no installed toolchain is edited. Each executable runs in a fresh process;
free-threaded builds run with PYTHON_GIL=0 and 1, regardless of their default.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "toolchain/checks"))
from candidate_config import candidate_manifest
from sanitizer_runtime import configure, link_flags


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("label")
    parser.add_argument("--compiler", type=Path)
    parser.add_argument("--python", type=Path, action="append", required=True)
    parser.add_argument("--normal-only", action="store_true")
    parser.add_argument("--leak-check", action="store_true",
                        help="also run process-exit LeakSanitizer (embedding retains interpreter/type metadata)")
    parser.add_argument("--levels", nargs="+", choices=["0", "1", "2", "3"], default=["0", "3"])
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9_-]+", args.label):
        parser.error("label must contain only letters, numbers, hyphens and underscores")
    out = ROOT / "build/toolchain/results" / args.label
    work = ROOT / "build/toolchain/work" / args.label
    out.mkdir(parents=True, exist_ok=False)
    work.mkdir(parents=True, exist_ok=False)
    source = ROOT / "toolchain/probes/python_abi.mojo"
    extension_source = ROOT / "toolchain/probes/python_abi_extension.mojo"
    (out / source.name).write_bytes(source.read_bytes())
    (out / extension_source.name).write_bytes(extension_source.read_bytes())
    compiler = ([str(args.compiler.resolve(strict=True))] if args.compiler else
                [sys.executable, str(ROOT / "toolchain/checks/candidate-mojo.py")])
    env = os.environ.copy()
    # The source launcher supplies its own matched runtime/stdlib paths.
    env = {k: v for k, v in env.items() if not k.startswith("MODULAR_MOJO_MAX_")}
    runtime = None
    if not args.normal_only:
        runtime = configure(ROOT, env)
    # CPython and Mojo's binding registry intentionally remain alive until
    # process exit. Even an import-only probe with the previous compiler has
    # LSan reports. Check memory access here and count payload destructions;
    # keep the separate exit-leak diagnostic available without suppressions.
    env["ASAN_OPTIONS"] = ("detect_stack_use_after_return=1:abort_on_error=1:detect_leaks="
                           + ("1" if args.leak_check else "0"))
    env["PYTHONMALLOC"] = "debug"
    record = {
        "scope": "Python bindings ABI and single-threaded lifetime checks; no shared-value concurrency claim",
        "started_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "host": platform.platform(), "compiler": compiler,
        "source_sha256": sha(source), "harness_sha256": sha(__file__),
        "extension_source_sha256": sha(extension_source),
        "asan_runtime_sha256": sha(runtime) if runtime else None,
        "asan_options": env["ASAN_OPTIONS"],
        "leak_check": args.leak_check,
        "pythonmalloc": env["PYTHONMALLOC"], "interpreters": [], "cases": [],
    }
    if not args.compiler:
        manifest = candidate_manifest(ROOT)
        record["manifest"] = str(manifest)
        record["manifest_sha256"] = sha(manifest)

    def save():
        (out / "status.json").write_text(json.dumps(record, indent=2) + "\n")

    def run(command, label, run_env):
        start = time.monotonic()
        log = out / (label + ".log")
        with log.open("w") as stream:
            try:
                result = subprocess.run(command, cwd=ROOT, env=run_env, stdout=stream,
                                        stderr=subprocess.STDOUT, timeout=180)
                code = result.returncode
            except subprocess.TimeoutExpired:
                code = 124
        return {"command": command, "exit": code, "log": log.name,
                "seconds": round(time.monotonic() - start, 3), "log_sha256": sha(log)}

    for executable in args.python:
        executable = executable.resolve(strict=True)
        data = json.loads(subprocess.check_output([str(executable), "-c", """
import json, pathlib, sys, sysconfig
p = pathlib.Path(sys.base_prefix)
lib = pathlib.Path(sysconfig.get_config_var('LIBDIR'))
name = pathlib.Path(sysconfig.get_config_var('LDLIBRARY'))
# Relocated interpreters can retain a build-time LIBDIR in sysconfig. Prefer
# the library next to the executable's actual prefix over that old path.
names = [p / 'Python', p / 'lib' / name.name, lib / name]
names += [p / 'lib' / ('libpython' + sysconfig.get_config_var('VERSION') + (sysconfig.get_config_var('ABIFLAGS') or '') + '.dylib')]
library = next((n.resolve() for n in names if n.is_file()), None)
if library is None: raise RuntimeError('Cannot locate this interpreter shared library')
print(json.dumps(dict(version=sys.version, executable=sys.executable,
    library=str(library), free_threaded=bool(sysconfig.get_config_var('Py_GIL_DISABLED')),
    header_size=object.__basicsize__, include=sysconfig.get_path('include'))))
"""], text=True))
        data["library_sha256"] = sha(data["library"])
        record["interpreters"].append(data)
    if not any(p["free_threaded"] for p in record["interpreters"]):
        parser.error("at least one free-threaded interpreter is required")
    if not any(not p["free_threaded"] for p in record["interpreters"]):
        parser.error("at least one regular interpreter is required")
    save()
    for level in args.levels:
        for lane in (["normal"] if args.normal_only else ["normal", "asan"]):
            name = "o" + level + "-" + lane
            binary = work / name
            command = [*compiler, "build", "--num-threads", "2", "-O" + level,
                       str(source), "-o", str(binary)]
            if lane == "asan":
                command += ["-g1", "--sanitize", "address", *link_flags(runtime)]
            row = {"name": name, "build": run(command, name + "-build", env), "runs": []}
            if row["build"]["exit"] == 0:
                row["binary_sha256"] = sha(binary)
                for index, py in enumerate(record["interpreters"]):
                    for gil in (["0", "1"] if py["free_threaded"] else ["1"]):
                        run_env = env | {"MOJO_PYTHON_LIBRARY": py["library"], "PYTHON_GIL": gil}
                        result = run([str(binary)], name + "-python" + str(index) + "-gil" + gil, run_env)
                        result.update(interpreter=index, python_gil=gil)
                        text = (out / result["log"]).read_text()
                        expected = (f"PASS Python ABI free_threaded {py['free_threaded']} "
                                    f"gil_enabled {gil == '1'} header {py['header_size']} destructions 2002")
                        result["passed"] = result["exit"] == 0 and expected in text
                        row["runs"].append(result)
            row["passed"] = row["build"]["exit"] == 0 and all(r["passed"] for r in row["runs"])
            record["cases"].append(row)
            save()
            print(name, "PASS" if row["passed"] else "FAIL", flush=True)
            if row["build"]["exit"] != 0:
                print((out / row["build"]["log"]).read_text()[-6000:], flush=True)
                break
    extension = work / "_mojo_python_abi_extension.so"
    command = [*compiler, "build", "--num-threads", "2", "-O3", "--emit", "shared-lib",
               "-I", str(source.parent), str(extension_source), "-o", str(extension)]
    row = {"name": "extension-import", "build": run(command, "extension-build", env), "runs": []}
    if row["build"]["exit"] == 0:
        row["binary_sha256"] = sha(extension)
        for index, py in enumerate(record["interpreters"]):
            for gil in (["auto", "0", "1"] if py["free_threaded"] else ["auto"]):
                run_env = env | {"MOJO_PYTHON_LIBRARY": py["library"], "PYTHONPATH": str(work)}
                run_env.pop("PYTHON_GIL", None)
                if gil != "auto":
                    run_env["PYTHON_GIL"] = gil
                command = [py["executable"], "-c", """
import gc, sys, warnings
with warnings.catch_warnings(record=True) as caught:
    warnings.simplefilter('always')
    import _mojo_python_abi_extension as m
assert m.increment(41) == 42
for _ in range(2000):
    p = m.Payload()
    assert p.read_value() == 41
    p.__init__()
del p
gc.collect()
gil = getattr(sys, '_is_gil_enabled', lambda: True)()
assert gil == (sys.argv[1] != '0'), (gil, sys.argv)
print('PASS extension import gil_enabled', gil)
""", gil]
                result = run(command, f"extension-python{index}-gil{gil}", run_env)
                result.update(interpreter=index, python_gil=gil)
                text = (out / result["log"]).read_text()
                result["passed"] = result["exit"] == 0 and "PASS extension import" in text
                row["runs"].append(result)
    row["passed"] = row["build"]["exit"] == 0 and all(r["passed"] for r in row["runs"])
    record["cases"].append(row)
    print(row["name"], "PASS" if row["passed"] else "FAIL", flush=True)
    record["all_passed"] = all(row["passed"] for row in record["cases"])
    record["finished_utc"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
    assert sha(source) == record["source_sha256"]
    assert sha(extension_source) == record["extension_source_sha256"]
    save()
    return 0 if record["all_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
