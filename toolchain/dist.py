#!/usr/bin/env python3
"""The validated toolchain as an archive that installs by unpacking.

    pixi run toolchain-pack [--pin]         build/toolchain/dist/<name>.tar.xz
    pixi run toolchain-install [ARCHIVE]    build/toolchain/installed/<name>/
    python3 toolchain/dist.py fetch         the pinned archive, from its release
    python3 toolchain/dist.py check DIR     an unpacked toolchain's files
    python3 toolchain/dist.py installed     where the pinned one is unpacked

`pack` takes the compiler, runtime libraries and standard library that
`pixi run toolchain-setup` built, validated and selected, and lays them out
so that they work from wherever the directory is put: `bin/mojo` finds the
rest from its own location. Nothing is rebuilt. The four binaries lose
their debug sections (and the static symbols that describe them), and are
then compared with the validated files: every segment the system loads and
every section a linker reads must be the same, byte for byte.

`install` checks an archive against the SHA-256 this checkout pins for it
(toolchain/dist.lock.json), unpacks it, checks every file against the list
inside it and builds and runs three programs with it. Where the pinned
archive is not on disk it is fetched first: the pin names the release of
this repository that holds it and the address of the file there. It is
downloaded over HTTPS, which needs nothing once the repository is public;
where that is refused (a private repository) `gh` downloads it with the
user's own access. MOJO_HTTP_TOOLCHAIN_URL names another place to look
first (a mirror: the directory that holds the archive, as a URL). What is
downloaded is held to the pinned hash like any other archive.

toolchain/README.md has the layout and what each check shows.
"""
from __future__ import annotations

import argparse
import datetime
import fcntl
import hashlib
import io
import json
import lzma
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
RECIPE = ROOT / "toolchain/toolchain.lock.json"
PIN = ROOT / "toolchain/dist.lock.json"
BUILD = ROOT / "build/toolchain"
DIST = BUILD / "dist"
INSTALLED = BUILD / "installed"
SHARE = "share/mojo-http-toolchain"
RELEASES = "https://github.com/drobertson-dev/mojo-http/releases/download"
"""Where this repository's releases serve their files: RELEASES/<tag>/<file>."""

LAUNCHER = r"""#!/bin/sh
# Mojo with mojo-http's patches (share/mojo-http-toolchain/README.md).
#
# The settings below tell the compiler where its runtime libraries and its
# standard library are, and they are worked out from where this file is: the
# directory works wherever it is unpacked, moved or mounted, and through a
# symbolic link to this file.
unset CDPATH  # (with it set, `cd` prints where it went, into the `$(...)` below)
self=$0
case $self in
    */*) ;;
    *)  # `sh mojo`: the shell found this file here, or along PATH.
        if [ -f "./$self" ]; then self=./$self; else self=$(command -v "$self") || exit 1; fi ;;
esac
while [ -L "$self" ]; do
    dir=$(cd -P -- "$(dirname -- "$self")" && pwd)
    self=$(readlink -- "$self")
    case $self in /*) ;; *) self=$dir/$self ;; esac
done
root=$(cd -P -- "$(dirname -- "$self")/.." && pwd) || exit 1
case $root in *[,:]*)
    # The compiler reads lists of paths separated by commas, and the loader
    # of a program it builds reads the run path as a list separated by colons.
    echo "mojo: this toolchain cannot work from a path with a comma or a colon in it: $root" >&2
    exit 1 ;;
esac
# The settings of another Mojo installation must not reach this compiler:
# an activated conda or pixi environment sets MODULAR_HOME to its own.
for name in $(env | LC_ALL=C sed -n 's/^\(MODULAR_MOJO_MAX_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(MODULAR_MAX_[A-Za-z0-9_]*\)=.*/\1/p'); do
    unset "$name"
done
unset MODULAR_DERIVED_PATH
export MODULAR_HOME="$root/share/max"
export MODULAR_MOJO_MAX_PACKAGE_ROOT="$root"
export MODULAR_MOJO_MAX_IMPORT_PATH="$root/lib/mojo"
export MODULAR_MOJO_MAX_SHARED_LIBS="-Xlinker,-rpath,-Xlinker,$root/lib"
# This is not Modular's build: it reports nothing to them.
export MODULAR_TELEMETRY_ENABLED=0
export MODULAR_CRASH_REPORTING_ENABLED=0
# What the compiler caches goes with the user's other caches, never in here:
# nothing writes to this directory, so its files can be checked against
# their list at any time (MODULAR_CACHE_DIR, if set, is kept).
if [ -z "${MODULAR_CACHE_DIR:-}" ]; then
    if [ -n "${XDG_CACHE_HOME:-}" ]; then
        export MODULAR_CACHE_DIR="$XDG_CACHE_HOME/mojo-http-toolchain"
    elif [ -n "${HOME:-}" ]; then
        export MODULAR_CACHE_DIR="$HOME/.cache/mojo-http-toolchain"
    else
        echo "mojo: the compiler needs a place for its cache: set HOME, XDG_CACHE_HOME or MODULAR_CACHE_DIR" >&2
        exit 1
    fi
fi
exec "$root/libexec/mojo-full" "$@"
"""

CONFIG = """# Mojo with mojo-http's patches. bin/mojo sets every path from where the
# toolchain is; this file is here so that no other installation's
# modular.cfg is read in its place.
"""

