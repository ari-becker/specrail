#!/bin/sh
# Prints the Homebrew formula that installs the tarballs
# tools/package-tarball.sh built into dist/, for macOS on Apple silicon and
# for Linux on amd64 and arm64, as the release of their version serves them:
#
#   tools/homebrew-formula.sh >specrail.rb
#
# The version is the one build.zig.zon names, and each checksum is the one in
# the file beside its tarball. The Release workflow tries the formula on each
# platform, and pushes it to the tap ari-becker/homebrew-specrail once the
# release is out.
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
releases=https://github.com/ari-becker/specrail/releases/download/v$version

# Prints the checksum of the tarball for the platform $1.
checksum() {
  name=specrail-$version-$1.tar.gz
  sum=dist/$name.sha256
  [ -f "$sum" ] || fail "there is no $sum: run tools/package-tarball.sh $1 first"
  # sha256sum and shasum write the checksum, then the file's name.
  read -r sha256 file <"$sum" || fail "$sum is empty"
  [ "$file" = "$name" ] || fail "$sum is the checksum of $file, not of $name"
  case $sha256 in
  *[!0-9a-f]*) fail "$sum does not hold a SHA-256 checksum" ;;
  esac
  [ ${#sha256} -eq 64 ] || fail "$sum does not hold a SHA-256 checksum"
  echo "$sha256"
}

macos_arm64=$(checksum macos-arm64)
linux_amd64=$(checksum linux-amd64)
linux_arm64=$(checksum linux-arm64)

cat <<EOF
class Specrail < Formula
  desc "Keeps natural-language specs linked to the tests that prove them"
  homepage "https://github.com/ari-becker/specrail"
  license "AGPL-3.0-only"

  on_macos do
    depends_on arch: :arm64

    on_arm do
      url "$releases/specrail-$version-macos-arm64.tar.gz"
      sha256 "$macos_arm64"
    end
  end

  on_linux do
    on_intel do
      url "$releases/specrail-$version-linux-amd64.tar.gz"
      sha256 "$linux_amd64"
    end
    on_arm do
      url "$releases/specrail-$version-linux-arm64.tar.gz"
      sha256 "$linux_arm64"
    end
  end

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
