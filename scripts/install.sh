#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
release_base=https://github.com/Po1ynomial/curtain.nvim/releases/download
dest="$root/bin/curtain-service"

# Stage on the same filesystem so the final rename is atomic.
mkdir -p "$root/bin"
tmp=$(mktemp -d "$root/bin/.install.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM HUP

install_binary() {
  mv -f "$1" "$dest"
  printf 'curtain: installed %s (%s)\n' "$dest" "$2"
}

build_from_source() {
  if ! command -v cargo >/dev/null 2>&1; then
    printf 'curtain: %s, and cargo was not found on PATH.\n' "$1" >&2
    printf 'curtain: install Rust 1.92+ or set opts.service to an existing binary.\n' >&2
    exit 1
  fi
  printf 'curtain: %s; building from source with cargo...\n' "$1" >&2
  target_dir="$root/service/target"
  cargo build --manifest-path "$root/service/Cargo.toml" --release --locked --target-dir "$target_dir"
  cp "$target_dir/release/curtain-service" "$tmp/source"
  chmod 0755 "$tmp/source"
  install_binary "$tmp/source" source
  exit 0
}

if [ "${CURTAIN_BUILD_FROM_SOURCE:-}" = 1 ]; then
  build_from_source 'CURTAIN_BUILD_FROM_SOURCE=1'
fi

if [ ! -e "$root/.git" ] || ! command -v git >/dev/null 2>&1; then
  build_from_source 'cannot determine release without a Git checkout'
fi
tag=$(git -C "$root" describe --tags --exact-match --match 'v*' 2>/dev/null) ||
  build_from_source 'not on a release tag'

platform="$(uname -s)/$(uname -m)"
case "$platform" in
Darwin/arm64 | Darwin/aarch64) target=aarch64-apple-darwin ;;
Darwin/x86_64) target=x86_64-apple-darwin ;;
Linux/aarch64 | Linux/arm64) target=aarch64-unknown-linux-gnu ;;
Linux/x86_64 | Linux/amd64) target=x86_64-unknown-linux-gnu ;;
*) build_from_source "no prebuilt binary for $platform" ;;
esac

download() {
  curl -fsSL --retry 3 "$release_base/$tag/$1" -o "$tmp/$1" ||
    build_from_source "could not download $1 from release $tag"
}

command -v tar >/dev/null 2>&1 || build_from_source 'tar is required to unpack prebuilt binaries'
archive="curtain-service-$target.tar.gz"
download SHA256SUMS
expected=$(awk -v name="$archive" '$2 == name || $2 == "*" name { print $1; exit }' "$tmp/SHA256SUMS")
if [ -z "$expected" ]; then
  build_from_source "release $tag does not include $archive"
fi

printf 'curtain: downloading %s (%s)...\n' "$archive" "$tag"
download "$archive"
if command -v sha256sum >/dev/null 2>&1; then
  digest=$(sha256sum "$tmp/$archive")
elif command -v shasum >/dev/null 2>&1; then
  digest=$(shasum -a 256 "$tmp/$archive")
else
  build_from_source 'sha256sum or shasum is required to verify prebuilt binaries'
fi

actual=${digest%% *}
if [ "$actual" != "$expected" ]; then
  printf 'curtain: checksum mismatch for %s (expected %s, got %s)\n' "$archive" "$expected" "$actual" >&2
  exit 1
fi

tar -xzf "$tmp/$archive" -C "$tmp" curtain-service
if [ ! -f "$tmp/curtain-service" ] || [ -L "$tmp/curtain-service" ]; then
  printf 'curtain: expected a regular file named curtain-service in %s\n' "$archive" >&2
  exit 1
fi
chmod 0755 "$tmp/curtain-service"
if ! "$tmp/curtain-service" --version >/dev/null 2>&1; then
  build_from_source "prebuilt binary ($target) is not compatible with this system"
fi
install_binary "$tmp/curtain-service" "$tag"
