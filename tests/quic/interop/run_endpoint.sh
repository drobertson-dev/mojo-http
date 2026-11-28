#!/bin/bash
# The QUIC Interop Runner's way in: it says what to do through ROLE and TESTCASE,
# and a test case we don't do exits 127. Only a server here.
/setup.sh
if [ "$ROLE" != server ]; then
    exit 127
fi
WORKERS=${INTEROP_WORKERS:-1}
case "$TESTCASE" in
    handshake | transfer | chacha20 | resumption | multiconnect | v2) MODE=hq ;;
    retry) MODE=retry ;;
    http3) MODE=h3 ;;
    *) exit 127 ;;
esac
exec interop_server "$MODE" 443 /www /certs/cert.pem /certs/priv.key "$WORKERS"
