# mojo-http's server for the QUIC Interop Runner, built from the repository's root:
#   git archive --format=tar -o tests/quic/interop/mojo-http.tar HEAD
#   cp build/toolchain/dist/mojo-http-toolchain-*.tar.xz tests/quic/interop/
#   docker build -t mojo-http-interop tests/quic/interop
# It takes the simulator's endpoint setup from the image the runner's endpoints
# start from, then installs the pinned toolchain as bench/httparena/Dockerfile does.
FROM martenseemann/quic-network-simulator-endpoint:latest AS endpoint

FROM ubuntu:24.04
ARG PIXI_VERSION=0.62.2
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl build-essential \
        ethtool iproute2 net-tools \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://github.com/prefix-dev/pixi/releases/download/v${PIXI_VERSION}/pixi-$(uname -m)-unknown-linux-musl.tar.gz" \
    | tar -xz -C /usr/local/bin pixi
WORKDIR /src
COPY mojo-http.tar /tmp/mojo-http.tar
RUN tar -xf /tmp/mojo-http.tar -C /src && rm /tmp/mojo-http.tar && pixi install --locked
# The compiler: this project's toolchain, from the archive that the source's
# toolchain/dist.lock.json pins for this platform.
COPY mojo-http-toolchain-*.tar.xz /src/build/toolchain/dist/
RUN pixi run toolchain-install
RUN pixi run mojo build -I /src \
        -Xlinker -L/src/.pixi/envs/default/lib -Xlinker -lcrypto-awslc \
        -Xlinker -rpath -Xlinker /src/.pixi/envs/default/lib \
        /src/tests/quic/interop_server.mojo -o /usr/local/bin/interop_server
COPY --from=endpoint /setup.sh /setup.sh
COPY run_endpoint.sh /run_endpoint.sh
ENTRYPOINT ["/run_endpoint.sh"]
