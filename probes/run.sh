#!/bin/sh
# Rebuild and run every probe: the reproductions of what Modular's Mojo
# gets wrong (probes/README.md: found on 1.1.0 and 1.2.0, rechecked on
# 1.3.0), which this project's toolchain repairs. Re-run after any change
# of compiler. The crashers are programs 1.2.0 failed to build; one that
# builds is run, and where its file says what a fixed compiler's program
# prints (`# FIXED: text`), anything else is WRONG and fails this script: a
# build that succeeds with the wrong answer is worse than one that fails. A
# crasher's build is stopped after CRASHER_BUILD_S seconds (300): some of
# them never finish on Modular's release.
#
# This script fails (exit 1) on what it didn't expect. PROBES_LANE says what
# to expect of the `p*` probes:
#   fixed (the default; `pixi run probes`, with this project's compiler, and
#     scripts/candidate.sh, with one on trial): each builds, exits 0 and
#     prints no `BROKEN` line, and every crasher builds and runs. No
#     exceptions.
#   stock (`pixi run -e stock probes-stock`, with Modular's release): each
#     builds and exits 0, except where its file says what the release does
#     instead (`# STOCK: no build`; `# STOCK: no finish`, of the build or of
#     the program; for a crasher, `# STOCK: wrong`: it builds and gives a
#     wrong answer). Their wrong
#     answers (`BROKEN` lines) are the release's known ones and aren't
#     counted: this lane shows the faults, for a report upstream. A crasher
#     that imports mojo_http is not shown: the release no longer builds
#     that library (release 0.0.3 was the last it built), so its failure would say
#     nothing about the crasher.
# A file that says `# LEVELS: -O0 -O1 -O3` is built and run once at each of
# those levels, and each must be right: its fault showed at some levels only,
# or differently at each. Without the line there is one build, at the
# compiler's default level.
# MOJO selects the compiler (default: `mojo` on PATH). Paths are absolute so
# directory-changing launcher scripts work.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MOJO=${MOJO:-mojo}
OUT=${OUT:-${TMPDIR:-/tmp}/mojo-http-probes}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)  # (absolute: this script changes directory)
cd "$ROOT/probes" || exit 1

run_with_timeout() {
    perl -e 'alarm shift; exec @ARGV' "$@"
}

# The levels a file is built at: its `# LEVELS:` line, or `default`.
levels_of() {
    levels=$(sed -n 's/^# LEVELS: //p' "$1" | head -1)
    echo "${levels:-default}"
}

LANE=${PROBES_LANE:-fixed}
bad=0
echo "== probes (expected to build and run; lane: $LANE)"
for f in p*.mojo; do
  for level in $(levels_of "$f"); do
    name=${f%.mojo}
    flag=$level
    [ "$level" = default ] && flag="" || name=$name$level
    known=""
    [ "$LANE" = stock ] && known=$(sed -n 's/^# STOCK: //p' "$f" | head -1)
    rm -f "$OUT/$name"
    # shellcheck disable=SC2086  # (no flag at the default level)
    run_with_timeout 300 "$MOJO" build $flag "$ROOT/probes/$f" -o "$OUT/$name" >"$OUT/$name.log" 2>&1
    built=$?
    if [ $built -eq 0 ] && [ -x "$OUT/$name" ]; then
        printf '%-46s ' "$name"
        run_with_timeout 60 "$OUT/$name" >"$OUT/$name.out" 2>&1
        rc=$?
        if [ $rc -eq 0 ]; then
            if [ "$LANE" = fixed ] && grep -q "BROKEN" "$OUT/$name.out"; then
                echo "ran, with a WRONG answer"
                bad=$((bad + 1))
            else
                echo "ran ok"
            fi
        elif [ "$known" = "no finish" ] && { [ $rc -eq 142 ] || [ $rc -eq 14 ]; }; then
            echo "EXIT $rc (doesn't finish, as known on Modular's release)"
        else
            echo "EXIT $rc"
            bad=$((bad + 1))
        fi
        sed 's/^/    /' "$OUT/$name.out" | tail -8
    elif [ "$known" = "no build" ]; then
        printf '%-46s BUILD FAILED, as known on Modular'"'"'s release (see %s)\n' "$name" "$OUT/$name.log"
    elif [ "$known" = "no finish" ] && { [ $built -eq 142 ] || [ $built -eq 14 ]; }; then
        printf '%-46s BUILD NEVER FINISHED (stopped after 300 s), as known on Modular'"'"'s release\n' "$name"
    else
        printf '%-46s BUILD FAILED (see %s)\n' "$name" "$OUT/$name.log"
        bad=$((bad + 1))
    fi
  done
