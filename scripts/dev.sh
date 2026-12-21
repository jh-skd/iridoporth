#!/usr/bin/env sh
# Local backend dev runner (evolves to dual-process once web/ is added).
# Uses exec so Ctrl+C (SIGINT) hits the server process directly for clean shutdown.
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"

if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

if [ -z "${IRIDOPORTH_STATIC_DIR+x}" ] && [ ! -d ./web/dist ]; then
  export IRIDOPORTH_STATIC_DIR=""
fi

zig build
exec ./zig-out/bin/iridoporth
