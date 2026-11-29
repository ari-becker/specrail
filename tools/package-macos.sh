#!/bin/sh
# Builds specrail for macOS on Apple silicon, into dist/, as a tarball of a
# directory that holds the binary and its license, with a file of its SHA-256
# checksum beside it:
#
#   tools/package-macos.sh
#
# The version is the one build.zig.zon names. The binary is built for the
# baseline arm64 CPU, so it runs on any Apple silicon Mac. It is not signed or
# notarized. This needs tar and shasum, which macOS has; the Release workflow
# runs it on a macOS runner, and it runs the same way by hand.
set -eu

if [ $# -ne 0 ]; then
  echo "usage: tools/package-macos.sh" >&2
  exit 2
fi

cd "$(dirname "$0")/.."
version=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)
name=specrail-$version-macos-arm64
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM

# The tarball holds its files with these permissions, whatever the umask.
umask 022
zig build -Doptimize=ReleaseSafe -Dtarget=aarch64-macos -Dcpu=baseline --prefix "$work/build"
mkdir "$work/$name"
install -m 0755 "$work/build/bin/specrail" "$work/$name/specrail"
install -m 0644 LICENSE "$work/$name/LICENSE"

mkdir -p dist
# bsdtar, which macOS has: the files belong to root, not to whoever built them.
tar -C "$work" --uid 0 --gid 0 --numeric-owner -czf "dist/$name.tar.gz" "$name"
(cd dist && shasum -a 256 "$name.tar.gz" >"$name.tar.gz.sha256")
echo "dist/$name.tar.gz"
