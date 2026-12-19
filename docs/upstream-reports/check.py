#!/usr/bin/env python3
"""Run the reports' reproductions with one compiler, and keep the index.

    check.py                      every reproduction with `mojo` (this project's
                                  compiler in the pixi environment): each must
                                  give the right answer, or this exits 1
    check.py --record release     the same with $MOJO (Modular's release), and
    check.py --record nightly     with its nightly: what each shows is written
                                  to status.json, and README.md and every
                                  report's status lines are rewritten from it
    check.py --write              rewrite them without running anything
    check.py --check              no compiler: the index is what the files
                                  say, every patch of the toolchain is placed,
                                  and each report's copy of a patch is the
                                  toolchain's
    check.py NN ...               only those reports

    pixi run upstream-reports
    pixi run -e stock upstream-reports-release
    pixi update -e nightly mojo && pixi run -e nightly upstream-reports-nightly

A report is a directory: README.md (the report, in the form of Modular's bug
template), its reproductions, the toolchain's patch for it, and report.toml,
which says how a reproduction is judged:

    [[check]]
    file = "program.mojo"
    levels = ["-O0", "-O3"]      one build at each (default: one, no flag)
    asan = true                  built with --sanitize address -g1
    right = ["text", "re:^7$"]   all of these in what the program prints
    fault = ["text"]             any of these, in the build's or the program's
                                 output, is the fault showing
    no_build = "crash"           a compiler that dies building it shows the
                                 fault; "text" for one that refuses it with
                                 one of `fault`'s texts; "timeout" for a build
                                 that never ends
    right_is_timeout = true      the right program runs until it is stopped
    args = ["swap", "8"]         the program's arguments ("{tmp}" is an empty
                                 directory made for the run)
    aborts_with = "text"         the right program refuses: it ends with an
                                 error and that text
    two_runs_differ = true       the right program prints another first line
                                 in each process (a key, a name)
    builds = 6                   built that many times, each from an empty
                                 cache (a fault that shows in some builds)

A program that builds, runs and prints every `right` text is right. One that
prints `BROKEN` or a `fault` text, misses a `right` text, or dies, shows the
fault. A build that fails in a way report.toml does not name is neither: the
program needs another look (on a nightly, usually a standard-library name
that moved).
"""
import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PATCHES = ROOT / "toolchain/patches/mojo-1.3"
STATUS = HERE / "status.json"
NOISE = ("crashdb", "file_io", "elf_dynamic_array_reader", "Crashpad", "crashpad")
GROUPS = ("open", "tracked", "design", "fixed")


def reports() -> dict:
    found = {}
    for spec in sorted(HERE.glob("*/report.toml")):
        data = tomllib.loads(spec.read_text())
        data["dir"] = spec.parent
        parts = spec.parent.name.split("-")
        data["id"] = parts[0] if parts[0].isdigit() else "-".join(parts[:2])
        found[data["id"]] = data
    return found


def says(text: str) -> str:
    """The line of a build's output that says why it failed."""
    lines = [line.strip() for line in text.splitlines() if line.strip() and not any(n in line for n in NOISE)]
    for line in lines:
        if "error:" in line:
            return line.split("error:", 1)[1].strip()[:160]
        if "Assert" in line:
            return line[line.index("Assert"):][:160]
    return lines[-1].rsplit("/", 1)[-1][:160] if lines else "(no message)"


def matches(wanted: str, text: str) -> bool:
    return bool(re.search(wanted[3:], text, re.M)) if wanted.startswith("re:") else wanted in text


