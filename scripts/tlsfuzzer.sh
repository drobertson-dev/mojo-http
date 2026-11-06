#!/bin/sh
# TLS 1.3 conformance: tlsfuzzer's test-tls13-* scripts against
# examples/hello_server.mojo, with an RSA and an ECDSA certificate.
#
#   pixi run tlsfuzzer              # every script below
#   pixi run tlsfuzzer keyupdate    # scripts whose name contains "keyupdate"
#   ASAN=1 pixi run tlsfuzzer       # server built with AddressSanitizer
#
# tlsfuzzer (GPL-2.0) and tlslite-ng are fetched at pinned commits into
# build/conformance, with a virtualenv holding their Python dependencies;
# nothing is vendored. A failing probe is accepted only when
# tests/tls/tlsfuzzer-expected.txt lists it (a feature left out on purpose);
# anything else fails the run. Logs: build/conformance/logs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
CONF=$ROOT/build/conformance
LOGS=$CONF/logs
EXPECTED=$ROOT/tests/tls/tlsfuzzer-expected.txt
FILTER=${1:-}
RSA_PORT=${TLS_PORT:-18533}
ECDSA_PORT=$((RSA_PORT + 1))
TLSFUZZER_REV=5eebc4464e5197a7f7392fb9acda99cfc32441f7
TLSLITE_REV=7e95ea1a86c0d42d8d931ff14134d31f01ce1d76
D=tests/tls/data

# Each line: server, script, arguments. The servers: rsa and ecdsa (the
# hello server with each key), and for client certificates mtls:
# tests/tls/mtls_server.mojo asking for them, optionally (these scripts
# also check that a client may send none), with the test client roots
# (mtls384 is the same server, for a second log of a script). CLIENT_SIGS
# stands for the signature schemes its CertificateRequest lists, in its
# order. Refusals where they are required are in scripts/mtls-check.sh. Not run: scripts for features this server doesn't
# have at all: post-handshake client authentication (post-handshake-auth),
# certificate compression (client-certificate-compression too),
# FFDHE (ffdhe-*, dhe-shared-secret-padding), brainpool, EdDSA and RSA-PSS
# keys (rsapss-signatures), TLS 1.2 (non-support), external PSKs (psk_ke,
# psk_dhe_ke); and scripts that need another kind of server: an echo server
# (lengths), a /keyupdate page (keyupdate-from-server), or a statistical
# timing harness (minerva).
SCRIPTS='
rsa test-tls13-0rtt-garbage
rsa test-tls13-ccs
rsa test-tls13-connection-abort
rsa test-tls13-conversation
ecdsa test-tls13-conversation
rsa test-tls13-count-tickets -t 1
rsa test-tls13-crfg-curves
rsa test-tls13-ecdhe-curves
ecdsa test-tls13-ecdsa-support
rsa test-tls13-empty-alert
rsa test-tls13-finished
rsa test-tls13-finished-plaintext
rsa test-tls13-hrr
rsa test-tls13-invalid-ciphers
rsa test-tls13-keyshare-omitted
rsa test-tls13-keyupdate
rsa test-tls13-large-number-of-extensions
rsa test-tls13-legacy-version
rsa test-tls13-mlkem
rsa test-tls13-multiple-ccs-messages
rsa test-tls13-no-unknown-groups --groups x25519mlkem768,x25519,secp256r1
rsa test-tls13-nociphers
rsa test-tls13-obsolete-curves --relaxed -a handshake_failure
rsa test-tls13-pkcs-signature
rsa test-tls13-record-layer-limits
rsa test-tls13-record-padding
rsa test-tls13-rsa-signatures
rsa test-tls13-serverhello-random
rsa test-tls13-session-resumption
rsa test-tls13-shuffled-extentions
rsa test-tls13-signature-algorithms
rsa test-tls13-symetric-ciphers
rsa test-tls13-unencrypted-alert
rsa test-tls13-unrecognised-groups
rsa test-tls13-version-negotiation
rsa test-tls13-zero-content-type
rsa test-tls13-zero-length-data
mtls test-tls13-certificate-verify -k tests/tls/data/client_rsa_key.pem -c tests/tls/data/client_rsa_cert.pem -s CLIENT_SIGS
mtls test-tls13-ecdsa-in-certificate-verify -k tests/tls/data/client_key.pem -c tests/tls/data/client_cert.pem -s CLIENT_SIGS
mtls384 test-tls13-ecdsa-in-certificate-verify -k tests/tls/data/client_p384_key.pem -c tests/tls/data/client_p384_cert.pem -s CLIENT_SIGS
mtls test-tls13-certificate-request -k tests/tls/data/client_rsa_key.pem -c tests/tls/data/client_rsa_cert.pem -s CLIENT_SIGS
'
CLIENT_SIGS="ecdsa_secp256r1_sha256 ecdsa_secp384r1_sha384 rsa_pss_rsae_sha256 rsa_pss_rsae_sha384 rsa_pss_rsae_sha512"
# obsolete-curves --relaxed: clients may list TLS 1.2-era groups next to
# TLS 1.3 ones (JDK 11 does); they are ignored rather than refused.

