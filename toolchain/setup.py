#!/usr/bin/env python3
"""Reconstruct, validate and select the repository's pinned Mojo toolchain."""
from __future__ import annotations

import argparse
from contextlib import contextmanager, ExitStack
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import resource
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
RECIPE = ROOT / "toolchain/toolchain.lock.json"
BUILD = ROOT / "build/toolchain"
SOURCE = ROOT / "build/toolchain/work/modular-1.3"


def sha(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def write_json(path: Path, value: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2) + "\n")
    temporary.replace(path)


def git(source: Path, *args: str) -> str:
    return subprocess.check_output(
        ["git", "-C", str(source), *args], text=True
    ).strip()


def host_platform() -> str:
    host = (platform.system(), platform.machine())
    if host == ("Darwin", "arm64"):
        return "osx-arm64"
    if host == ("Linux", "aarch64"):
        return "linux-aarch64"
    if host == ("Linux", "x86_64"):
        return "linux-64"
    raise RuntimeError(
        "Supported build hosts are Apple Silicon macOS and Linux ARM64/x86-64 with glibc."
    )


def ensure_validation_limits() -> None:
    """Give descriptor-index tests room above fd 1024, within the hard limit."""
    minimum = 4096
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft == resource.RLIM_INFINITY or soft >= minimum:
        return
    if hard != resource.RLIM_INFINITY and hard < minimum:
        raise RuntimeError(
            "Validation needs a file-descriptor hard limit of at least 4096; "
            "raise the shell limit before running the test commands."
        )
    resource.setrlimit(resource.RLIMIT_NOFILE, (minimum, hard))
    print(f"Validation file-descriptor soft limit: {soft} -> {minimum}", flush=True)


@contextmanager
def exclusive(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError(f"Another toolchain operation holds {path}") from error
        yield


def patches(root: Path, recipe: dict, host: str) -> list[Path]:
    result = []
    for group in ("shared", host):
        for record in recipe["patches"].get(group, []):
            path = root / record["path"]
            if not path.is_file() or sha(path) != record["sha256"]:
                raise RuntimeError(f"Pinned patch is missing or changed: {record['path']}")
            result.append(path)
    return result


def verify_source(source: Path, recipe: dict, host: str) -> dict:
    if git(source, "rev-parse", "HEAD") != recipe["upstream"]["revision"]:
        raise RuntimeError("Compiler checkout does not match the pinned upstream revision")
    if git(source, "diff", "--cached", "--name-only"):
        raise RuntimeError("Compiler checkout has staged changes; preserve them before building")
    expected = recipe["patched_files"][host]
    changed = set(git(source, "diff", "--name-only").splitlines())
    if changed != set(expected):
        raise RuntimeError("Compiler changes differ from the pinned patch set")
    for name, expected_sha in expected.items():
        if not (source / name).is_file() or sha(source / name) != expected_sha:
            raise RuntimeError(f"Patched compiler source changed: {name}")
    untracked = git(source, "ls-files", "--others", "--exclude-standard").splitlines()
    # bazelw generates this directory; it contains no versioned compiler inputs.
    unexpected = [name for name in untracked if not name.startswith(".derived/")]
    if unexpected:
        raise RuntimeError(f"Untracked compiler inputs need review: {unexpected[:5]}")
    return {"revision": recipe["upstream"]["revision"], "patched_files": expected}


def prepare_source(root: Path, source: Path, recipe: dict, host: str) -> dict:
    selected = patches(root, recipe, host)
    if not source.exists():
        source.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["git", "clone", "--filter=blob:none", "--depth", "1", "--single-branch",
             "--branch", recipe["upstream"]["tag"], recipe["upstream"]["url"], str(source)],
            check=True,
        )
    if not (source / ".git").exists():
        raise RuntimeError(f"Refusing to replace a non-Git source directory: {source}")
    if git(source, "rev-parse", "HEAD") != recipe["upstream"]["revision"]:
        raise RuntimeError("Upstream tag/checkout differs from the pinned revision; nothing was patched")
    changed = git(source, "status", "--porcelain", "--untracked-files=no")
    if not changed:
        untracked = git(source, "ls-files", "--others", "--exclude-standard").splitlines()
        if any(not name.startswith(".derived/") for name in untracked):
            raise RuntimeError("Refusing to apply compiler patches over untracked files")
        for path in selected:
            subprocess.run(["git", "-C", str(source), "apply", "--check", str(path)], check=True)
            subprocess.run(["git", "-C", str(source), "apply", str(path)], check=True)
        new_files = recipe.get("new_files", [])
        if new_files:
            subprocess.run(["git", "-C", str(source), "add", "-N", "--", *new_files], check=True)
    return verify_source(source, recipe, host)


