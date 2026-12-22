#!/usr/bin/env sh
# Fetches and verifies a Linux Zig release tarball using the official Zig
# community mirrors workflow: https://ziglang.org/download/community-mirrors/
set -eu

usage() {
  echo "Usage: $0 <version> <zig_arch> <dest_dir> [source_id]" >&2
  exit 1
}

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
  usage
fi

ZIG_VERSION=$1
ZIG_ARCH=$2
DEST_DIR=$3
SOURCE_ID=${4:-iridoporth-docker}

if [ -z "$ZIG_VERSION" ] || [ -z "$ZIG_ARCH" ] || [ -z "$DEST_DIR" ] || [ -z "$SOURCE_ID" ]; then
  usage
fi

# Official ZSF minisign public key from https://ziglang.org/download/
ZSF_PUBKEY="RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U"
MIRRORS_LIST_URL="${ZIG_MIRRORS_LIST_URL:-https://ziglang.org/download/community-mirrors.txt}"
TARBALL="zig-${ZIG_ARCH}-linux-${ZIG_VERSION}.tar.xz"

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT INT TERM

tarball_path="${tmpdir}/${TARBALL}"
sig_path="${tarball_path}.minisig"
mirrors_raw="${tmpdir}/mirrors.raw"
mirrors_shuffled="${tmpdir}/mirrors.shuffled"

shuffle_lines() {
  if command -v shuf >/dev/null 2>&1; then
    shuf
  else
    seed=$(od -An -tu4 -N4 /dev/urandom | tr -d ' \n')
    awk -v seed="$seed" '
      BEGIN { srand(seed) }
      { printf "%.16f\t%s\n", rand(), $0 }
    ' | sort -k1,1n | cut -f2-
  fi
}

verify_tarball() {
  tb=$1
  sig=$2
  expected=$3

  if ! verify_out=$(minisign -Vm "$tb" -x "$sig" -P "$ZSF_PUBKEY" 2>&1); then
    echo "fetch-zig: minisign verification failed for ${expected}: ${verify_out}" >&2
    return 1
  fi

  # Prevent downgrade/wrong-file substitution by checking the signed trusted comment's file: field.
  actual_file=$(printf '%s\n' "$verify_out" | awk -F '\t' '
    /^Trusted comment: / {
      sub(/^Trusted comment: /, "")
      for (i = 1; i <= NF; i++) {
        if (substr($i, 1, 5) == "file:") {
          print substr($i, 6)
          exit
        }
      }
    }
  ')

  if [ "$actual_file" != "$expected" ]; then
    echo "fetch-zig: trusted comment file mismatch (expected='${expected}', actual='${actual_file}')" >&2
    return 1
  fi
}

fetched=0
: > "$mirrors_shuffled"

if curl -fsSL --connect-timeout 10 --max-time 30 "$MIRRORS_LIST_URL" -o "$mirrors_raw"; then
  tr -d '\r' < "$mirrors_raw" \
    | awk '/^https:\/\// { sub(/\/+$/, ""); print }' \
    | shuffle_lines > "$mirrors_shuffled"
else
  echo "fetch-zig: warning: failed to fetch mirror list from ${MIRRORS_LIST_URL}; falling back to ziglang.org" >&2
fi

while IFS= read -r mirror; do
  [ -n "$mirror" ] || continue
  rm -f "$tarball_path" "$sig_path"

  if ! curl -fsSL --connect-timeout 10 --max-time 180 \
    "${mirror}/${TARBALL}?source=${SOURCE_ID}" -o "$tarball_path"; then
    echo "fetch-zig: warning: failed to download tarball from ${mirror}" >&2
    continue
  fi

  if ! curl -fsSL --connect-timeout 10 --max-time 30 \
    "${mirror}/${TARBALL}.minisig?source=${SOURCE_ID}" -o "$sig_path"; then
    echo "fetch-zig: warning: failed to download signature from ${mirror}" >&2
    continue
  fi

  if ! verify_tarball "$tarball_path" "$sig_path" "$TARBALL"; then
    echo "fetch-zig: warning: verification failed for download from ${mirror}" >&2
    continue
  fi

  echo "fetch-zig: verified ${TARBALL} from ${mirror}" >&2
  fetched=1
  break
done < "$mirrors_shuffled"

if [ "$fetched" -eq 0 ]; then
  fallback_base="https://ziglang.org/download/${ZIG_VERSION}"
  echo "fetch-zig: warning: no community mirror succeeded; falling back to ${fallback_base}" >&2
  rm -f "$tarball_path" "$sig_path"

  curl -fsSL --connect-timeout 10 --max-time 180 \
    "${fallback_base}/${TARBALL}" -o "$tarball_path"
  curl -fsSL --connect-timeout 10 --max-time 30 \
    "${fallback_base}/${TARBALL}.minisig" -o "$sig_path"
  verify_tarball "$tarball_path" "$sig_path" "$TARBALL"
  echo "fetch-zig: verified ${TARBALL} from ${fallback_base}" >&2
fi

mkdir -p "$DEST_DIR"
tar -xJf "$tarball_path" -C "$DEST_DIR" --strip-components=1
