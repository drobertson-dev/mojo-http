#!/bin/sh
# Run the test suite and probes with a candidate (e.g. source-built, patched)
# Mojo compiler, alongside the pinned release lane. The release toolchain
# stays the project default; this lane shows which envelope rules a candidate
# relaxes and catches regressions in either direction.
#
#   pixi run test-candidate [FILTER]
#   MOJO_HTTP_TOOLCHAIN=/path/to/unpacked-archive pixi run test-candidate
#   MOJO_CANDIDATE=/path/to/mojo-launcher pixi run test-candidate
#
# Default: the toolchain this checkout built and validated itself
# (`pixi run toolchain-setup`, toolchain/README.md: build/toolchain/selected.json);
# where it has built none, the archive of it that `pixi run toolchain-install`
# unpacked (build/toolchain/installed/). MOJO_HTTP_TOOLCHAIN names an unpacked
# archive anywhere. Either way the archive must be the one this checkout pins
# (toolchain/dist.lock.json), and its files are checked against its own list
# before and after the run. MOJO_CANDIDATE names any compiler, unchecked.
# COMPILER_LAB=path names another checkout's selection; with none of these, a
# sibling ../mojo-native-http or ../http-mojo (the lab the recipe came from) is
# used if it is there. This lane checks the frozen compiler, runtime libraries
# and stdlib against the selected manifest before and after
# the run, and holds a shared lock on the lock file the manifest names
# (`lock_file`: the frozen snapshot's use.lock since the lab's M3; older
# manifests: source-work.lock) so a rebuild or re-freeze cannot swap the
# toolchain mid-run. If one is in progress, the lane skips instead of waiting.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
UNPACKED=${MOJO_HTTP_TOOLCHAIN:-}
if [ -z "$UNPACKED" ] && [ -z "${MOJO_CANDIDATE:-}" ] && [ -z "${COMPILER_LAB:-}" ] \
        && [ ! -f "$ROOT/build/toolchain/selected.json" ]; then
    # The pinned archive, if `pixi run toolchain-install` unpacked it here.
    # Nothing installed (status 3), or no python3 to ask with (127): go on
    # to the other places. Something installed that is not what this
    # checkout pins, or whose files changed: say so and fail; running
    # another compiler in its place would hide it.
    mkdir -p "$ROOT/build"
    launcher=$(python3 "$ROOT/toolchain/dist.py" installed 2>"$ROOT/build/candidate-installed.err")
    case $? in
        0) UNPACKED=$(dirname "$(dirname "$launcher")") ;;
        3|127) ;;
        *)  sed 's/^/    /' "$ROOT/build/candidate-installed.err"
            echo "== candidate lane: FAILED (the toolchain installed under build/toolchain/installed was refused)"
            exit 1 ;;
    esac
fi
if [ -n "${COMPILER_LAB:-}" ]; then
    LAB=$COMPILER_LAB
elif [ -f "$ROOT/build/toolchain/selected.json" ]; then
    LAB=$ROOT
elif [ -d "$ROOT/../mojo-native-http" ]; then
    LAB=$(cd "$ROOT/../mojo-native-http" && pwd)
else
    LAB=$(cd "$ROOT/.." && pwd)/http-mojo
fi
if [ -f "$LAB/build/toolchain/selected.json" ]; then
    MANIFEST=$LAB/build/toolchain/selected.json
else
    MANIFEST=$LAB/compiler-lab/validated-candidate.json