fetch() { # dir url commit
    if [ ! -d "$1/.git" ]; then
        mkdir -p "$1" && git -C "$1" init -q && git -C "$1" fetch -q --depth 1 "$2" "$3" &&
            git -C "$1" checkout -q FETCH_HEAD || { echo "fetching $2 failed"; exit 1; }
    fi
    [ "$(git -C "$1" rev-parse HEAD)" = "$3" ] || { echo "$1 is not at $3"; exit 1; }
}
fetch "$CONF/tlsfuzzer" https://github.com/tlsfuzzer/tlsfuzzer.git $TLSFUZZER_REV
fetch "$CONF/tlslite-ng" https://github.com/tlsfuzzer/tlslite-ng.git $TLSLITE_REV
PY=$CONF/venv/bin/python3
if [ ! -x "$PY" ]; then
    python3 -m venv "$CONF/venv" && "$CONF/venv/bin/pip" install -q ecdsa==0.19.2 kyber-py==1.2.0 ||
        { echo "virtualenv setup failed"; exit 1; }
fi

LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
RUN_ENV=""
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    if [ "$(uname -s)" = Linux ]; then
        FLAGS="-g1 --sanitize address"
    else
        RT=${ASAN_RT:-${COMPILER_LAB:-$ROOT/../http-mojo}/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        FLAGS="-g1 --sanitize address -Xlinker $RT"
        RUN_ENV="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    fi
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
    echo "== server built with AddressSanitizer"
fi
mkdir -p "$LOGS"
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK examples/hello_server.mojo -o "$CONF/hello_server" >"$LOGS/build.log" 2>&1 || {
    echo "build failed (see $LOGS/build.log)"
    exit 1
}

start() { # port cert key log
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$CONF/hello_server" "$1" 2 "$2" "$3" >"$4" 2>&1 &
    echo $!
}
RSA_PID=$(start $RSA_PORT $D/test_rsa_cert.pem $D/test_rsa_key.pem "$LOGS/server-rsa.log")
ECDSA_PID=$(start $ECDSA_PORT $D/test_ecdsa_cert.pem $D/test_ecdsa_key.pem "$LOGS/server-ecdsa.log")
# The client-certificate servers take a port of their own (printed).
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/tls/mtls_server.mojo -o "$CONF/mtls_server" >"$LOGS/mtls-build.log" 2>&1 || {
    echo "build failed (see $LOGS/mtls-build.log)"
    exit 1
}
start_mtls() { # mode log
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$CONF/mtls_server" "$1" $D/test_rsa_cert.pem $D/test_rsa_key.pem $D/client_ca_cert.pem 2 signals \
        >"$2" 2>&1 &
    echo $!
}
MTLS_PID=$(start_mtls optional "$LOGS/server-mtls.log")
trap 'kill $RSA_PID $ECDSA_PID $MTLS_PID 2>/dev/null' EXIT
sleep 1
MTLS_PORT=$(awk '/^ready/ {print $2}' "$LOGS/server-mtls.log")

rm -f "$LOGS/.failed"
echo "$SCRIPTS" | while read -r server script args; do
    [ -n "$script" ] || continue
    case $script in *"$FILTER"*) ;; *) continue ;; esac
    case $server in
    ecdsa) port=$ECDSA_PORT ;;
    mtls*) port=$MTLS_PORT ;;
    *) port=$RSA_PORT ;;
    esac
    log=$LOGS/$script-$server.log
    sigs=""
    case " $args " in *" -s CLIENT_SIGS "*)
        sigs=$CLIENT_SIGS
        args=$(echo "$args" | sed 's/ *-s CLIENT_SIGS//')
        ;;
    esac
    # shellcheck disable=SC2086
    if [ -n "$sigs" ]; then
        PYTHONPATH=$CONF/tlsfuzzer:$CONF/tlslite-ng perl -e 'alarm 900; exec @ARGV' \
            "$PY" "$CONF/tlsfuzzer/scripts/$script.py" -h 127.0.0.1 -p $port $args -s "$sigs" >"$log" 2>&1
    else
        PYTHONPATH=$CONF/tlsfuzzer:$CONF/tlslite-ng perl -e 'alarm 900; exec @ARGV' \
            "$PY" "$CONF/tlsfuzzer/scripts/$script.py" -h 127.0.0.1 -p $port $args >"$log" 2>&1
    fi
    passed=$(sed -n 's/^PASS: //p' "$log")
    if [ -z "$passed" ]; then
        echo "FAIL $script ($server): no summary (see $log)"
        echo x >>"$LOGS/.failed"
        continue
    fi
    unexpected=""
    known=0
    # Failed probes are listed after "FAILED:", one per line: <tab>'name'.
    failed=$(sed -n '/^FAILED:/,/^[^	]/p' "$log" | sed -n "s/^	[\"']\(.*\)[\"']\$/\1/p")
    IFS='