def judge(check: dict, level: str, mojo: str, scratch: Path, directory: Path) -> tuple[str, str]:
    """("right" | "fault" | "unclear", what was seen)."""
    source = directory / check["file"]
    name = source.stem + level
    flags = ([level] if level else []) + (["--sanitize", "address", "-g1"] if check.get("asan") else [])
    faults = check.get("fault", [])
    for build in range(check.get("builds", 1)):
        binary = scratch / f"{name}-{build}"
        env = dict(os.environ, MODULAR_CACHE_DIR=str(scratch / f"cache-{name}-{build}"))
        try:
            built = subprocess.run([mojo, "build", *flags, str(source), "-o", str(binary)], capture_output=True,
                                   text=True, errors="replace", timeout=check.get("build_timeout", 300), env=env)
        except subprocess.TimeoutExpired:
            if check.get("no_build") == "timeout":
                return "fault", "the build never finishes"
            return "unclear", "the build did not finish"
        log = built.stdout + built.stderr
        if built.returncode != 0 or not binary.exists():
            crashed = built.returncode < 0 or "Stack dump" in log or "Segmentation fault" in log
            if check.get("no_build") and (crashed or any(matches(f, log) for f in faults)):
                return "fault", ("the compiler crashes" if crashed else "no build: " + says(log))
            return "unclear", "no build: " + says(log)
    env = dict(os.environ, ASAN_OPTIONS="detect_stack_use_after_return=1:detect_leaks=0")
    given = scratch / f"given-{name}"
    given.mkdir(exist_ok=True)
    command = [str(binary), *(arg.replace("{tmp}", str(given)) for arg in check.get("args", []))]
    try:
        ran = subprocess.run(command, capture_output=True, text=True, errors="replace",
                             timeout=check.get("run_timeout", 120), env=env)
    except subprocess.TimeoutExpired:
        if check.get("right_is_timeout"):
            return "right", "runs until it is stopped"
        return "fault", "the program does not finish"
    out = ran.stdout + ran.stderr
    if check.get("two_runs_differ"):
        again = subprocess.run(command, capture_output=True, text=True, errors="replace",
                               timeout=check.get("run_timeout", 120), env=env)
        first, second = (text.splitlines()[0].replace(str(given), "") if text.strip() else "" for text in (ran.stdout, again.stdout))
        if not first or first == second:
            return "fault", "the same in two processes: " + first[:90]
        return "right", "differs between two processes"
    if check.get("aborts_with"):
        if ran.returncode != 0 and check["aborts_with"] in out:
            return "right", "refused: " + check["aborts_with"]
        if any(matches(f, out) for f in faults) or ran.returncode == 0:
            return "fault", next((l.strip()[:110] for l in out.splitlines() if l.strip()), "(no output)")
        how = f"signal {-ran.returncode}" if ran.returncode < 0 else f"exit {ran.returncode}"
        said = next((l[l.index("Assert"):][:110] for l in out.splitlines() if "Assert" in l), "")
        return "fault", f"the program dies another way ({how})" + (": " + said if said else "")
    last = next((line.strip()[:110] for line in reversed(out.splitlines())
                 if line.strip() and not line.lstrip().startswith(("#", "="))), "")
    if check.get("right_is_timeout"):
        return "fault", last
    if "AddressSanitizer" in out:
        return "fault", "AddressSanitizer: " + next((l.split("AddressSanitizer: ")[1][:70] for l in out.splitlines()
                                                     if "AddressSanitizer: " in l), "")
    if ran.returncode != 0:
        return "fault", f"the program dies (exit {ran.returncode}): {last}"
    if "BROKEN" in out or any(matches(f, out) for f in faults):
        line = next((l.strip()[:110] for l in out.splitlines() if "BROKEN" in l or any(matches(f, l) for f in faults)), last)
        return "fault", line
    missing = [r for r in check.get("right", []) if not matches(r, out)]
    if missing:
        return "fault", last
    return "right", last


def run(report: dict, mojo: str) -> dict:
    rows = []
    with tempfile.TemporaryDirectory(prefix="upstream-report-") as scratch:
        for check in report.get("check", []):
            for level in check.get("levels", [""]):
                verdict, seen = judge(check, level, mojo, Path(scratch), report["dir"])
                rows.append({"file": check["file"], "level": " ".join([level, *check.get("args", [])]).strip(),
                             "verdict": verdict, "seen": seen})
    # A program shows the fault if any of its builds does (a fault of -O3
    # alone is the fault); a report is present in part when one of its
    # programs shows it and another is right at every level.
    files = {}
    for row in rows:
        files.setdefault(row["file"], set()).add(row["verdict"])
    if not rows:
        verdict = "not run"
    elif any("fault" in kinds for kinds in files.values()):
        verdict = "present in part" if any(kinds == {"right"} for kinds in files.values()) else "present"
    elif any("unclear" in kinds for kinds in files.values()):
        verdict = "unclear"
    else:
        verdict = "fixed"
    return {"verdict": verdict, "checks": rows}


