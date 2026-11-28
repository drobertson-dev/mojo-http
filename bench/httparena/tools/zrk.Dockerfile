# HttpArena's zrk image (its docker/zrk.Dockerfile) for either architecture:
# the same pinned zrk 2.3.0 release, which publishes x86-64 and AArch64 Linux
# binaries, each checked against its SHA-256 from the release's SHA256SUMS.txt.
# HttpArena's own file fetches only the x86-64 one. zrk paces the fixed-rate
# profiles (8gbit, latency-1m, latency-10k, latency-500k-8cpu).
#
#   docker build -t zrk:local -f bench/httparena/tools/zrk.Dockerfile bench/httparena/tools
FROM ubuntu:24.04 AS build
ARG ZRK_VERSION=2.3.0
ARG ZRK_SHA256_X86_64=ab6f1c1ce34ce73f52afd106419d15e5c494bd1cedd475afa56babb85b09a816
ARG ZRK_SHA256_AARCH64=361f2632e3cee672cf6a8676438c9fa93e8a5702a0007bacc266861767bab213
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl && rm -rf /var/lib/apt/lists/*
WORKDIR /build
RUN arch=$(uname -m) && \
    case "$arch" in \
        x86_64) sum=$ZRK_SHA256_X86_64 ;; \
        aarch64) sum=$ZRK_SHA256_AARCH64 ;; \
        *) echo "no zrk release for $arch" >&2; exit 1 ;; \
    esac && \
    curl -fsSL -o zrk.tar.gz \
        "https://github.com/zoxy-io/zrk/releases/download/v${ZRK_VERSION}/zrk-${ZRK_VERSION}-${arch}-linux.tar.gz" && \
    echo "${sum}  zrk.tar.gz" | sha256sum -c - && \
    tar xzf zrk.tar.gz && chmod +x zrk

FROM ubuntu:24.04
# zrk links statically, so nothing but the binary is needed at runtime.
COPY --from=build /build/zrk /usr/local/bin/zrk
ENTRYPOINT ["zrk"]