'
    for probe in $failed; do
        ok=""
        while IFS=' ' read -r name pattern; do
            [ "$name" = "$script" ] || continue
            # shellcheck disable=SC2254
            case $probe in $pattern) ok=1 ;; esac
        done <<EOF
$(grep -v '^#' "$EXPECTED")
EOF
        if [ -n "$ok" ]; then known=$((known + 1)); else unexpected="$unexpected
       $probe"; fi
    done
    unset IFS
    if [ -z "$unexpected" ]; then
        printf 'ok   %-40s %4s passed, %3s expected failures (%s)\n' "$script" "$passed" "$known" "$server"
    else
        echo "FAIL $script ($server): unexpected failures:$unexpected"
        echo x >>"$LOGS/.failed"
    fi
done
# Not a tlsfuzzer script: the server's own KeyUpdate before a key is used
# up, with tlslite-ng (from the same fetch) as the client.
case rekey in *"$FILTER"*)
    # shellcheck disable=SC2086
    if mojo build -I . $FLAGS $LINK tests/tls/bogo/shim.mojo -o "$CONF/rekey_shim" >"$LOGS/rekey-build.log" 2>&1 &&
        perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } alarm 60; exec @ARGV' \
            "$RUN_ENV PYTHONPATH=$CONF/tlslite-ng" "$PY" tests/tls/rekey_check.py \
            "$CONF/rekey_shim" $D/test_rsa_cert.pem $D/test_rsa_key.pem >"$LOGS/rekey.log" 2>&1; then
        printf 'ok   %-40s %s\n' "automatic KeyUpdate (rekey_check.py)" "$(tail -1 "$LOGS/rekey.log")"
    else
        echo "FAIL automatic KeyUpdate: see $LOGS/rekey.log"
        echo x >>"$LOGS/.failed"
    fi
    ;;
esac
# Not a tlsfuzzer script either: dummy CCSs, empty records and KeyUpdates in
# a row, taken up to 32 and refused at the 33rd, against the hello server.
case progress in *"$FILTER"*)
    if PYTHONPATH=$CONF/tlslite-ng perl -e 'alarm 120; exec @ARGV' "$PY" tests/tls/progress_check.py \
        $RSA_PORT $D/test_rsa_cert.pem >"$LOGS/progress.log" 2>&1; then
        printf 'ok   %-40s %s\n' "records without progress (progress_check.py)" "$(tail -1 "$LOGS/progress.log")"
    else
        echo "FAIL records without progress: see $LOGS/progress.log"
        echo x >>"$LOGS/.failed"
    fi
    ;;
esac
for log in "$LOGS"/server-*.log; do
    if grep -q AddressSanitizer "$log"; then
        echo "FAIL server: AddressSanitizer report in $log"
        echo x >>"$LOGS/.failed"
    fi
done
if [ -f "$LOGS/.failed" ]; then
    echo "== $(wc -l <"$LOGS/.failed" | tr -d ' ') script(s) failed"
    rm -f "$LOGS/.failed"
    exit 1
fi
echo "== all passed"