# --- the index ---------------------------------------------------------------

def group_of(report: dict, status: dict) -> str:
    """Which of the index's groups a report is in, from the nightly's verdict."""
    nightly = status.get("nightly", {}).get("reports", {}).get(report["id"], {}).get("verdict")
    if report.get("reading"):
        nightly = report["reading_verdict"]
    if report.get("group"):
        return report["group"]
    if nightly == "fixed":
        return "fixed"
    if report.get("design"):
        return "design"
    return "tracked" if report.get("issue") and report.get("issue_state") == "open" else "open"


def shown(report: dict, status: dict, label: str) -> str:
    if report.get("reading"):
        return report["reading_verdict"] + " (by reading)"
    entry = status.get(label, {}).get("reports", {}).get(report["id"])
    if not entry:
        return "not run"
    if entry["verdict"] == "unclear":
        return "its program does not build there"
    return entry["verdict"]


def issue_text(report: dict) -> str:
    if not report.get("issue"):
        return "none"
    url = f"https://github.com/modular/modular/issues/{report['issue']}"
    return f"[#{report['issue']}]({url}), {report.get('issue_state', 'open')}"


def patch_names(numbers: list) -> list:
    names = []
    for number in numbers:
        found = sorted(PATCHES.glob(number + "-*.patch"))
        if len(found) != 1:
            raise SystemExit(f"patch {number}: {len(found)} files in {PATCHES.relative_to(ROOT)}")
        names.append(found[0].name)
    return names


def versions(status: dict) -> dict:
    return {label: f"{entry['version']} ({entry['date']})" for label, entry in status.items()}


def index(all_reports: dict, status: dict, extra: dict) -> str:
    ver = {label: status.get(label, {}).get("version", "not run") for label in ("release", "nightly")}
    date = {label: status.get(label, {}).get("date", "") for label in ("release", "nightly")}
    groups = {name: [] for name in GROUPS}
    for report in all_reports.values():
        groups[group_of(report, status)].append(report)

    def link(report):
        return f"[{report['id']}]({report['dir'].name}/README.md)"

    def patches(report):
        return ", ".join(report.get("patches", [])) or "none now"

    out = [f"Checked with Modular's release {ver['release']} on {date['release']} and its nightly "
           f"{ver['nightly']} on {date['nightly']}, on Linux x86-64.", ""]
    out += ["## Present on the nightly, not on Modular's tracker", "",
            "Each has a reproduction that uses only the standard library, and the patch this project builds with.", "",
            "| Report | Fault | Release | Nightly | Patch |", "|---|---|---|---|---|"]
    for kind, heading in (("compiler", "Compiler"), ("library", "Standard library and runtime")):
        rows = [r for r in groups["open"] if r["kind"] == kind]
        if rows:
            out.append(f"| | **{heading}** | | | |")
        out += [f"| {link(r)} | {r['fault']} | {shown(r, status, 'release')} | {shown(r, status, 'nightly')} | {patches(r)} |"
                for r in rows]
    rest = [r for r in groups["open"] if r["kind"] not in ("compiler", "library")]
    out += [f"| {link(r)} | {r['fault']} | {shown(r, status, 'release')} | {shown(r, status, 'nightly')} | {patches(r)} |"
            for r in rest]
    out += ["", "## Present on the nightly, on Modular's tracker", "",
            "Somebody has reported these. The reproduction and the patch here may still be of use.", "",
            "| Report | Fault | Issue | Release | Nightly | Patch |", "|---|---|---|---|---|---|"]
    out += [f"| {link(r)} | {r['fault']} | {issue_text(r)} | {shown(r, status, 'release')} | {shown(r, status, 'nightly')} | {patches(r)} |"
            for r in groups["tracked"]]
    for row in extra.get("comment", []):
        if row.get("state") == "open" and not row.get("design") and row.get("nightly") != "fixed":
            out.append(f"| [comment](comments-on-existing-issues.md) | {row['fault']} | "
                       f"[#{row['issue']}](https://github.com/modular/modular/issues/{row['issue']}), open | "
                       f"{row.get('release', '')} | {row.get('nightly', '')} | {', '.join(row.get('patches', [])) or 'none'} |")
    out += ["", "## Ours by design", "",
            "What this project changed to build the way it is built. Mojo's async is being rebuilt, and Modular "
            "may take any of these another way or not at all: they are here for reference, not as requests.", "",
            "| Report | What the release does | Issue | Release | Nightly | Patch |", "|---|---|---|---|---|---|"]
    out += [f"| {link(r)} | {r['fault']} | {issue_text(r)} | {shown(r, status, 'release')} | {shown(r, status, 'nightly')} | {patches(r)} |"
            for r in groups["design"]]
    for row in extra.get("comment", []):
        if row.get("design") and row.get("state") == "open":
            out.append(f"| [comment](comments-on-existing-issues.md) | {row['fault']} | "
                       f"[#{row['issue']}](https://github.com/modular/modular/issues/{row['issue']}), open | "
                       f"{row.get('release', '')} | {row.get('nightly', '')} | {', '.join(row.get('patches', [])) or 'none'} |")
    out += ["", "Changes with no report, because nothing in Mojo is at fault:", "", "| Patch | What it adds |", "|---|---|"]
    out += [f"| {number} | {text} |" for number, text in extra.get("design", {}).items()]
    out += ["", "## Fixed on the nightly", "", "Kept for reference. A patch named here is still in the toolchain "
            "because the release it is built on has the fault.", "",
            "| Report | Fault | Release | Nightly | Patch |", "|---|---|---|---|---|"]
    out += [f"| {link(r)} | {r['fault']} | {shown(r, status, 'release')} | {shown(r, status, 'nightly')} | {patches(r)} |"
            for r in groups["fixed"]]
    for row in extra.get("comment", []):
        if row.get("state") != "open" or (row.get("nightly") == "fixed" and not row.get("design")):
            out.append(f"| [comment](comments-on-existing-issues.md) | {row['fault']} (issue #{row['issue']}, {row['state']}) | "
                       f"{row.get('release', '')} | {row.get('nightly', '')} | {', '.join(row.get('patches', [])) or 'none now'} |")
    out += [f"| | {text} | present | fixed | {number} |" for number, text in extra.get("fixed", {}).items()]
    out += ["", "## Patches with no report", "",
            "Repairs that no Mojo program shows on Modular's builds, or that are reached only through another "
            "patch here ([the toolchain's notes](../../toolchain/NOTES.md) describe each).", "",
            "| Patch | What it repairs |", "|---|---|"]
    out += [f"| {number} | {text} |" for number, text in extra.get("internal", {}).items()]
    return "\n".join(out) + "\n"


