#!/bin/sh
# TLS 1.3 interop: examples/hello_server.mojo over TLS against real clients:
# OpenSSL's s_client and AWS-LC's bssl (both from the pixi environment) and
# curl (the system's, if present). Each check verifies the certificate and
# host name and needs "Hello, World!" back; some also check the negotiated
# group, suite, signature or ALPN, that a client is refused, or that a
# session resumes from its ticket without the certificate.
#
#   pixi run tls-interop            # normal build
#   ASAN=1 pixi run tls-interop     # server built with AddressSanitizer
#
# Test certificates: tests/tls/data (self-signed for example.test).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
BIN=${CONDA_PREFIX:?run through pixi}/bin
OPENSSL=$BIN/openssl
BSSL=$BIN/aws-lc-bssl
D=tests/tls/data
PORT=${TLS_PORT:-18443}
OUT=build/tls-interop
mkdir -p "$OUT"
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
RUN_ENV=""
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
else
    FLAGS=""
fi
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK examples/hello_server.mojo -o "$OUT/hello_server" >"$OUT/build.log" 2>&1 || {
    echo "build failed (see $OUT/build.log)"
    exit 1
}

REQUEST='GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n'
pass=0
fail=0
SERVER=""

start_server() { # cert key
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$OUT/hello_server" "$PORT" 2 "$1" "$2" >"$OUT/server.log" 2>&1 &
    SERVER=$!
    sleep 1
}

stop_server() {
    kill "$SERVER" 2>/dev/null
    wait "$SERVER" 2>/dev/null
    if grep -q "AddressSanitizer" "$OUT/server.log"; then
        echo "FAIL server: AddressSanitizer report in $OUT/server.log"
        fail=$((fail + 1))
    fi
}

# $OUTPUT goes through printf, never echo: s_client dumps the session ticket in
# hex with its bytes as text beside it, sh's echo reads backslash escapes, and a
# "\c" among those bytes (one ticket in a few hundred has one) ends the output
# there, before the response.
check() { # name, then the patterns the output must contain; reads $OUTPUT
    name=$1
    shift
    missing=""
    for pattern in "$@"; do
        printf '%s\n' "$OUTPUT" | grep -q -- "$pattern" || missing="$missing [$pattern]"
    done
    if [ -z "$missing" ]; then
        echo "ok   $name"
        pass=$((pass + 1))
    else
        echo "FAIL $name: missing$missing"
        printf '%s\n' "$OUTPUT" | sed 's/^/       /' | tail -15
        fail=$((fail + 1))
    fi
}

without() { # name, pattern the output must not contain, then patterns it must
    if printf '%s\n' "$OUTPUT" | grep -q -- "$2"; then
        echo "FAIL $1: found [$2]"
        fail=$((fail + 1))
    else
        name=$1
        shift 2
        check "$name" "$@"
    fi
}

refused() { # name, then the patterns the output must contain; no response allowed
    if printf '%s\n' "$OUTPUT" | grep -q "Hello, World!"; then
        echo "FAIL $1: got a response"
        fail=$((fail + 1))
    else
        check "$@"
    fi
}

s_client() { # extra s_client options; cert file in $CA
    # shellcheck disable=SC2059
    OUTPUT=$(printf "$REQUEST" | perl -e 'alarm 15; exec @ARGV' "$OPENSSL" s_client -connect "127.0.0.1:$PORT" \
        -servername example.test -CAfile "$CA" -verify_return_error -verify_hostname example.test \
        -ign_eof "$@" 2>&1)
}

