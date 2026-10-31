# syntax=docker/dockerfile:1
# A container image for a mojo-http application: by default
# examples/app_server.mojo. Linux ARM64 or x86-64, whichever the builder runs.
#
#   docker build -t mojo-http-app .
#   docker build --build-arg APP=examples/hello_server.mojo -t hello .
#   docker run --rm --init -p 8080:8080 mojo-http-app
#
# The build stage installs the pinned toolchain with Pixi and builds APP. The
# runtime stage holds only the binary, the shared libraries it loads from the
# Pixi environment, and examples/public (app_server's files). `docker stop`
# sends SIGTERM, which `serve` turns into a graceful drain; see
# docs/DEPLOYING.md, also for why `--init` is worth passing.

FROM ubuntu:24.04 AS build
ARG PIXI_VERSION=v0.62.2
ARG APP=examples/app_server.mojo
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://pixi.sh/install.sh | PIXI_VERSION=$PIXI_VERSION PIXI_HOME=/usr/local bash
WORKDIR /src
COPY pixi.toml pixi.lock LICENSE ./
RUN pixi install --locked
COPY . .
RUN mkdir -p /out/lib \
    && pixi run sh -c 'mojo build -I . -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc \
        -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib "$APP" -o /out/server' \
    && ldd /out/server | awk '$3 ~ /^\/src\/\.pixi\// { print $3 }' | xargs -r cp -L -t /out/lib/

FROM ubuntu:24.04
COPY --from=build /out/server /app/server
COPY --from=build /out/lib /app/lib
COPY examples/public /app/examples/public
WORKDIR /app
ENV LD_LIBRARY_PATH=/app/lib
USER nobody
EXPOSE 8080
# One worker per CPU the container may use; `exec` keeps the server PID 1,
# so it receives `docker stop`'s SIGTERM itself.
CMD ["sh", "-c", "exec /app/server 8080 $(nproc)"]