def run(command: list[str], env: dict) -> None:
    print("RUN", " ".join(map(str, command)), flush=True)
    subprocess.run(command, cwd=ROOT, env=env, check=True)


def prerequisites(prepare_only: bool, host: str) -> None:
    names = ["git"] if prepare_only else [
        "git", "pixi", "curl", "unzip", "zip", "patch", "pkg-config", "rg", "go", "cc", "c++"
    ]
    if not prepare_only and host == "osx-arm64":
        names.append("xcrun")
    missing = [name for name in names if shutil.which(name) is None]
    if missing:
        raise RuntimeError("Missing build tools: " + ", ".join(missing) + ". See docs/BUILDING.md.")


def macos_sdk(requested: str | None) -> str:
    if requested:
        sdk = Path(requested).resolve(strict=True)
    else:
        tested = Path("/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk")
        sdk = tested if tested.is_dir() else Path(subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True
        ).strip())
    version = json.loads((sdk / "SDKSettings.json").read_text())["Version"]
    if int(version.split(".")[0]) >= 27:
        raise RuntimeError(
            "The pinned upstream linker cannot read macOS 27 SDK library stubs. "
            "Install a compatible SDK and pass --sdk /path/to/MacOSX26.5.sdk. "
            "The system Xcode selection is unchanged."
        )
    print(f"Using macOS SDK {version}: {sdk} (system Xcode selection unchanged)", flush=True)
    return str(sdk)


