ARG BUN_VERSION=1.4.5
ARG ZIG_VERSION=0.17.1

FROM --platform=$BUILDPLATFORM docker.io/oven/bun:${BUN_VERSION}-slim AS web-builder
WORKDIR /web
COPY web/package.json web/bun.lock ./
RUN bun install --frozen-lockfile
COPY web/ ./
RUN for f in src/assets/skies/*.webp; do \
      if head -n1 "$f" | grep -qx 'version https://git-lfs.github.com/spec/v1'; then \
        echo "ERROR: $f is a Git LFS pointer; run 'git lfs pull' before building." >&2; \
        exit 1; \
      fi; \
    done \
    && bun run build \
    && chmod -R a+rX /web/dist

FROM --platform=$BUILDPLATFORM docker.io/library/alpine:3.25 AS server-builder
ARG ZIG_VERSION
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
    && /opt/zig/zig build build:server -Dtarget="${ZIG_TARGET_ARCH}-linux-musl" -Doptimize=ReleaseSafe \
    && mkdir -p /out/data && chmod 0755 /out/data

FROM scratch

COPY --from=server-builder /src/zig-out/bin/iridoporth /iridoporth
COPY --from=web-builder /web/dist /srv/www
COPY --from=server-builder /out/data /data

ENV IRIDOPORTH_ADDR=0.0.0.0:8080
ENV IRIDOPORTH_STATIC_DIR=/srv/www
ENV IRIDOPORTH_MAX_CONNS=64
ENV IRIDOPORTH_LOG_LEVEL=info

USER 65532:65532
EXPOSE 8080

ENTRYPOINT ["/iridoporth"]
