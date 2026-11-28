#!/usr/bin/env python3
"""Check public float formatting against independent decimal references.

Float64 text must match CPython repr. For Float32, CPython's correctly rounded
formatting supplies the nearest decimal at each precision (1..9 digits).
Adjacent decimal candidates cover the asymmetric interval at powers of two;
the first precision with a round trip uses Mojo's documented notation.
Neither reference imports the formatter under test or the API workaround.
"""
from __future__ import annotations

import argparse
from decimal import Decimal
import gzip
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import struct
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "toolchain/checks"))
from candidate_config import candidate_manifest
from sanitizer_runtime import configure, link_flags


def sha(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def f32_text(value):
    if not value:
        return "-0.0" if math.copysign(1, value) < 0 else "0.0"
    bits = struct.pack("!f", value)
    adjusted = Decimal.from_float(value).adjusted()
    number = None
    for digits in range(1, 10):
        nearest = Decimal(format(value, f".{digits}g"))
        step = Decimal(1).scaleb(adjusted - digits + 1)
        for candidate in (nearest, nearest - step, nearest + step):
            try:
                if struct.pack("!f", float(candidate)) == bits:
                    number = candidate
                    break
            except OverflowError:
                pass
        if number is not None:
            break
    assert number is not None, "no Float32 decimal round trip"
    number = number.normalize()
    sign, coefficient, exponent = number.as_tuple()
    significant = "".join(map(str, coefficient))
    adjusted = len(significant) + exponent - 1
    if -4 <= adjusted < 16:
        text = format(number, "f")
        return text if "." in text else text + ".0"
    text = significant[0]
    if len(significant) > 1:
        text += "." + significant[1:]
    return ("-" if sign else "") + text + f"e{adjusted:+03d}"


def check_output(path):
    count = {"float64": 0, "float32": 0}
    failures = []
    bad_count = 0
    for line in path.open():
        width, bits, text = line.split()
        width, bits = int(width), int(bits)
        packed = bits.to_bytes(width // 8, "big")
        value = struct.unpack("!d" if width == 64 else "!f", packed)[0]
        expected = repr(value) if width == 64 or not math.isfinite(value) else f32_text(value)
        roundtrip = True
        if math.isfinite(value):
            try:
                roundtrip = struct.pack("!d" if width == 64 else "!f", float(text)) == packed
            except (ValueError, OverflowError):
                roundtrip = False
        count["float" + str(width)] += 1
        if text != expected or not roundtrip:
            bad_count += 1
            if len(failures) < 30:
                failures.append(dict(width=width, bits=bits, actual=text,
                                     expected=expected, roundtrip=roundtrip))
    assert all(count.values()), "empty formatter output"
    return dict(cases=count, differences=bad_count, examples=failures)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("label")
    p.add_argument("manifest", nargs="?", type=Path)
    p.add_argument("--iterations", type=int, default=10000)
    p.add_argument("--seed", type=int, default=49)
    p.add_argument("--lanes", nargs="+", choices=["O0", "O3", "ASAN"], default=["O0", "O3", "ASAN"])
    p.add_argument("--oracle", type=Path, help="diagnostic existing binary; no compilation")
    p.add_argument("--upstream-tests", action="store_true", help="also run the pinned stdlib suite")
    a = p.parse_args()
    if not a.label or any(c not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_" for c in a.label):
        p.error("use a fresh simple result label")
    if a.iterations < 1 or a.seed < 0 or a.seed >= 2**63:
        p.error("positive iterations and a nonnegative signed-64-bit seed required")
    out = ROOT / "build/toolchain/results" / a.label
    out.mkdir(parents=True, exist_ok=False)
    manifest = (a.manifest or candidate_manifest(ROOT)).resolve()
    source = ROOT / "toolchain/probes/float-format.mojo"
    env = dict(os.environ, MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest))
    record = dict(host=platform.platform(), python=sys.version, iterations=a.iterations,
                  seed=a.seed, manifest=json.loads(manifest.read_text()),
                  inputs={str(source.relative_to(ROOT)): sha(source),
                          "toolchain/checks/float-format-regressions.py": sha(__file__)},
                  manifest_sha256=sha(manifest), lanes=[], passed=False)
    def save():
        (out / "status.json").write_text(json.dumps(record, indent=2) + "\n")
    upstream = Path(record["manifest"]["source_checkout"]) / "Mojo/stdlib/test/builtin/test_format_float.mojo"
    if a.upstream_tests:
        record["inputs"][str(upstream)] = sha(upstream)
    if a.oracle:
        record["diagnostic_oracle"] = str(a.oracle.resolve())
        record["note"] = "Existing binary supplied for diagnosis; manifest is the selected baseline, not a claim about how that binary was built."
    save()
    for lane in (["existing"] if a.oracle else a.lanes):
        started = time.monotonic()
        binary = a.oracle.resolve() if a.oracle else out / lane
        run_env = env.copy()
        if not a.oracle:
            flags = ["-O", "0" if lane == "O0" else "3", "--num-threads", "2", "--Werror"]
            if lane == "ASAN":
                runtime = configure(ROOT, run_env)
                flags += ["-g1", "--sanitize", "address", *link_flags(runtime)]
                record["asan_runtime"] = dict(path=str(runtime), sha256=sha(runtime))
            if a.upstream_tests:
                upstream_binary = out / (lane + "-upstream")
                with (out / (lane + "-upstream.log")).open("wb") as log:
                    subprocess.run([sys.executable, "toolchain/checks/candidate-mojo.py", "build", *flags,
                                    str(upstream), "-o", str(upstream_binary)], cwd=ROOT,
                                   env=run_env, stdout=log, stderr=subprocess.STDOUT,
                                   check=True, timeout=180)
                    subprocess.run([str(upstream_binary)], cwd=ROOT, env=run_env,
                                   stdout=log, stderr=subprocess.STDOUT, check=True, timeout=180)
            command = [sys.executable, "toolchain/checks/candidate-mojo.py", "build", *flags,
                       str(source), "-o", str(binary)]
            with (out / (lane + ".compile.log")).open("wb") as log:
                subprocess.run(command, cwd=ROOT, env=run_env, stdout=log,
                               stderr=subprocess.STDOUT, check=True, timeout=180)
        raw = out / (lane + ".txt")
        with raw.open("wb") as output, (out / (lane + ".stderr.log")).open("wb") as err:
            subprocess.run([str(binary), str(a.iterations), str(a.seed)],
                           cwd=ROOT, env=run_env, stdout=output, stderr=err,
                           check=True, timeout=180)
        result = check_output(raw)
        assert result["cases"] == {"float64": 12288 + 2 * a.iterations,
                                   "float32": 1536 + a.iterations}, "truncated sample output"
        result.update(lane=lane, binary_sha256=sha(binary), seconds=time.monotonic()-started)
        with raw.open("rb") as src, gzip.open(str(raw) + ".gz", "wb") as dst:
            import shutil
            shutil.copyfileobj(src, dst)
        raw.unlink()
        record["lanes"].append(result)
        save()
        print(lane, result["cases"], "differences", result["differences"], flush=True)
        if result["differences"]:
            print(json.dumps(result["examples"], indent=2))
            return 1
    record["inputs_unchanged"] = all(sha(ROOT / name) == digest for name, digest in record["inputs"].items())
    record["passed"] = record["inputs_unchanged"] and sha(manifest) == record["manifest_sha256"]
    save()
    return 0 if record["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