for KEY in ecdsa rsa; do
    CA=$D/test_${KEY}_cert.pem
    start_server "$CA" "$D/test_${KEY}_key.pem"
    if [ "$KEY" = ecdsa ]; then SIG=ecdsa_secp256r1_sha256; else SIG=rsa_pss_rsae_sha256; fi
    s_client -tls1_3 -alpn http/1.1
    check "$KEY: openssl, defaults" "Hello, World!" "Verify return code: 0" "Negotiated TLS1.3 group: X25519MLKEM768" "ALPN protocol: http/1.1" "Peer signature type: $SIG"
    s_client -tls1_3 -groups X25519
    check "$KEY: openssl, X25519 only" "Hello, World!" "Peer Temp Key: X25519, 253 bits"
    for SUITE in TLS_AES_128_GCM_SHA256 TLS_AES_256_GCM_SHA384 TLS_CHACHA20_POLY1305_SHA256; do
        s_client -tls1_3 -ciphersuites "$SUITE"
        check "$KEY: openssl, $SUITE" "Hello, World!" "Cipher is $SUITE"
    done
    s_client -tls1_3 -groups P-256
    check "$KEY: openssl, P-256 only" "Hello, World!" "Peer Temp Key: ECDH, prime256v1, 256 bits"
    # Only a P-384 key share (a group we don't use): HelloRetryRequest
    # (an 88-byte ServerHello with OpenSSL's 32-byte session id).
    s_client -tls1_3 -groups P-384:X25519 -msg
    check "$KEY: openssl, HelloRetryRequest to X25519" "Hello, World!" "Handshake \[length 0058\], ServerHello" "Peer Temp Key: X25519, 253 bits"
    s_client -tls1_3 -groups P-384:P-256 -msg
    check "$KEY: openssl, HelloRetryRequest to P-256" "Hello, World!" "Handshake \[length 0058\], ServerHello" "Peer Temp Key: ECDH, prime256v1, 256 bits"
    s_client -tls1_3 -groups P-384:X25519MLKEM768 -msg
    check "$KEY: openssl, HelloRetryRequest to X25519MLKEM768" "Hello, World!" "Handshake \[length 0058\], ServerHello" "Negotiated TLS1.3 group: X25519MLKEM768"
    s_client -tls1_2
    refused "$KEY: openssl, TLS 1.2 only, refused" "alert protocol version"
    s_client -tls1_3 -groups P-384:P-521
    refused "$KEY: openssl, P-384 and P-521 only (unsupported), refused" "alert handshake failure"
    # shellcheck disable=SC2059
    OUTPUT=$(printf "$REQUEST" | perl -e 'alarm 15; exec @ARGV' "$BSSL" client -connect "127.0.0.1:$PORT" \
        -server-name example.test -alpn-protos http/1.1 -root-certs "$CA" 2>&1)
    check "$KEY: bssl" "Hello, World!" "Version: TLSv1.3" "ECDHE group: X25519MLKEM768" "ALPN protocol: http/1.1"
    # shellcheck disable=SC2059
    OUTPUT=$(printf "$REQUEST" | perl -e 'alarm 15; exec @ARGV' "$BSSL" client -connect "127.0.0.1:$PORT" \
        -server-name example.test -curves P-256 -root-certs "$CA" 2>&1)
    check "$KEY: bssl, P-256" "Hello, World!" "ECDHE group: P-256"
    # Resumption: a ticket from one connection, then a handshake without
    # the certificate (the server runs two workers; either may take each).
    SESSION=$OUT/session.pem
    for SUITE in TLS_AES_128_GCM_SHA256 TLS_AES_256_GCM_SHA384; do
        rm -f "$SESSION"
        s_client -tls1_3 -ciphersuites "$SUITE" -sess_out "$SESSION"
        s_client -tls1_3 -ciphersuites "$SUITE" -sess_in "$SESSION" -msg
        without "$KEY: openssl, resumption, $SUITE" "\], Certificate$" "Hello, World!" "Reused, TLSv1.3" "NewSessionTicket"
    done
    rm -f "$SESSION"
    s_client -tls1_3 -sess_out "$SESSION"
    s_client -tls1_3 -groups P-384:X25519 -sess_in "$SESSION" -msg
    without "$KEY: openssl, resumption after HelloRetryRequest" "\], Certificate$" "Hello, World!" "Reused, TLSv1.3" "Handshake \[length 0058\], ServerHello"
    # A ticket for a suite the client no longer offers: a full handshake.
    rm -f "$SESSION"
    s_client -tls1_3 -ciphersuites TLS_AES_256_GCM_SHA384 -sess_out "$SESSION"
    s_client -tls1_3 -ciphersuites TLS_AES_128_GCM_SHA256 -sess_in "$SESSION" -msg
    check "$KEY: openssl, unusable ticket, full handshake" "Hello, World!" "New, TLSv1.3" "\], Certificate$"
    rm -f "$OUT/bssl.session"
    # shellcheck disable=SC2059
    printf "$REQUEST" | perl -e 'alarm 15; exec @ARGV' "$BSSL" client -connect "127.0.0.1:$PORT" \
        -server-name example.test -root-certs "$CA" -session-out "$OUT/bssl.session" >/dev/null 2>&1
    # shellcheck disable=SC2059
    OUTPUT=$(printf "$REQUEST" | perl -e 'alarm 15; exec @ARGV' "$BSSL" client -connect "127.0.0.1:$PORT" \
        -server-name example.test -root-certs "$CA" -session-in "$OUT/bssl.session" 2>&1)
    check "$KEY: bssl, resumption" "Hello, World!" "Resumed session: yes"
    if command -v curl >/dev/null 2>&1; then
        OUTPUT=$(perl -e 'alarm 15; exec @ARGV' curl -sS --cacert "$CA" --resolve "example.test:$PORT:127.0.0.1" \
            -w '\n[%{http_code} verify=%{ssl_verify_result}]' "https://example.test:$PORT/" 2>&1)
        check "$KEY: curl ($(curl --version | head -1 | cut -d' ' -f1-2))" "Hello, World!" "\[200 verify=0\]"
    fi
    stop_server
done
echo "== $pass passed, $fail failed"
[ $fail -eq 0 ]