def status_block(report: dict, status: dict) -> str:
    ver = {label: status.get(label, {}).get("version", "not run") for label in ("release", "nightly")}
    date = status.get("nightly", {}).get("date", "")
    parts = [f"Modular's release {ver['release']}: {shown(report, status, 'release')}",
             f"its nightly {ver['nightly']}: {shown(report, status, 'nightly')}"]
    line = f"**Status, {date}.** " + "; ".join(parts) + "."
    if report.get("issue"):
        line += f" On Modular's tracker: {issue_text(report)}."
    else:
        line += " Not on Modular's tracker."
    if report.get("note"):
        line += " " + report["note"]
    files = [f"[{c['file']}]({c['file']})" for c in report.get("check", [])]
    fixes = [f"[{name}]({name})" for name in patch_names(report.get("patches", []))]
    second = []
    if files:
        second.append("**Reproduction:** " + ", ".join(dict.fromkeys(files)))
    if fixes:
        second.append("**Fix:** " + ", ".join(fixes))
    return "<!-- status:begin -->\n" + line + ("\n\n" + " · ".join(second) if second else "") + "\n<!-- status:end -->"


def between(text: str, name: str, body: str) -> str:
    begin, end = f"<!-- {name}:begin -->", f"<!-- {name}:end -->"
    if begin not in text or end not in text:
        raise SystemExit(f"no {begin} ... {end} to write between")
    return text[:text.index(begin)] + body + text[text.index(end) + len(end):]


def written(all_reports: dict, status: dict, extra: dict) -> dict:
    """Every generated file's text, by path."""
    texts = {}
    readme = HERE / "README.md"
    texts[readme] = between(readme.read_text(), "index",
                            "<!-- index:begin -->\n" + index(all_reports, status, extra) + "<!-- index:end -->")
    for report in all_reports.values():
        path = report["dir"] / "README.md"
        texts[path] = between(path.read_text(), "status", status_block(report, status))
    return texts


