#!/bin/sh
# Prints the Homebrew formula that installs the macOS tarball
# tools/package-macos.sh built into dist/, as the release of its version
# serves it:
#
#   tools/homebrew-formula.sh >specrail.rb
#
# The version is the one build.zig.zon names, and the checksum is the one in
# the file beside the tarball. The Release workflow tries the formula, and
# pushes it to the tap ari-becker/homebrew-specrail once the release is out.
set -eu

fail() {
  echo "tools/homebrew-formula.sh: $*" >&2
  exit 1
}

if [ $# -ne 0 ]; then
  echo "usage: tools/homebrew-formula.sh" >&2
  exit 2
fi

cd "$(dirname "$0")/.."
version=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)
name=specrail-$version-macos-arm64.tar.gz
sum=dist/$name.sha256
[ -f "$sum" ] || fail "there is no $sum: run tools/package-macos.sh first"

# shasum writes the checksum, then the file's name.
read -r sha256 file <"$sum" || fail "$sum is empty"
[ "$file" = "$name" ] || fail "$sum is the checksum of $file, not of $name"
case $sha256 in
*[!0-9a-f]*) fail "$sum does not hold a SHA-256 checksum" ;;
esac
[ ${#sha256} -eq 64 ] || fail "$sum does not hold a SHA-256 checksum"

cat <<EOF
class Specrail < Formula
  desc "Keeps natural-language specs linked to the tests that prove them"
  homepage "https://github.com/ari-becker/specrail"
  url "https://github.com/ari-becker/specrail/releases/download/v$version/$name"
  sha256 "$sha256"
  license "AGPL-3.0-only"

  depends_on arch: :arm64
  depends_on :macos

  def install
    bin.install "specrail"
  end

  test do
    assert_equal version.to_s, shell_output("#{bin}/specrail --version").strip
    system "git", "init", "--quiet"
    system bin/"specrail", "init"
    system bin/"specrail", "check"
  end
end
EOF