fi
LOCK=$LAB/$(perl -MJSON::PP -e '
    open(my $fh, "<", shift) or exit;
    my $m = decode_json(do { local $/; <$fh> });
    print $m->{lock_file} // "build/compiler-lab/source-work.lock";
' "$MANIFEST" 2>/dev/null)

# Print the launcher named by the manifest after checking every recorded
# artifact hash; exit 1 if anything is missing or drifted.
verify() {
    perl -MJSON::PP -MDigest::SHA -e '
        my ($manifest, $lab) = @ARGV;
        open(my $fh, "<", $manifest) or die "no manifest: $manifest\n";
        my $m = decode_json(do { local $/; <$fh> });
        my $sha = sub { my $d = Digest::SHA->new(256); $d->addfile($_[0]); $d->hexdigest };
        for my $name (sort keys %{$m->{artifacts}}) {
            my $a = $m->{artifacts}{$name} or next;
            -f $a->{path} && $sha->($a->{path}) eq $a->{sha256}
                or die "candidate artifact missing or changed: $name\n";
        }
        for my $f (sort keys %{$m->{stdlib_files} || {}}) {
            my $p = "$m->{stdlib_root}/$f";
            -f $p && $sha->($p) eq $m->{stdlib_files}{$f}
                or die "candidate stdlib file missing or changed: $f\n";
        }
        my $l = "$lab/$m->{launcher}";
        -f $l && $sha->($l) eq $m->{launcher_sha256} or die "candidate launcher changed\n";
        print "$l\n";
    ' "$MANIFEST" "$LAB"
}

if [ "${_CANDIDATE_LOCKED:-}" = "" ]; then
    if [ -z "${MOJO_CANDIDATE:-}" ] && [ -z "$UNPACKED" ] && [ -f "$LOCK" ]; then
        # Re-run this script holding a shared lock (the fd stays open across
        # exec). Exit 75 when the lab holds its exclusive build lock.
        _CANDIDATE_LOCKED=1 exec perl -MFcntl=:flock -e '
            $^F = 255;  # keep the lock fd open across exec
            open(my $fh, "<", shift) or die "cannot open lock\n";
            flock($fh, LOCK_SH | LOCK_NB) or do {
                print "compiler-lab is rebuilding or re-freezing the candidate; skipping candidate lane\n";
                exit 75;
            };
            exec @ARGV or die "exec failed\n";
        ' "$LOCK" sh "$0" "$@"
    fi
fi

# Three outcomes, each said in the last line and by the exit status: PASSED
# (0), FAILED (1), SKIPPED (0: there was no candidate to run, which only the
# default discovery may say; a candidate named with MOJO_CANDIDATE that isn't
# there, or that can't build, is a failure).
if [ -n "${MOJO_CANDIDATE:-}" ]; then
    CAND=$MOJO_CANDIDATE
    if [ ! -x "$CAND" ]; then
        echo "== candidate lane: FAILED (MOJO_CANDIDATE names no compiler: $CAND)"
        exit 1
    fi
elif [ -n "$UNPACKED" ]; then
    CAND=$(python3 "$ROOT/toolchain/dist.py" check --pinned --launcher "$UNPACKED") \
        || { echo "== candidate lane: FAILED (the unpacked toolchain isn't the one this checkout pins, or its files changed)"; exit 1; }
else
    if [ ! -f "$MANIFEST" ]; then
        echo "no validated candidate ($MANIFEST); pixi run toolchain-install unpacks the pinned archive, or set MOJO_CANDIDATE."
        echo "== candidate lane: SKIPPED (nothing was built or run)"
        exit 0
    fi
    CAND=$(verify) || { echo "== candidate lane: FAILED (the selected candidate's files don't match its manifest)"; exit 1; }
    if [ ! -x "$CAND" ]; then
        echo "== candidate lane: FAILED (the manifest's compiler isn't there: $CAND)"
        exit 1
    fi
fi
echo "== candidate: $CAND ($("$CAND" --version 2>/dev/null | tail -1))"
mkdir -p "$ROOT/build"
# Can it build anything? A compiler that fails here is broken (a linker that
# isn't there, a damaged install), not old: its diagnostic is shown.
printf 'def main():\n    print("ok")\n' > "$ROOT/build/plain-check.mojo"
if ! "$CAND" build "$ROOT/build/plain-check.mojo" -o "$ROOT/build/plain-check" >"$ROOT/build/plain-check.log" 2>&1; then
    sed 's/^/    /' "$ROOT/build/plain-check.log" | tail -20
    echo "== candidate lane: FAILED (the candidate doesn't build a plain program)"
    exit 1
fi
# The sources use the __async/__await keywords (Mojo 1.2+; upstream source
# from 2026-10-02 on). A candidate that builds a plain program and not this
# one is older than them: nothing here can be built with it.
printf '__async def _f() -> Int:\n    return 1\n\n\ndef main():\n    _ = _f\n' > "$ROOT/build/keyword-check.mojo"
if ! "$CAND" build "$ROOT/build/keyword-check.mojo" -o "$ROOT/build/keyword-check" >"$ROOT/build/keyword-check.log" 2>&1; then
    sed 's/^/    /' "$ROOT/build/keyword-check.log" | tail -5
    echo "candidate predates the __async/__await keywords (built from Mojo source"
    echo "before 2026-10-02); rebuild it from a newer revision."
    if [ -n "${MOJO_CANDIDATE:-}" ]; then
        echo "== candidate lane: FAILED (the candidate named can't build this code)"
        exit 1
    fi
    echo "== candidate lane: SKIPPED (nothing was built or run)"
    exit 0
fi
status=0
# The patched toolchain's own `mojo_http_toolchain` (its async seam: handlers
# awaited in the connection's task) goes first on the include path, unless
# SEAM=stock asks for the stock release's seam on this compiler.
SEAM_FLAGS="-I $ROOT/toolchain/patched"
[ "${SEAM:-patched}" = stock ] && SEAM_FLAGS=""
echo "== seam: ${SEAM:-patched}"
MOJO="$CAND" MOJO_FLAGS="$SEAM_FLAGS ${MOJO_FLAGS:-}" OUT="$ROOT/build/candidate-tests" sh "$ROOT/tests/run.sh" "${1:-}" || status=1
# The probes: what the candidate fixes, and (`probes/run.sh`'s status) whether
# a crasher that builds now also prints what it should.
PROBES_LANE=candidate MOJO="$CAND" OUT="$ROOT/build/candidate-probes" sh "$ROOT/probes/run.sh" > "$ROOT/build/candidate-probes.log" 2>&1 || status=1
grep -E "^p[0-9]|^c[0-9]|BROKEN|-> OK|BUILT|failed as|EXIT|WRONG|unexpected" "$ROOT/build/candidate-probes.log" || true
if [ -n "${MOJO_CANDIDATE:-}" ]; then
    :
elif [ -n "$UNPACKED" ]; then
    python3 "$ROOT/toolchain/dist.py" check --pinned "$UNPACKED" >/dev/null \
        || { echo "== candidate lane: FAILED (the candidate changed during the run: results invalid)"; exit 1; }
    echo "== candidate artifacts unchanged after the run"
else
    verify >/dev/null || { echo "== candidate lane: FAILED (the candidate changed during the run: results invalid)"; exit 1; }
    echo "== candidate artifacts unchanged after the run"
fi
if [ $status -eq 0 ]; then
    echo "== candidate lane: PASSED"
else
    echo "== candidate lane: FAILED"
fi
exit $status
