# mojo-http's HttpArena entry: the server in this directory (server.mojo,
# an application on mojo-http's Router) built against mojo-http at the commit
# pinned below, by the compiler that commit pins: Mojo 1.2.0 with mojo-http's
# patches, which `pixi run toolchain-install` downloads from the project's
# release and holds to its SHA-256. The server is built for the machine the
# image is built on, as mojo-http's own shipped builds are: every function
# on a 64-byte boundary (docs/BUILDING.md in the repository).
FROM ubuntu:24.04
ARG PIXI_VERSION=0.62.2
ARG MOJO_HTTP_REPO=https://github.com/drobertson-dev/mojo-http
ARG MOJO_HTTP_COMMIT=0eb50bba6db4ee2d7953bb3675a0c0a9c3d0ce8c
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl git build-essential \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://github.com/prefix-dev/pixi/releases/download/v${PIXI_VERSION}/pixi-$(uname -m)-unknown-linux-musl.tar.gz" \
    | tar -xz -C /usr/local/bin pixi
WORKDIR /src
# The library, by its commit's hash (git checks what it fetched against it),
# and what its lock file names: AWS-LC, for the TLS primitives.
RUN git init -q . \
    && git fetch -q --depth 1 "$MOJO_HTTP_REPO" "$MOJO_HTTP_COMMIT" \
    && git checkout -q FETCH_HEAD \
    && pixi install --locked
RUN pixi run toolchain-install
COPY server.mojo fortunes.html /src/arena/
RUN pixi run mojo build --align-functions=64 -D MOJO_HTTP_AWSLC_SHA1=1 -I /src \
        -Xlinker -L/src/.pixi/envs/default/lib -Xlinker -lcrypto-awslc \
        -Xlinker -rpath -Xlinker /src/.pixi/envs/default/lib \
        /src/arena/server.mojo -o /usr/local/bin/arena-server
# After the build, so changing how it's started doesn't rebuild it.
COPY entrypoint.sh /src/arena/
ENV MOJO_HTTP_DELAY_ACK=1
EXPOSE 8080 8081 8082 8443
CMD ["bash", "/src/arena/entrypoint.sh"]
