#!/bin/sh
# Builds specrail for one platform, into dist/, as a tarball of a directory
# that holds the binary and its license, with a file of its SHA-256 checksum
# beside it:
#
#   tools/package-tarball.sh <macos-arm64|linux-amd64|linux-arm64>
#
# The version is the one build.zig.zon names. The binary is built for the
# baseline CPU of its architecture, so it runs on any Apple silicon Mac, or
# on any Linux machine of that architecture: it is static, and needs no libc.
# The macOS binary is not signed or notarized. Zig cross-compiles, so this
# builds any of them anywhere; the Release workflow runs each on the platform
# it is for, to try it. This needs tar, and sha256sum or shasum.
set -eu

usage="usage: tools/package-tarball.sh <macos-arm64|linux-amd64|linux-arm64>"
case ${1:-} in
macos-arm64) target=aarch64-macos ;;
linux-amd64) target=x86_64-linux ;;
linux-arm64) target=aarch64-linux ;;
*)
  echo "$usage" >&2
  exit 2
  ;;
esac
platform=$1

cd "$(dirname "$0")/.."
version=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)
name=specrail-$version-$platform
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM

# The tarball holds its files with these permissions, whatever the umask.
umask 022
zig build -Doptimize=ReleaseSafe -Dtarget="$target" -Dcpu=baseline --prefix "$work/build"
mkdir "$work/$name"
install -m 0755 "$work/build/bin/specrail" "$work/$name/specrail"
install -m 0644 LICENSE "$work/$name/LICENSE"

# The files belong to root, not to whoever built them. GNU tar, which Linux
# has, and bsdtar, which macOS has, name that differently.
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
  owner="--owner=0 --group=0"
else
  owner="--uid 0 --gid 0"
fi
mkdir -p dist
# shellcheck disable=SC2086 # $owner is two options.
tar -C "$work" $owner --numeric-owner -czf "dist/$name.tar.gz" "$name"
if command -v sha256sum >/dev/null; then
  (cd dist && sha256sum "$name.tar.gz" >"$name.tar.gz.sha256")
else
  (cd dist && shasum -a 256 "$name.tar.gz" >"$name.tar.gz.sha256")
fi
echo "dist/$name.tar.gz"