def placed(all_reports: dict, extra: dict) -> list:
    """Every patch of the series is in a report or in patches.toml, once."""
    problems = []
    where = {}
    for report in all_reports.values():
        for number in report.get("patches", []):
            where.setdefault(number, []).append(report["id"])
    for group in ("design", "private", "internal", "fixed"):
        for number in extra.get(group, {}):
            where.setdefault(number, []).append(group)
    for row in extra.get("comment", []):
        for number in row.get("patches", []):
            where.setdefault(number, []).append(f"#{row['issue']}")
    series = [line.strip()[:4] for line in (PATCHES / "series").read_text().split() if line.strip()]
    for number in series:
        if number not in where:
            problems.append(f"patch {number} is in no report and not in patches.toml")
    for number in where:
        if number not in series and number != "linux-0001":
            problems.append(f"patch {number} ({', '.join(where[number])}) is not in the toolchain's series")
    for report in all_reports.values():
        for name in patch_names(report.get("patches", [])):
            copy = report["dir"] / name
            if not copy.is_file() or copy.read_bytes() != (PATCHES / name).read_bytes():
                problems.append(f"{copy.relative_to(ROOT)} is not the toolchain's patch (check.py --write copies it)")
        for stale in report["dir"].glob("[0-9][0-9][0-9][0-9]-*.patch"):
            if stale.name not in patch_names(report.get("patches", [])):
                problems.append(f"{stale.relative_to(ROOT)} is no longer this report's patch")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("only", nargs="*", help="report numbers")
    parser.add_argument("--record", choices=("release", "nightly"))
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--jobs", type=int, default=6)
    args = parser.parse_args()
    all_reports = reports()
    extra = tomllib.loads((HERE / "patches.toml").read_text())
    status = json.loads(STATUS.read_text()) if STATUS.exists() else {}

    if args.check or args.write:
        if args.write:
            for report in all_reports.values():
                for name in patch_names(report.get("patches", [])):
                    shutil.copyfile(PATCHES / name, report["dir"] / name)
                for stale in report["dir"].glob("[0-9][0-9][0-9][0-9]-*.patch"):
                    if stale.name not in patch_names(report.get("patches", [])):
                        stale.unlink()
            for path, text in written(all_reports, status, extra).items():
                path.write_text(text)
        problems = placed(all_reports, extra)
        problems += [f"{path.relative_to(ROOT)} is not what report.toml and status.json say (check.py --write)"
                     for path, text in written(all_reports, status, extra).items() if path.read_text() != text]
        for problem in problems:
            print("upstream-reports:", problem)
        if not problems:
            print(f"upstream-reports: ok ({len(all_reports)} reports, every patch placed)")
        return 1 if problems else 0

    mojo = os.environ.get("MOJO", "mojo")
    version = subprocess.run([mojo, "--version"], capture_output=True, text=True).stdout.strip()
    chosen = {key: value for key, value in all_reports.items() if not args.only or key in args.only}
    with ThreadPoolExecutor(args.jobs) as pool:
        results = dict(zip(chosen, pool.map(lambda report: run(report, mojo), chosen.values())))
    bad = 0
    for key, result in results.items():
        print(f"{key:>10}  {result['verdict']}")
        for row in result["checks"]:
            if args.record or row["verdict"] != "right":
                print(f"{'':>12}{row['file']} {row['level']}: {row['verdict']}: {row['seen']}")
        bad += result["verdict"] not in ("fixed", "not run")
    print(f"== {version}: {len(results) - bad} of {len(results)} reports' programs are right")
    if args.record:
        found = re.search(r"Mojo (\S+)", version)
        entry = status.setdefault(args.record, {"reports": {}})
        entry.update(version=found.group(1) if found else version,
                     date=datetime.date.today().strftime("%-d %B %Y"))
        entry["reports"].update(results)
        STATUS.write_text(json.dumps(status, indent=1, sort_keys=True) + "\n")
        for path, text in written(all_reports, status, extra).items():
            path.write_text(text)
        return 0
    return 1 if bad else 0


if __name__ == "__main__":
    raise SystemExit(main())
