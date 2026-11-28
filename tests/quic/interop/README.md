# The QUIC Interop Runner

[quic-interop-runner](https://github.com/quic-interop/quic-interop-runner) runs test
cases between QUIC implementations in Docker, through a network simulator: other
implementations' clients against this server, with loss, corruption, long RTTs and
rebinding NATs, each result checked from packet captures.

This directory is this server's way in: `Dockerfile` builds `tests/quic/interop_server.mojo`
into an image, and `run_endpoint.sh` starts it for each `TESTCASE`, exiting 127 for what
it doesn't do. `pixi run quic-check` runs the same program without Docker, against aioquic.

To run it, from a checkout of the runner (it needs Wireshark 4.5 or newer on the host):

    git -C <mojo-http> archive --format=tar -o tests/quic/interop/mojo-http.tar HEAD
    docker build -t mojo-http-interop <mojo-http>/tests/quic/interop

then add `"mojo-http": {"image": "mojo-http-interop", "url": "", "role": "server"}` to
its `implementations_quic.json`, and:

    python3 run.py -s mojo-http -c quic-go,ngtcp2,quiche,neqo

A server's own log is in `logs/<server>_<client>/<testcase>/server/`.
