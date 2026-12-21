# Backend-only Dockerfile for v0.1.0 (evolves to multi-stage frontend+backend once web/ is added).
FROM --platform=$BUILDPLATFORM alpine:3.21 AS builder

ARG ZIG_VERSION=0.17.1
ARG BUILDARCH
ARG TARGETARCH

RUN apk add --no-cache curl tar xz

RUN case "${BUILDARCH}" in \
      amd64) ZIG_HOST_ARCH="x86_64" ;; \
      arm64) ZIG_HOST_ARCH="aarch64" ;; \
      *) echo "Unsupported BUILDARCH: ${BUILDARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${ZIG_HOST_ARCH}-linux-${ZIG_VERSION}.tar.xz" -o /tmp/zig.tar.xz \
    && mkdir -p /opt/zig \
    && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 \
    && rm /tmp/zig.tar.xz

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY pkg/ pkg/
COPY server/ server/

RUN case "${TARGETARCH}" in \
      amd64) ZIG_TARGET_ARCH="x86_64" ;; \
      arm64) ZIG_TARGET_ARCH="aarch64" ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && /opt/zig/zig build -Dtarget="${ZIG_TARGET_ARCH}-linux-musl" -Doptimize=ReleaseSafe \
    && mkdir -p /out/srv/www /out/data

FROM scratch

COPY --from=builder /src/zig-out/bin/iridoporth /iridoporth
COPY --from=builder --chown=65532:65532 /out/srv/www /srv/www
COPY --from=builder --chown=65532:65532 /out/data /data

ENV IRIDOPORTH_ADDR=0.0.0.0:8080
ENV IRIDOPORTH_STATIC_DIR=/srv/www
ENV IRIDOPORTH_MAX_CONNS=64
ENV IRIDOPORTH_LOG_LEVEL=info

USER 65532:65532
EXPOSE 8080

ENTRYPOINT ["/iridoporth"]
