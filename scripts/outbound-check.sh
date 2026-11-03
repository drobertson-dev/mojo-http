#!/bin/sh
# The outbound client against mojo-native-http's wire harness
# (tests/client/outbound_check.py): builds tests/client/client_driver.mojo
# and borrow_driver.mojo, the harness's OpenSSL server
# (tests/client/openssl_server.c, against the pixi environment's OpenSSL) and
# examples/outbound_app.mojo, then runs every case, HTTPS included.
# Arguments go to the harness:
#   pixi run outbound-check               # local servers only
#   pixi run outbound-check --external    # also www.google.com and aws.amazon.com
set -eu
: "${CONDA_PREFIX:?run through pixi}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
mkdir -p "$ROOT/build"
cd "$ROOT"
mojo build -I . $LINK tests/client/client_driver.mojo -o build/client_driver
mojo build -I . $LINK tests/client/borrow_driver.mojo -o build/borrow_driver
mojo build -I . $LINK examples/outbound_app.mojo -o build/outbound_app
cc -std=c11 -Wall -Wextra -Werror -I "$CONDA_PREFIX/include" tests/client/openssl_server.c \
    -L "$CONDA_PREFIX/lib" "-Wl,-rpath,$CONDA_PREFIX/lib" -lssl -lcrypto -o build/openssl_server
exec uv run --no-project --with cryptography python3 tests/client/outbound_check.py build/client_driver \
    --out build/outbound --openssl-server build/openssl_server --app-binary build/outbound_app \
    --borrow-binary build/borrow_driver "$@"
