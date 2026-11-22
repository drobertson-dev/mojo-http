#!/usr/bin/env python3
"""Use a packed toolchain on machines that have nothing of ours.

    python3 toolchain/checks/archive-containers.py [ARCHIVE] [--image IMAGE ...]

Each image is a distribution's stock container, with a C compiler and xz
installed from its own packages and nothing else: no pixi, no Modular
package, another user, another path. In it the archive is unpacked with
tar, its files are checked with sha256sum, and the compiler builds and runs
a plain program, the probes that tell this compiler from the released one,
a unit test of this project, and compiles this project's servers. The
oldest distributions the manifest's `requires` allows are in the default
list; `--below IMAGE` names one just older than that (by default Rocky
Linux 9: glibc 2.34), where the compiler must refuse to start, its loader
saying which library is too old.

Needs docker and the network (the images and their packages). Results go
to build/toolchain/results/<archive name>-containers/.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
DIST = ROOT / "build/toolchain/dist"
IMAGES = ["ubuntu:22.04", "ubuntu:24.04", "debian:12", "fedora:latest"]
BELOW = ["rockylinux:9"]

INSIDE = r"""set -eu
if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq >/dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends gcc libc6-dev xz-utils >/dev/null 2>&1
else
    dnf install -y -q gcc xz tar util-linux shadow-utils >/dev/null 2>&1
fi
. /etc/os-release
echo "== $PRETTY_NAME, glibc $(ldd --version | head -1 | sed 's/.* //'), $(cc --version | head -1)"
mkdir -p "/opt/a place"
cd "/opt/a place"
tar -xJf /in/archive.tar.xz
cd "/opt/a place"/*
sha256sum -c --quiet share/mojo-http-toolchain/SHA256SUMS
echo "files: as listed"
mojo="$PWD/bin/mojo"
useradd -m someone 2>/dev/null || adduser --disabled-password --gecos "" someone >/dev/null
cat > /tmp/use.sh <<EOF
set -eu
mkdir -p /tmp/work
cd /tmp/work
"$mojo" --version
if [ "\${1:-}" = below ]; then exit 0; fi
printf 'def main():\n    print("ok")\n' > plain.mojo
# (One command a line: under `set -e` a failure in `a && b` or on the left
# of a pipe goes unseen.)
"$mojo" build plain.mojo -o plain
./plain > plain.out
echo "plain: \$(cat plain.out)"
"$mojo" run plain.mojo > run.out
echo "mojo run: \$(cat run.out)"
for probe in known-exits loop-exit loop-bounds; do
    "$mojo" build --Werror /repo/toolchain/probes/\$probe.mojo -o \$probe
    ./\$probe > \$probe.out
    cut -c1-60 \$probe.out
done
"$mojo" build -I /repo/toolchain/patched -I /repo /repo/tests/http/test_parser.mojo -o test_parser
./test_parser > test_parser.out
grep Summary test_parser.out
for server in examples/hello_server.mojo examples/app_server.mojo tests/ws/ws_server.mojo; do
    "$mojo" build --emit object -I /repo/toolchain/patched -I /repo /repo/\$server -o server.o
    echo "compiled \$server"
done
echo DONE
EOF
su someone -c "sh /tmp/use.sh ${1:-}"
"""


def sha(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("archive", nargs="?", type=Path)
    p.add_argument("--image", action="append", help="instead of the default list")
    p.add_argument("--below", action="append", help="images too old for it, instead of the default")
    args = p.parse_args()
    if shutil.which("docker") is None:
        p.error("docker is needed")
    archive = args.archive
    if archive is None:
        found = sorted(DIST.glob("*.tar.xz"), key=lambda path: path.stat().st_mtime)
        if not found:
            p.error("no archive in build/toolchain/dist: pixi run toolchain-pack")
        archive = found[-1]
    archive = archive.resolve(strict=True)
    out = ROOT / "build/toolchain/results" / (archive.name.removesuffix(".tar.xz") + "-containers")
    out.mkdir(parents=True, exist_ok=True)
    (out / "inside.sh").write_text(INSIDE)
    record = dict(archive=archive.name, sha256=sha(archive), images=[], passed=False)
    ok = True
    for image, below in [*((i, False) for i in args.image or IMAGES),
                         *((i, True) for i in (args.below if args.below is not None else BELOW))]:
        command = ["docker", "run", "--rm", "--network", "bridge",
                   "-v", f"{archive}:/in/archive.tar.xz:ro", "-v", f"{ROOT}:/repo:ro",
                   "-v", f"{out / 'inside.sh'}:/in/inside.sh:ro", image, "sh", "/in/inside.sh",
                   *(["below"] if below else [])]
        result = subprocess.run(command, capture_output=True, text=True, timeout=3600)
        text = result.stdout + result.stderr
        log = out / (image.replace(":", "-").replace("/", "_") + ".log")
        log.write_text(text)
        if below:
            passed = result.returncode != 0 and ("GLIBC_" in text or "GLIBCXX_" in text) and "DONE" not in text
        else:
            passed = (result.returncode == 0 and "DONE" in text and "BROKEN" not in text
                      and all(text.count(word) >= 1 for word in
                              ("files: as listed", "plain: ok", "mojo run: ok", "PASS known exits",
                               "PASS loop exits", "PASS loop bounds", "compiled tests/ws/ws_server.mojo"))
                      and re.search(r"Summary .* [1-9]\d* passed , 0 failed", text) is not None)
        ok &= passed
        first = next((line for line in text.splitlines() if line.startswith("== ")), "")
        record["images"].append(dict(image=image, too_old=below, passed=passed, system=first[3:], log=log.name))
        print(("PASS" if passed else "FAIL"), image,
              "(too old: the compiler refuses to start)" if below and passed else first[3:], flush=True)
    record["passed"] = ok
    (out / "status.json").write_text(json.dumps(record, indent=2) + "\n")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
