# Backend-only Dockerfile for v0.1.0 (evolves to multi-stage frontend+backend once web/ is added).
FROM --platform=$BUILDPLATFORM docker.io/library/alpine:3.25 AS builder

ARG ZIG_VERSION=0.17.1
ARG BUILDARCH
ARG TARGETARCH

RUN apk add --no-cache curl minisign tar xz

COPY scripts/fetch-zig.sh /tmp/fetch-zig.sh
RUN case "${BUILDARCH}" in \
      amd64) ZIG_HOST_ARCH="x86_64" ;; \
      arm64) ZIG_HOST_ARCH="aarch64" ;; \
      *) echo "Unsupported BUILDARCH: ${BUILDARCH}" >&2; exit 1 ;; \
    esac \
    && sh /tmp/fetch-zig.sh "${ZIG_VERSION}" "${ZIG_HOST_ARCH}" /opt/zig iridoporth-docker \
    && rm -f /tmp/fetch-zig.sh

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
    && mkdir -p /out/srv/www /out/data && chmod 0755 /out/srv/www /out/data

FROM scratch

COPY --from=builder /src/zig-out/bin/iridoporth /iridoporth
COPY --from=builder /out/srv/www /srv/www
COPY --from=builder /out/data /data

ENV IRIDOPORTH_ADDR=0.0.0.0:8080
ENV IRIDOPORTH_STATIC_DIR=/srv/www
ENV IRIDOPORTH_MAX_CONNS=64
ENV IRIDOPORTH_LOG_LEVEL=info

USER 65532:65532
EXPOSE 8080

ENTRYPOINT ["/iridoporth"]