README = """# Mojo {version} with mojo-http's patches ({platform})

This is the Mojo compiler, its runtime libraries and its standard library,
built from Modular's source at `{tag}` (revision `{revision}`) with the
{patches} patches in `patches/` applied. `toolchain.lock.json` pins each
patch by its SHA-256, and `manifest.json` says which validated build these
files are.

**It is not a release of Modular Inc. and they do not support it.** Report
a problem with it to the mojo-http project, not to them.

## Using it

Unpack it anywhere and run `bin/mojo` (or put `bin/` on `PATH`):

    tar -xJf {name}.tar.xz
    {name}/bin/mojo build hello.mojo && ./hello

Nothing is installed outside the directory, and it can be moved. To check
its files:

    cd {name} && sha256sum -c {share}/SHA256SUMS

## What it needs

- {requires_text}
- a C compiler driver named `cc` on `PATH` (gcc or clang): `mojo build`
  links with it, as Modular's releases do.

A program built with it loads `libKGENCompilerRTShared.so`, which loads
`libAsyncRTRuntimeGlobals.so`, `libMSupportGlobals.so` and
`libLLVMSupport.so` from beside itself, and finds it through a run path
that names this directory's `lib/`. To run the program on another machine,
take the four libraries with it, in one directory, and say where they are
(`LD_LIBRARY_PATH`, or a run path of your own: `-Xlinker -rpath -Xlinker
DIR`). The other libraries of `lib/` are the compiler's own.

## What is in it

    bin/mojo            the launcher (a shell script: it sets the paths)
    libexec/mojo-full   the compiler
    lib/                the runtime libraries, the compiler's libraries (LLVM,
                        MLIR) and `mojo/std.mojoc`
    share/licenses/     Modular's license and third-party notices
    {share}/   this file, the manifest, the patches

`mojo run`, `build`, `precompile`, `doc` and `demangle` work. Not in it:
the debugger, the REPL, the language server and the formatter of Modular's
releases (`mojo debug`, `mojo repl` and `mojo format` need them), and their
Python packages. {debug_text}

It reports nothing to Modular (telemetry and crash reporting are off). It
writes nothing in this directory: its cache is in
`$XDG_CACHE_HOME/mojo-http-toolchain` (by default
`~/.cache/mojo-http-toolchain`; `MODULAR_CACHE_DIR` names another place),
and with none of those and no home directory it says so and stops. It does
not work from a path with a comma or a colon in it.
"""

NOTICE = """Mojo {version}, modified.

This is a build of Modular's source ({url}, tag {tag},
revision {revision}), which is licensed under the Apache License v2.0 with
LLVM Exceptions (LICENSE, beside this file; Third-Party-Notices lists the
software of others in it).

It was changed: the {patches} patches in ../../mojo-http-toolchain/patches/
were applied before it was built. They come from the mojo-http project and
are under the same license. This is not a release of Modular Inc.
"""

# The archive's binaries, and where the build has each. The compiler is linked
# against LLVM, MLIR and its own pieces as shared libraries, which it finds
# in `lib/` (its run path names `../lib` from where it is); a program it
# builds loads the runtime library, which loads the three it needs from
# beside itself.
LLVM = "external/+llvm_configure+llvm-project/"
WANTED = {"libexec/mojo-full": "Mojo/tools/mojo/mojo-full",
          "lib/libKGENCompilerRTShared.so": "Mojo/libKGENCompilerRTShared.so",
          "lib/libMSupportGlobals.so": "Support/libMSupportGlobals.so",
          "lib/libAsyncRTRuntimeGlobals.so": "AsyncRT/libAsyncRTRuntimeGlobals.so",
          "lib/libLLVMSupport.so": "bazel/internal/libLLVMSupport.so",
          "lib/libLLVM.so": LLVM + "llvm/libLLVM.so",
          "lib/libMLIR.so": "bazel/internal/libMLIR.so",
          "lib/libclangBasic.so": LLVM + "clang/libclangBasic.so",
          "lib/libKGENPassCLOptions.so": "Mojo/libKGENPassCLOptions.so",
          "lib/libMDriverCompilation.so": "MLRT/libMDriverCompilation.so"}
# The libraries a program built with the compiler loads; the rest of `lib/`
# is the compiler's own.
RUNTIME = ("lib/libKGENCompilerRTShared.so", "lib/libMSupportGlobals.so",
           "lib/libAsyncRTRuntimeGlobals.so", "lib/libLLVMSupport.so")

PLAIN = 'def main():\n    print("ok")\n'
ASYNC = '__async def _f() -> Int:\n    return 1\n\n\ndef main():\n    _ = _f\n    print("ok")\n'


class Stop(Exception):
    pass


class Nothing(Stop):
    """There is nothing to look at (as against something that was refused)."""


