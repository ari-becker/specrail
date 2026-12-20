#!/bin/sh
# Builds specrail for Windows on one architecture, into dist/, as a zip that
# holds the binary and its license, with a file of its SHA-256 checksum beside
# it:
#
#   tools/package-zip.sh <windows-amd64|windows-arm64>
#
# The version is the one build.zig.zon names. The binary is built for the
# baseline CPU of its architecture, and needs no library that Windows does not
# have. It is not signed. Zig cross-compiles, so this builds either anywhere
# there is a shell; the Release workflow builds both on Linux, and installs
# each with winget on the Windows it is for, to try it. This needs zip, and
# sha256sum or shasum.
set -eu

usage="usage: tools/package-zip.sh <windows-amd64|windows-arm64>"
case ${1:-} in
windows-amd64) target=x86_64-windows ;;
windows-arm64) target=aarch64-windows ;;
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

zig build -Doptimize=ReleaseSafe -Dtarget="$target" -Dcpu=baseline --prefix "$work/build"
mkdir -p dist
# zip adds to an archive that is there already.
rm -f "dist/$name.zip"
# The files are at the top of the zip: Explorer extracts one into a directory
# of its name. -X leaves out who built them, and -j where.
zip -q -X -j "dist/$name.zip" "$work/build/bin/specrail.exe" LICENSE
if command -v sha256sum >/dev/null; then
  (cd dist && sha256sum "$name.zip" >"$name.zip.sha256")
else
  (cd dist && shasum -a 256 "$name.zip" >"$name.zip.sha256")
fi
echo "dist/$name.zip"