done

echo "== crashers (Modular's release fails to build them)"
cd "$ROOT/probes/crashers" || exit 1
wrong=0
for f in c*.mojo; do
  for level in $(levels_of "$f"); do
    name=${f%.mojo}
    flag=$level
    [ "$level" = default ] && flag="" || name=$name$level
    expect=$(sed -n 's/^# EXPECT: //p' "$f" | head -1)
    fixed=$(sed -n 's/^# FIXED: //p' "$f" | head -1)
    known=""
    [ "$LANE" = stock ] && known=$(sed -n 's/^# STOCK: //p' "$f" | head -1)
    if [ "$LANE" = stock ] && grep -qE '^[[:space:]]*(from|import)[[:space:]]+mojo_http' "$f"; then
        printf '%-56s not shown (it imports mojo_http, which this compiler no longer builds); on 0.0.3: %s\n' "$name" "$expect"
        continue
    fi
    rm -f "$OUT/$name"
    # shellcheck disable=SC2086  # (no flag at the default level)
    run_with_timeout "${CRASHER_BUILD_S:-300}" "$MOJO" build $flag -I "$ROOT/probes/crashers" -I "$ROOT" "$ROOT/probes/crashers/$f" -o "$OUT/$name" >"$OUT/$name.log" 2>&1
    rc=$?
    if [ $rc -eq 0 ] && [ -x "$OUT/$name" ]; then
        run_with_timeout 60 "$OUT/$name" >"$OUT/$name.out" 2>&1
        ran=$?
        got=$(tail -1 "$OUT/$name.out")
        if [ "$known" = wrong ] && { [ $ran -ne 0 ] || [ "$got" != "$fixed" ]; }; then
            printf '%-56s BUILT but WRONG, as known on Modular'"'"'s release: printed "%s"\n' "$name" "$got"
        elif [ $ran -ne 0 ]; then
            # Built, and the program then failed: not fixed, whatever it printed first.
            printf '%-56s BUILT but WRONG: exited %s (printed "%s")\n' "$name" "$ran" "$got"
            wrong=$((wrong + 1))
        elif [ -z "$fixed" ] && [ "$LANE" = fixed ]; then
            printf '%-56s BUILT and ran -> OK (fixed; printed: %s)\n' "$name" "$got"
        elif [ -z "$fixed" ]; then
            printf '%-56s BUILT (compiler may be fixed!)  printed: %s  expected to fail: %s\n' "$name" "$got" "$expect"
        elif [ "$got" = "$fixed" ]; then
            printf '%-56s BUILT and printed %s -> OK (fixed)\n' "$name" "$got"
        else
            printf '%-56s BUILT but WRONG: printed "%s", a fixed compiler prints "%s"\n' "$name" "$got" "$fixed"
            wrong=$((wrong + 1))
        fi
    elif [ "$LANE" = fixed ]; then
        # This project's compiler builds every one of them: one that it
        # does not is a fault come back.
        printf '%-56s DOES NOT BUILD (exit %s; see %s): %s\n' "$name" "$rc" "$OUT/$name.log" "$expect"
        wrong=$((wrong + 1))
    elif [ $rc -eq 142 ] || [ $rc -eq 14 ]; then
        printf '%-56s failed as expected (still building after %s s): %s\n' "$name" "${CRASHER_BUILD_S:-300}" "$expect"
    else
        printf '%-56s failed as expected: %s\n' "$name" "$expect"
    fi
  done
done
if [ $bad -ne 0 ] || [ $wrong -ne 0 ]; then
    echo "== unexpected: $bad probe(s), $wrong crasher(s) that were wrong or did not build"
    exit 1
fi