def sha(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def host_platform() -> str:
    host = (platform.system(), platform.machine())
    if host == ("Linux", "x86_64"):
        return "linux-64"
    if host == ("Linux", "aarch64"):
        return "linux-aarch64"
    raise Stop("Archives are made and installed on Linux x86-64 and ARM64 for now "
               "(macOS keeps its libraries another way: not done yet).")


# ----------------------------------------------------------------- ELF files


def segments(data: bytes, name: str) -> list[tuple]:
    """The program headers of a 64-bit little-endian ELF file."""
    if len(data) < 0x40 or data[:6] != b"\x7fELF\x02\x01":
        raise Stop(f"{name}: not a 64-bit little-endian ELF file")
    phoff, = struct.unpack_from("<Q", data, 0x20)
    phentsize, phnum = struct.unpack_from("<HH", data, 0x36)
    if phentsize != 56 or phnum == 0 or phoff + phnum * 56 > len(data):
        raise Stop(f"{name}: its program header table is not whole")
    return [struct.unpack_from("<IIQQQQQQ", data, phoff + i * 56) for i in range(phnum)]


def sections(data: bytes, name: str) -> list[dict]:
    """The section headers, with the sections they point at given by name
    (removing sections renumbers them)."""
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
    if shentsize != 64 or shnum == 0 or shstrndx >= shnum or shoff + shnum * 64 > len(data):
        raise Stop(f"{name}: its section table is not one this check reads")
    raw = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * 64) for i in range(shnum)]
    strings = raw[shstrndx][4]

    def text(at: int) -> str:
        return data[strings + at:data.index(b"\0", strings + at)].decode()

    names = [text(r[0]) for r in raw]
    result = []
    for i, (_, kind, flags, addr, offset, size, link, info, align, entsize) in enumerate(raw):
        if link >= shnum or (flags & 0x40 and info >= shnum):
            raise Stop(f"{name}: a section points outside the section table")
        result.append(dict(name=names[i], header=shoff + i * 64, type=kind, flags=flags, addr=addr,
                           offset=offset, size=size, link=names[link] if link else "",
                           info=names[info] if flags & 0x40 else info, align=align, entsize=entsize))
    return result


def same_in_use(original: Path, changed: Path) -> dict:
    """Check that `changed` is `original` to everything that uses it.

    To the system that loads it: the same program headers, the same entry
    point, and the same bytes in every segment the file gives (all of them,
    not only PT_LOAD). The one place left out is the ELF header's own record
    of the section table (its offset, count and name index), which removing
    sections moves and which nothing reads at run time.

    To a linker (`cc` reads a library's sections when a program is linked
    against it): every allocated section is there under the same name, with
    the same type, flags, address, offset, size, alignment and contents, and
    points at the same sections. Two differences are let through: `strip`
    writes the entry size of an init or fini array as 8 where the linker
    left 0, and it may give a section that has no bytes in the file (`.bss`,
    `.tbss`) another offset (it rounds `.tbss`'s up to the section's
    alignment): such an offset names no bytes, and what places the section
    in memory, its address and the program headers, is compared."""
    a, b = original.read_bytes(), changed.read_bytes()
    pa, pb = segments(a, original.name), segments(b, changed.name)
    if pa != pb:
        raise Stop(f"{changed.name}: program headers changed")
    if not any(kind == 1 and filesz > 0 for kind, _, _, _, _, filesz, _, _ in pa):
        raise Stop(f"{changed.name}: nothing in it is loaded")
    if a[0x18:0x20] != b[0x18:0x20]:
        raise Stop(f"{changed.name}: entry point changed")
    left_out = [(0x28, 0x30), (0x3C, 0x40)]
    compared = 0
    for kind, flags, offset, vaddr, paddr, filesz, memsz, align in pa:
        x, y = bytearray(a[offset:offset + filesz]), bytearray(b[offset:offset + filesz])
        if len(x) != filesz or len(y) != filesz:
            raise Stop(f"{changed.name}: a segment runs past the end of the file")
        for lo, hi in left_out:
            for at in range(max(lo, offset), min(hi, offset + filesz)):
                x[at - offset] = y[at - offset] = 0
        if x != y:
            raise Stop(f"{changed.name}: the bytes of a segment changed (type {kind}, offset {offset:#x})")
        compared += filesz if kind == 1 else 0

    def allocated(data: bytes, name: str) -> dict:
        found = {}
        for section in sections(data, name):
            if section["flags"] & 0x2:
                if section["name"] in found:
                    raise Stop(f"{name}: two allocated sections named {section['name']}")
                found[section["name"]] = section
        return found

    sa, sb = allocated(a, original.name), allocated(b, changed.name)
    if sa.keys() != sb.keys():
        raise Stop(f"{changed.name}: its allocated sections changed: {sorted(sa.keys() ^ sb.keys())[:5]}")
    for name, x in sa.items():
        y = sb[name]
        fields = ("type", "flags", "addr", "size", "link", "info", "align")
        for field in fields if x["type"] == 8 else (*fields, "offset"):
            if x[field] != y[field]:
                raise Stop(f"{changed.name}: section {name} changed ({field})")
        array = x["type"] in (14, 15, 16) and x["entsize"] == 0 and y["entsize"] == 8
        if x["entsize"] != y["entsize"] and not array:
            raise Stop(f"{changed.name}: section {name} changed (entry size)")
        if x["type"] != 8 and a[x["offset"]:x["offset"] + x["size"]] != b[y["offset"]:y["offset"] + y["size"]]:
            raise Stop(f"{changed.name}: section {name} changed (contents)")
    return {"segments": len(pa), "loaded_bytes_compared": compared, "allocated_sections": len(sa)}


def comparison_control(original: Path, stripped: Path) -> None:
    """The comparison above must be able to fail. Four copies, each with one
    change, are each to be refused: a bit in what is loaded, the entry
    point, a program header's flags, and the size the section table gives
    the dynamic symbols. (A check that passes everything would pass here.)"""
    data = stripped.read_bytes()
    loads = [seg for seg in segments(data, stripped.name) if seg[0] == 1 and seg[5] > 0]
    load = max(loads, key=lambda seg: seg[5])
    phoff, = struct.unpack_from("<Q", data, 0x20)
    symbols = next((sec for sec in sections(data, stripped.name) if sec["name"] == ".dynsym"), None)
    last = load[2] + load[5] - 1
    if last < 0x40 or symbols is None:
        raise Stop(f"{stripped.name}: too small a file to try the comparison on")
    changes = (("a loaded byte", last), ("the entry point", 0x18), ("a program header's flags", phoff + 4),
               ("the dynamic symbols' size", symbols["header"] + 0x20))
    with tempfile.TemporaryDirectory(prefix="toolchain-control-") as scratch:
        for name, at in changes:
            changed = bytearray(data)
            changed[at] ^= 1
            copy = Path(scratch) / stripped.name
            copy.write_bytes(changed)
            try:
                same_in_use(original, copy)
            except Stop:
                continue
            raise Stop(f"the comparison did not notice a change to {name}: it proves nothing")