def bootstrap(args: argparse.Namespace) -> None:
    host = host_platform()
    prerequisites(args.prepare_only, host)
    recipe = json.loads(RECIPE.read_text())
    patches(ROOT, recipe, host)
    label = args.label or "bootstrap-" + host + "-" + datetime.datetime.now(
        datetime.timezone.utc
    ).strftime("%Y%m%dT%H%M%S%fZ")
    if not label or any(c not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_" for c in label):
        raise RuntimeError("Labels may contain only letters, numbers, underscore and hyphen")
    state_path = BUILD / "last-build.json"
    state = json.loads(state_path.read_text()) if args.validate_only and state_path.exists() else None
    if args.validate_only and state is None:
        raise RuntimeError("No completed build to validate; run pixi run toolchain-setup first")
    if state and (state["recipe_sha256"] != sha(RECIPE) or state["platform"] != host):
        raise RuntimeError("The previous build belongs to another recipe or platform; rebuild it")
    source = Path(args.source_checkout or (state["source"] if state else SOURCE)).resolve()
    # Pixi activates its release package through MODULAR_HOME. Source-built
    # compiler/runtime/stdlib paths come exclusively from the matched launcher.
    env = {key: value for key, value in os.environ.items()
           if not key.startswith("MODULAR_MOJO_MAX_")
           and key not in ("MODULAR_HOME", "MOJO_HTTP_TOOLCHAIN_MANIFEST")}
    env["MOJO_HTTP_TOOLCHAIN_SOURCE"] = str(source)
    (ROOT / "build/toolchain/results").mkdir(parents=True, exist_ok=True)
    (ROOT / "build/toolchain/work").mkdir(parents=True, exist_ok=True)

    with exclusive(BUILD / "bootstrap.lock"), ExitStack() as source_locks:
        local_lock = ROOT / "build/toolchain/work/source-work.lock"
        external_lock = source.parent / "source-work.lock"
        if external_lock.resolve() != local_lock.resolve():
            source_locks.enter_context(exclusive(external_lock))
        with exclusive(ROOT / "build/toolchain/work/source-work.lock"):
            prepared = prepare_source(ROOT, source, recipe, host)
            write_json(BUILD / "source.json", {"platform": host, "source": str(source),
                       "recipe_sha256": sha(RECIPE), **prepared})
            print("PASS pinned compiler and standard-library sources", flush=True)
            if args.prepare_only:
                return
            run(["pixi", "install", "--locked"], env)
            if not args.validate_only:
                sdk = macos_sdk(args.sdk) if host == "osx-arm64" else None
                for suffix, target in (
                    ("", "//Mojo:mojo"), ("-opt", "//Mojo/tools/kgen-opt:kgen-opt"),
                    ("-kgen", "//Mojo/tools/kgen:kgen"),
                    ("-translate", "//Mojo/tools/kgen-translate:kgen-translate"),
                    ("-filecheck", "@llvm-project//llvm:FileCheck"),
                ):
                    command = [sys.executable, "-B", "toolchain/checks/source-build.py",
                               label + suffix, "--checkout", str(source), "--revision",
                               recipe["upstream"]["revision"], "--cache", "none",
                               "--jobs", str(args.jobs), "--memory-mib", str(args.memory_mib),
                               "--target", target]
                    if sdk:
                        command += ["--sdk", sdk]
                    run(command, env)
                verify_source(source, recipe, host)
                state = {"platform": host, "recipe_sha256": sha(RECIPE), "source": str(source),
                         "compiler": str(ROOT / "build/toolchain/work" / (label + "-mojo")),
                         "build_label": label}
                write_json(state_path, state)
        if args.build_only:
            print("Build complete. Run pixi run toolchain-setup --validate-only to validate and select it.")
            return

        ensure_validation_limits()
        compiler = state["compiler"]
        scripts = "toolchain/checks/"
        if host.startswith("linux-"):
            run([sys.executable, "-B", scripts + "controlled-source.py", label + "-asan-link",
                 "--timeout", "600", "--", sys.executable, "-B", scripts + "asan-link-regressions.py",
                 label + "-asan-link", compiler], env)
        run([sys.executable, "-B", scripts + "validate-compiler.py", label, compiler], env)
        run([sys.executable, "-B", scripts + "controlled-source.py", label + "-parser",
             "--timeout", "900", "--", sys.executable, "-B", scripts + "tail-parser-regressions.py",
             label + "-parser"], env)
        manifest = ROOT / "build/toolchain/results" / (label + "-preservation-candidate-manifest.json")
        candidate = json.loads(manifest.read_text())
        candidate.update(platform=host, recipe_sha256=sha(RECIPE))
        write_json(manifest, candidate)
        test_env = dict(env, MOJO_HTTP_TOOLCHAIN_MANIFEST=str(manifest))
        for kind in ("suspension-lifetime", "argument-lifetime", "aggregate-lifetime", "field-store"):
            run([sys.executable, "-B", scripts + f"{kind}-probes.py",
                 label + f"-{kind}", "--require-pass"], test_env)
        run([sys.executable, "-B", scripts + "server-ir.py",
             label + "-server-ir", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "owned-debug-regressions.py",
             label + "-debug", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "capture-regressions.py",
             label + "-captures", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "float-format-regressions.py",
             label + "-float-format", str(manifest), "--upstream-tests"], test_env)
        run([sys.executable, "-B", scripts + "associated-field-regressions.py",
             label + "-associated-fields", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "global-drop-regressions.py",
             label + "-global-drop", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "global-key-regressions.py",
             label + "-global-keys", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "global-indexed-regressions.py",
             label + "-global-indexed", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "target-os-regressions.py",
             label + "-target-os", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "contextual-conditional-regressions.py",
             label + "-contextual-conditional", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "loop-exit-regressions.py",
             label + "-loop-exit", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "coroutine-shape-regressions.py",
             label + "-coroutine-shapes", str(manifest)], test_env)
        run([sys.executable, "-B", scripts + "library-regressions.py",
             label + "-library", str(manifest)], test_env)
        if host.startswith("linux-"):
            run([sys.executable, "-B", scripts + "controlled-source.py", label + "-upstream",
                 "--timeout", "7200", "--", sys.executable, "-B", scripts + "upstream-tests.py",
                 label + "-upstream-tests", "--jobs", str(args.jobs),
                 "--memory-mib", str(args.memory_mib)], env)
        run([sys.executable, "-B", scripts + "validate-application.py", label, str(manifest)], test_env)
        verify_source(source, recipe, host)
        if sha(RECIPE) != state["recipe_sha256"]:
            raise RuntimeError("Toolchain recipe changed during validation")
        candidate["validation"] += [
            f"build/toolchain/results/{label}-application/status.json",
            f"build/toolchain/results/{label}-server-ir/status.json",
            f"build/toolchain/results/{label}-parser/status.json",
            *[f"build/toolchain/results/{label}-{kind}/status.json"
              for kind in ("suspension-lifetime", "argument-lifetime", "aggregate-lifetime", "field-store")],
            f"build/toolchain/results/{label}-debug/status.json",
            f"build/toolchain/results/{label}-captures/status.json",
            f"build/toolchain/results/{label}-float-format/status.json",
            f"build/toolchain/results/{label}-associated-fields/status.json",
            f"build/toolchain/results/{label}-global-drop/status.json",
            f"build/toolchain/results/{label}-global-keys/status.json",
            f"build/toolchain/results/{label}-global-indexed/status.json",
            f"build/toolchain/results/{label}-target-os/status.json",
            f"build/toolchain/results/{label}-contextual-conditional/status.json",
            f"build/toolchain/results/{label}-loop-exit/status.json",
            f"build/toolchain/results/{label}-coroutine-shapes/status.json",
            f"build/toolchain/results/{label}-library/status.json",
        ]
        if host.startswith("linux-"):
            candidate["validation"].append(
                f"build/toolchain/results/{label}-upstream-tests/status.json")
        candidate["status"] = "Validated locally: compiler checks; this project's tests, its probes and crashers, and its tests under ASAN."
        selected = BUILD / "selected.json"
        if selected.exists():
            previous = BUILD / "selections" / (label + "-previous.json")
            previous.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(selected, previous)
        write_json(selected, candidate)
        print("PASS toolchain selected:", selected, flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    stages = parser.add_mutually_exclusive_group()
    stages.add_argument("--prepare-only", action="store_true", help="fetch and verify patched sources only")
    stages.add_argument("--build-only", action="store_true", help="prepare and build; do not select an untested compiler")
    stages.add_argument("--validate-only", action="store_true", help="validate the last completed build")
    parser.add_argument("--source-checkout", type=Path, help="reuse an exact pinned source checkout; reject drift")
    parser.add_argument("--sdk", help="macOS SDK path; otherwise use xcrun's selected SDK")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--memory-mib", type=int, default=8192)
    parser.add_argument("--label", help="fresh result label, otherwise generated automatically")
    args = parser.parse_args()
    if sys.version_info < (3, 11):
        parser.error("Python 3.11 or later is required for development tooling")
    if args.jobs < 1 or args.memory_mib < 1:
        parser.error("build resource budgets must be positive")
    try:
        bootstrap(args)
    except (RuntimeError, OSError, subprocess.CalledProcessError) as error:
        print(f"Toolchain setup stopped: {error}", file=sys.stderr)
        print("Logs remain in build/toolchain/results/. No unvalidated compiler was selected.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
