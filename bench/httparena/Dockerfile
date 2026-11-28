# mojo-http's HttpArena entry. The build context (frameworks/mojo-http in an
# HttpArena checkout, staged by bench/httparena/prepare.sh) holds this file,
# entrypoint.sh, server.mojo, mojo-http.tar (`git archive` of the commit
# measured) and the archives of the toolchain that commit pins. Pixi installs
# AWS-LC from pixi.lock, toolchain/dist.py the compiler (Mojo 1.2.0 with this
# project's patches); the server is built for the machine it runs on.
FROM ubuntu:24.04
ARG PIXI_VERSION=0.62.2
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl build-essential \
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
COPY server.mojo fortunes.html /src/arena/
RUN pixi run mojo build -I /src \
        -Xlinker -L/src/.pixi/envs/default/lib -Xlinker -lcrypto-awslc \
        -Xlinker -rpath -Xlinker /src/.pixi/envs/default/lib \
        /src/arena/server.mojo -o /usr/local/bin/arena-server
# After the build, so changing how it's started doesn't rebuild it.
COPY entrypoint.sh /src/arena/
EXPOSE 8080 8081 8443
CMD ["bash", "/src/arena/entrypoint.sh"]