def needs(path: Path) -> dict:
    """The newest symbol versions a binary asks of the C and C++ libraries."""
    text = subprocess.run(["objdump", "-T", str(path)], capture_output=True, text=True, check=True).stdout
    found = {}
    for family in ("GLIBC", "GLIBCXX", "CXXABI"):
        versions = {tuple(map(int, v.split("."))) for v in re.findall(family + r"_(\d+(?:\.\d+)*)\b", text)}
        if versions:
            found[family] = ".".join(map(str, max(versions)))
    return found


# ---------------------------------------------------------------- the checks


def clean_environment(home: Path) -> dict:
    """What a shell on another machine would have: none of this checkout's
    or pixi's settings."""
    return {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": str(home), "LANG": "C.UTF-8"}


def try_out(root: Path, log: Path | None = None) -> list[str]:
    """Build and run programs with the toolchain at `root`, from an empty
    directory and an empty environment. Returns what was shown."""
    mojo = root / "bin/mojo"
    shown = []
    with tempfile.TemporaryDirectory(prefix="toolchain-try-") as scratch:
        work = Path(scratch)
        env = clean_environment(work / "home")
        (work / "home").mkdir()

        def run(name: str, command: list[str], expect: str) -> None:
            result = subprocess.run(command, cwd=work, env=env, capture_output=True, text=True, timeout=900)
            text = result.stdout + result.stderr
            if log:
                with log.open("a") as stream:
                    stream.write(f"== {name}: {' '.join(command)}\n{text}\n")
            if result.returncode != 0 or expect not in text:
                raise Stop(f"{name} failed (exit {result.returncode}):\n{text[-2000:]}")
            shown.append(name)

        run("version", [str(mojo), "--version"], "Mojo")
        (work / "plain.mojo").write_text(PLAIN)
        run("build a plain program", [str(mojo), "build", "plain.mojo", "-o", "plain"], "")
        run("run it", [str(work / "plain")], "ok")
        run("mojo run", [str(mojo), "run", "plain.mojo"], "ok")
        (work / "async.mojo").write_text(ASYNC)
        run("build an async program", [str(mojo), "build", "async.mojo", "-o", "async"], "")
        run("run it", [str(work / "async")], "ok")
        # A program the released compiler gets wrong without a word and this
        # one must get right (envelope rule 17): that it is this compiler.
        probe = ROOT / "toolchain/probes/known-exits.mojo"
        run("build the known-exits probe", [str(mojo), "build", str(probe), "-o", "known-exits"], "")
        run("run it", [str(work / "known-exits")], "PASS known exits:")
    return shown


def check_files(root: Path) -> dict:
    """An unpacked toolchain against the list inside it: every listed file
    there, a plain file with the listed bytes, executable or not as listed,
    not set-id and not writable by everyone; and nothing else there at all
    (no other file, directory, link or device), but for the lock the
    compiler holds on its settings file while it reads it."""
    manifest_path, sums_path = root / SHARE / "manifest.json", root / SHARE / "SHA256SUMS"
    for path in (manifest_path, sums_path):
        if path.is_symlink() or not path.is_file():
            raise Stop(f"{root} is not an unpacked toolchain (no {path.relative_to(root)})")
    try:
        manifest = json.loads(manifest_path.read_text())
        files = dict(manifest["files"])
    except (ValueError, KeyError, TypeError) as error:
        raise Stop(f"{root}: its manifest.json cannot be read") from error
    listed = {}
    for line in sums_path.read_text().splitlines():
        digest, separator, name = line.partition("  ")
        if not separator or not name or name in listed:
            raise Stop(f"{root}: its SHA256SUMS has a line that is not one `hash  name`")
        listed[name] = digest
    if set(listed) != set(files) | {SHARE + "/manifest.json"}:
        raise Stop(f"{root}: SHA256SUMS and manifest.json list different files")
    for name, record in files.items():
        if listed[name] != record["sha256"]:
            raise Stop(f"{name}: SHA256SUMS and manifest.json disagree")
    known = set(listed) | {SHARE + "/SHA256SUMS"}
    folders = {str(parent) for name in known for parent in Path(name).parents} - {"."}
    for folder, directories, names in os.walk(root):
        for entry in (*directories, *names):
            path = Path(folder) / entry
            relative, mode = str(path.relative_to(root)), path.lstat().st_mode
            if stat.S_ISDIR(mode) and relative in folders:
                continue
            if stat.S_ISREG(mode) and (relative in known or relative.startswith("share/max/modular.cfg.lock")):
                continue
            raise Stop(f"{root}: not part of the toolchain: {relative}")
    for name, digest in sorted(listed.items()):
        path = root / name
        if path.is_symlink() or not path.is_file() or sha(path) != digest:
            raise Stop(f"missing or changed: {name}")
        mode = path.stat().st_mode
        executable = files.get(name, {}).get("mode") == "0755"
        if bool(mode & 0o100) != executable or mode & 0o7002:
            raise Stop(f"its permissions changed: {name} ({stat.filemode(mode)})")
    return manifest


def sums(root: Path) -> str:
    """What stands for an unpacked toolchain's contents: the SHA-256 of its
    list of files (which `check_files` holds every file to)."""
    return sha(root / SHARE / "SHA256SUMS")


# ---------------------------------------------------------------------- pack


def selected() -> dict:
    path = BUILD / "selected.json"
    if not path.is_file():
        raise Stop("No validated toolchain is selected here: pixi run toolchain-setup builds and validates one.")
    config = json.loads(path.read_text())
    if config.get("platform") != host_platform():
        raise Stop("The selected toolchain was built for another platform.")
    if config.get("recipe_sha256") != sha(RECIPE):
        raise Stop("toolchain/toolchain.lock.json changed since the selected toolchain was validated: "
                   "run pixi run toolchain-setup.")
    if not config.get("status", "").startswith("Validated"):
        raise Stop("The selected toolchain is not marked validated.")
    return config


def build_label(config: dict) -> str:
    for entry in config["validation"]:
        found = re.fullmatch(r"build/toolchain/results/(.+)-application/status\.json", entry)
        if found:
            return found.group(1)
    raise Stop("The selection does not name the validation it passed.")


def archive_time(label: str) -> int:
    """Use a stable time from setup, including for a custom --label."""
    stamp = re.search(r"\d{8}T\d{6}", label)
    try:
        if stamp:
            start = datetime.datetime.strptime(stamp.group(), "%Y%m%dT%H%M%S")
            return int(start.replace(tzinfo=datetime.timezone.utc).timestamp())
        status = BUILD / "results" / f"{label}-application/status.json"
        start = datetime.datetime.fromisoformat(json.loads(status.read_text())["started_utc"])
        if start.utcoffset() is None:
            raise ValueError("expected a time zone in started_utc")
        return int(start.timestamp())
    except (OSError, KeyError, TypeError, ValueError) as error:
        raise Stop(f"Cannot read the validated build time for {label}: {error}") from error


def upstream_file(source: Path, revision: str, name: str) -> bytes:
    """A file as upstream has it at the pinned revision (not the patched
    working tree's)."""
    try:
        return subprocess.run(["git", "-C", str(source), "show", f"{revision}:{name}"],
                              capture_output=True, check=True).stdout
    except (subprocess.CalledProcessError, OSError) as error:
        raise Stop(f"Modular's {name} could not be read from the source checkout ({source}): "
                   "packing needs the checkout the toolchain was built from.") from error


def pack(args: argparse.Namespace) -> None:
    host = host_platform()
    for tool in ("strip", "objdump", "git"):
        if shutil.which(tool) is None:
            raise Stop(f"packing needs {tool} (binutils, git)")
    config = selected()
    recipe = json.loads(RECIPE.read_text())
    label = build_label(config)
    version = recipe["bootstrap_mojo"]
    name = f"mojo-http-toolchain-{version}-{config['recipe_sha256'][:12]}-{host}"
    if args.keep_debug:
        if args.pin:
            raise Stop("The pinned archive is the one without debug sections: --keep-debug and --pin do not go together.")
        name += "-debug"
    when = archive_time(label)
    lock_path = ROOT / config["lock_file"]
    with lock_path.open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Stop("The toolchain is being rebuilt or re-frozen; try again after it.")
        wanted = WANTED
        stage = DIST / name
        if stage.exists():
            shutil.rmtree(stage)
        for sub in ("bin", "libexec", "lib/mojo", "share/max", "share/licenses/mojo", SHARE + "/patches"):
            (stage / sub).mkdir(parents=True)
        validated, binaries, required = {}, {}, {}
        for target, artifact in wanted.items():
            record = config["artifacts"][artifact]
            source = Path(record["path"])
            if not source.is_file() or sha(source) != record["sha256"]:
                raise Stop(f"The validated {artifact} is missing or changed; revalidate before packing.")
            shutil.copyfile(source, stage / target)
            (stage / target).chmod(0o755)
            validated[target] = record["sha256"]
            if not args.keep_debug:
                subprocess.run(["strip", "--strip-debug", str(stage / target)], check=True)
                binaries[target] = same_in_use(source, stage / target)
                if target in RUNTIME:  # (the small ones are enough to show the comparison refuses)
                    comparison_control(source, stage / target)
            for family, value in needs(stage / target).items():
                if tuple(map(int, value.split("."))) > tuple(map(int, required.get(family, "0").split("."))):
                    required[family] = value
        stdlib = Path(config["stdlib_root"])
        for relative, digest in config["stdlib_files"].items():
            if sha(stdlib / relative) != digest:
                raise Stop(f"The validated standard library changed: {relative}")
            (stage / "lib/mojo" / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(stdlib / relative, stage / "lib/mojo" / relative)
            validated["lib/mojo/" + relative] = digest
        if set(config["stdlib_files"]) != {str(p.relative_to(stdlib)) for p in stdlib.rglob("*") if p.is_file()}:
            raise Stop("The validated standard library has files the selection does not list.")

    patches = [record for group in ("shared", host) for record in recipe["patches"].get(group, [])]
    if len({Path(record["path"]).name for record in patches}) != len(patches):
        raise Stop("Two patches have one file name: they cannot both go in the archive's patches/.")
    for record in patches:
        path = ROOT / record["path"]
        if sha(path) != record["sha256"]:
            raise Stop(f"Pinned patch is missing or changed: {record['path']}")
        shutil.copyfile(path, stage / SHARE / "patches" / path.name)
    shutil.copyfile(RECIPE, stage / SHARE / "toolchain.lock.json")
    source = Path(config["source_checkout"])
    revision = recipe["upstream"]["revision"]
    (stage / "share/licenses/mojo/LICENSE").write_bytes(upstream_file(source, revision, "LICENSE"))
    (stage / "share/licenses/mojo/Third-Party-Notices").write_bytes(
        upstream_file(source, revision, "Licenses/Third-Party-Notices"))
    words = dict(version=version, platform=host, name=name, share=SHARE, patches=len(patches),
                 url=recipe["upstream"]["url"], tag=recipe["upstream"]["tag"], revision=revision)
    glibc, cxx = required.get("GLIBC"), required.get("GLIBCXX")
    words["requires_text"] = (f"Linux ({'x86-64' if host == 'linux-64' else 'ARM64'}) with glibc {glibc} or later "
                              f"and a libstdc++ that has GLIBCXX_{cxx} (GCC {gcc_of(cxx)}'s or later)")
    if (glibc, cxx) == ("2.35", "3.4.30"):
        words["requires_text"] += ": Ubuntu 22.04, Debian 12, Fedora 36, or later ones"
    words["debug_text"] = ("The binaries have their debug sections (an archive five times the size of the\n"
                           "one without)." if args.keep_debug else
                           "The binaries' debug sections were removed, which makes the download a fifth\n"
                           "of the size; `manifest.json` records the check that nothing the system loads,\n"
                           "and nothing a linker reads, changed.")
    (stage / "share/licenses/mojo/NOTICE").write_text(NOTICE.format(**words))
    (stage / SHARE / "README.md").write_text(README.format(**words))
    (stage / "share/max/modular.cfg").write_text(CONFIG)
    (stage / "bin/mojo").write_text(LAUNCHER)

    files = {}
    for path in sorted(p for p in stage.rglob("*") if p.is_file()):
        relative = str(path.relative_to(stage))
        executable = relative in wanted or relative == "bin/mojo"
        path.chmod(0o755 if executable else 0o644)
        files[relative] = {"sha256": sha(path), "size": path.stat().st_size,
                           "mode": "0755" if executable else "0644"}
    manifest = {
        "schema_version": 1,
        "name": name,
        "platform": host,
        "mojo": version,
        "upstream": recipe["upstream"],
        "recipe_sha256": config["recipe_sha256"],
        "patches": [{"name": Path(r["path"]).name, "sha256": r["sha256"]} for r in patches],
        "validated_build": label,
        "validated_files": validated,
        "debug_sections": "kept" if args.keep_debug else {
            "removed_with": subprocess.run(["strip", "--version"], capture_output=True, text=True,
                                           check=True).stdout.splitlines()[0],
            "checked": "every segment of each file below has the validated file's bytes, with the same "
                       "program headers and entry point (the ELF header's section-table fields aside), and "
                       "every allocated section is the validated file's: name, type, flags, address, offset, "
                       "size, links and contents (an init or fini array's entry size is written as 8 for 0, "
                       "and a section with no bytes in the file may have another offset). "
                       "The comparison first refused four copies of each library with one change each: a "
                       "loaded bit, the entry point, a program header's flags, the dynamic symbols' size",
            "files": binaries,
        },
        "requires": {**required, "linker_driver": "cc"},
        "files": files,
    }
    (stage / SHARE / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    listed = dict(sorted({**{k: v["sha256"] for k, v in files.items()},
                          SHARE + "/manifest.json": sha(stage / SHARE / "manifest.json")}.items()))
    (stage / SHARE / "SHA256SUMS").write_text("".join(f"{d}  {n}\n" for n, d in listed.items()))
    (stage / SHARE / "SHA256SUMS").chmod(0o644)
    (stage / SHARE / "manifest.json").chmod(0o644)

    check_files(stage)
    log = DIST / (name + ".log")
    log.write_text("")
    shown = try_out(stage, log)
    check_files(stage)  # using it left its files as they were
    print("PASS staged toolchain:", ", ".join(shown), flush=True)

    archive = DIST / (name + ".tar.xz")
    write_archive(stage, name, archive, when)
    digest = sha(archive)
    record = {"archive": archive.name, "sha256": digest, "size": archive.stat().st_size,
              "contents_sha256": sums(stage), "validated_build": label,
              "recipe_sha256": config["recipe_sha256"],
              "release": f"toolchain-{version}-{config['recipe_sha256'][:12]}"}
    record["url"] = f"{RELEASES}/{record['release']}/{record['archive']}"
    (DIST / (archive.name + ".sha256")).write_text(f"{digest}  {archive.name}\n")
    print(f"PASS packed {archive.relative_to(ROOT)}: {record['size'] / 1048576:.1f} MiB, sha256 {digest}", flush=True)
    if args.pin:
        pins = json.loads(PIN.read_text()) if PIN.is_file() else {"schema_version": 1, "archives": {}}
        # The toolchain's revision: one more with each recipe that is pinned
        # (the fourth part of the conda package's version).
        toolchain = pins.get("toolchain", {"revision": 0, "recipe_sha256": ""})
        if toolchain["recipe_sha256"] != config["recipe_sha256"]:
            toolchain = {"revision": toolchain["revision"] + 1, "recipe_sha256": config["recipe_sha256"]}
        pins = {"schema_version": 1, "toolchain": toolchain, "archives": pins["archives"]}
        pins["archives"][host] = record
        PIN.write_text(json.dumps(pins, indent=2) + "\n")
        print("Pinned in", PIN.relative_to(ROOT), flush=True)
    else:
        print("Not pinned: pass --pin to make this the archive toolchain/dist.lock.json names.", flush=True)


def gcc_of(glibcxx: str | None) -> str:
    """The GCC release whose libstdc++ first had a GLIBCXX version."""
    table = {"3.4.26": "9", "3.4.28": "10", "3.4.29": "11", "3.4.30": "12", "3.4.31": "13",
             "3.4.32": "13.2", "3.4.33": "14", "3.4.34": "15"}
    return table.get(glibcxx or "", "?")


def write_archive(stage: Path, name: str, archive: Path, when: int) -> None:
    """The same bytes for the same files: names in order, one fixed time
    (the validated build's), no owner."""
    def entry(info: tarfile.TarInfo) -> tarfile.TarInfo:
        info.uid = info.gid = 0
        info.uname = info.gname = ""
        info.mtime = when
        if info.isdir():
            info.mode = 0o755
        else:
            info.mode = 0o755 if info.mode & 0o100 else 0o644
        return info

    temporary = archive.with_suffix(archive.suffix + ".tmp")
    with lzma.open(temporary, "wb", preset=6) as stream:
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.PAX_FORMAT) as tar:
            tar.add(stage, arcname=name, recursive=False, filter=entry)
            for path in sorted(stage.rglob("*")):
                tar.add(path, arcname=name + "/" + str(path.relative_to(stage)), recursive=False, filter=entry)
    temporary.replace(archive)


# --------------------------------------------------------------------- fetch


def pinned(host: str) -> dict | None:
    return (json.loads(PIN.read_text())["archives"] if PIN.is_file() else {}).get(host)


def fetch_pinned(pin: dict) -> Path:
    """The pinned archive in build/toolchain/dist, downloaded from this
    repository's release if it is not there (or is not the pinned bytes)."""
    archive = DIST / pin["archive"]
    if archive.is_file() and sha(archive) == pin["sha256"]:
        return archive
    if "release" not in pin:
        raise Stop(f"{archive.relative_to(ROOT)} is not there, and the pin names no release to fetch it from.")
    DIST.mkdir(parents=True, exist_ok=True)
    places = []
    mirror = os.environ.get("MOJO_HTTP_TOOLCHAIN_URL", "").rstrip("/")
    if mirror:
        places.append(f"{mirror}/{pin['archive']}")
    places.append(pin.get("url") or f"{RELEASES}/{pin['release']}/{pin['archive']}")
    said = []
    for url in places:
        print(f"Fetching {pin['archive']} from {url}", flush=True)
        why = download(url, archive)
        if why is None:
            break
        said.append(f"{url}: {why}")
    else:
        # Not served to an anonymous request (a private repository answers
        # 404): the user's own access, through the GitHub CLI.
        if shutil.which("gh") is None:
            raise Stop(f"{archive.relative_to(ROOT)} is not there and could not be downloaded ("
                       + "; ".join(said) + "). If the repository is private, the GitHub CLI (gh), "
                       "signed in, fetches it; or put the archive there by hand.")
        print(f"Fetching {pin['archive']} from the release {pin['release']} with gh", flush=True)
        result = subprocess.run(["gh", "release", "download", pin["release"], "--pattern", pin["archive"],
                                 "--dir", str(DIST), "--clobber"], cwd=ROOT, capture_output=True, text=True)
        if result.returncode != 0 or not archive.is_file():
            raise Stop(f"The release {pin['release']} did not give {pin['archive']}: "
                       + (result.stderr.strip() or "no such asset") + " (" + "; ".join(said) + ")")
    if sha(archive) != pin["sha256"]:
        archive.unlink()
        raise Stop(f"What was fetched as {pin['archive']} does not have the pinned SHA-256: it was not kept.")
    return archive


def download(url: str, archive: Path) -> str | None:
    """`url` into `archive` (through a file beside it, so that a download
    cut short leaves nothing under the archive's name). None, or why not."""
    part = archive.with_suffix(archive.suffix + ".part")
    try:
        request = urllib.request.Request(url, headers={"User-Agent": "toolchain-install"})
        with urllib.request.urlopen(request, timeout=60) as response, part.open("wb") as out:
            shutil.copyfileobj(response, out, 1 << 20)
    except urllib.error.HTTPError as error:
        part.unlink(missing_ok=True)
        return f"HTTP {error.code}"
    except (urllib.error.URLError, OSError, ValueError) as error:
        part.unlink(missing_ok=True)
        return str(getattr(error, "reason", error))
    part.replace(archive)
    return None


def fetch(args: argparse.Namespace) -> None:
    pin = pinned(host_platform())
    if pin is None:
        raise Stop("toolchain/dist.lock.json pins no archive for this platform.")
    print(fetch_pinned(pin))


# ------------------------------------------------------------------- install


def install(args: argparse.Namespace) -> None:
    host = host_platform()
    pin = pinned(host)
    if args.archive:
        archive = Path(args.archive).resolve()
    elif pin:
        archive = fetch_pinned(pin)
    else:
        raise Stop(f"toolchain/dist.lock.json names no archive for {host}: give one.")
    if not archive.is_file():
        raise Stop(f"No such archive: {archive}")
    expected = args.sha256 or (pin["sha256"] if pin and pin["archive"] == archive.name else None)
    if expected is None:
        raise Stop(f"{archive.name} is not the archive toolchain/dist.lock.json pins for {host} "
                   f"({pin['archive'] if pin else 'none'}): pass --sha256 to install it anyway.")
    if sha(archive) != expected:
        raise Stop(f"{archive.name} does not have the SHA-256 expected of it: not installed.")
    prefix = Path(args.prefix).resolve() if args.prefix else INSTALLED
    prefix.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive, "r:xz") as tar:
        tops = {member.name.split("/")[0] for member in tar.getmembers()}
        if len(tops) != 1:
            raise Stop("The archive does not hold one directory.")
        name = tops.pop()
        final = prefix / name
        # Checked and tried where it is unpacked first: only a toolchain that
        # passed is ever at `final`.
        with tempfile.TemporaryDirectory(prefix=".unpack-", dir=prefix) as scratch:
            tar.extractall(scratch, filter="data")
            unpacked = Path(scratch) / name
            manifest = check_files(unpacked)
            if manifest["platform"] != host:
                raise Stop(f"{name} is for {manifest['platform']}, not this machine ({host}).")
            if not args.sha256 and manifest["recipe_sha256"] != sha(RECIPE):
                raise Stop("The archive was built from another toolchain recipe than this checkout's.")
            if final.exists():
                if not (final / SHARE / "SHA256SUMS").is_file() or sums(final) != sums(unpacked):
                    # (Two packings of one recipe have one name.)
                    raise Stop(f"{final} holds something else: remove it, then install again.")
                print(f"Already installed: {final}", flush=True)
            else:
                shown = try_out(unpacked)
                check_files(unpacked)
                unpacked.rename(final)
                print("PASS installed toolchain:", ", ".join(shown), flush=True)
    check_files(final)
    print(final / "bin/mojo")


def pinned_here(root: Path, manifest: dict) -> None:
    """Hold an unpacked toolchain to what this checkout pins: the archive
    toolchain/dist.lock.json names for this platform, built from the recipe
    this checkout has."""
    host = host_platform()
    pin = pinned(host)
    if pin is None:
        raise Stop(f"toolchain/dist.lock.json pins no archive for {host}.")
    if sums(root) != pin["contents_sha256"]:
        raise Stop(f"{root} is not the toolchain this checkout pins ({pin['archive']}).")
    if manifest["recipe_sha256"] != sha(RECIPE) or pin["recipe_sha256"] != sha(RECIPE):
        raise Stop("toolchain/toolchain.lock.json changed since the pinned archive was packed: "
                   "it is not this checkout's toolchain any more.")


def installed(args: argparse.Namespace) -> None:
    """Print the launcher of the pinned archive's installation under
    build/toolchain/installed, if it is there and as packed. Exit status 3
    if nothing is installed (or nothing pinned), 1 if what is there is not
    what this checkout pins."""
    pin = pinned(host_platform())
    if pin is None:
        raise Nothing("toolchain/dist.lock.json pins no archive for this platform.")
    root = INSTALLED / pin["archive"].removesuffix(".tar.xz")
    if not root.exists():
        raise Nothing(f"The pinned toolchain is not installed ({root.relative_to(ROOT)}): pixi run toolchain-install.")
    pinned_here(root, check_files(root))
    print(root / "bin/mojo")


def check(args: argparse.Namespace) -> None:
    root = Path(args.directory).resolve()
    manifest = check_files(root)
    if args.pinned:
        pinned_here(root, manifest)
    if args.launcher:
        print(root / "bin/mojo")
        return
    print(f"PASS {manifest['name']}: {len(manifest['files']) + 1} files as listed "
          f"(validated build {manifest['validated_build']})", flush=True)
    if args.try_out:
        print("PASS built and ran:", ", ".join(try_out(root)), flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("pack", help="pack the selected toolchain")
    p.add_argument("--pin", action="store_true", help="record the archive in toolchain/dist.lock.json")
    p.add_argument("--keep-debug", action="store_true", help="keep the binaries' debug sections (5 times the size)")
    p.set_defaults(run=pack)
    p = commands.add_parser("fetch", help="download the pinned archive from its release, if it is not here")
    p.set_defaults(run=fetch)
    p = commands.add_parser("install", help="check and unpack an archive")
    p.add_argument("archive", nargs="?", help="default: the pinned archive, fetched if it is not on disk")
    p.add_argument("--prefix", help="where to unpack (default: build/toolchain/installed)")
    p.add_argument("--sha256", help="the SHA-256 to expect, for an archive this checkout does not pin")
    p.set_defaults(run=install)
    p = commands.add_parser("check", help="check an unpacked toolchain's files")
    p.add_argument("directory")
    p.add_argument("--try-out", action="store_true", help="also build and run programs with it")
    p.add_argument("--pinned", action="store_true", help="it must be the toolchain this checkout pins")
    p.add_argument("--launcher", action="store_true", help="print its compiler's path and nothing else")
    p.set_defaults(run=check)
    p = commands.add_parser("installed", help="print the pinned toolchain's compiler, if it is installed")
    p.set_defaults(run=installed)
    args = parser.parse_args()
    if sys.version_info < (3, 12):
        parser.error("Python 3.12 or later is required")
    try:
        args.run(args)
    except Nothing as error:
        print(f"Nothing: {error}", file=sys.stderr)
        return 3
    except (Stop, OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired,
            struct.error, ValueError, KeyError, tarfile.TarError) as error:
        print(f"Stopped: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
