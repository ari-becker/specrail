#!/bin/sh
# Writes the manifests of the winget package specrail.specrail into a
# directory, for the zips tools/package-zip.sh built into dist/, for Windows on
# amd64 and arm64, as the release of their version serves them:
#
#   tools/winget-manifests.sh <directory>
#
# The version is the one build.zig.zon names, and each checksum is the one in
# the file beside its zip. The Release workflow tries the manifests on each
# architecture, and tools/winget-submit.sh proposes them to winget's
# repository once the release is out.
set -eu

fail() {
  echo "tools/winget-manifests.sh: $*" >&2
  exit 1
}

if [ $# -ne 1 ]; then
  echo "usage: tools/winget-manifests.sh <directory>" >&2
  exit 2
fi
mkdir -p "$1"
out=$(cd "$1" && pwd)

cd "$(dirname "$0")/.."
version=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)
repository=https://github.com/ari-becker/specrail
package=specrail.specrail
# The version of winget's manifest schema.
schema=1.28.0

# Prints the checksum of the zip for the platform $1, in capitals, as winget
# writes them.
checksum() {
  name=specrail-$version-$1.zip
  sum=dist/$name.sha256
  [ -f "$sum" ] || fail "there is no $sum: run tools/package-zip.sh $1 first"
  # sha256sum and shasum write the checksum, then the file's name.
  read -r sha256 file <"$sum" || fail "$sum is empty"
  [ "$file" = "$name" ] || fail "$sum is the checksum of $file, not of $name"
  case $sha256 in
  *[!0-9a-f]*) fail "$sum does not hold a SHA-256 checksum" ;;
  esac
  [ ${#sha256} -eq 64 ] || fail "$sum does not hold a SHA-256 checksum"
  echo "$sha256" | tr a-f A-F
}

amd64=$(checksum windows-amd64)
arm64=$(checksum windows-arm64)

cat >"$out/$package.yaml" <<YAML
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.version.$schema.schema.json

PackageIdentifier: $package
PackageVersion: $version
DefaultLocale: en-US
ManifestType: version
ManifestVersion: $schema
YAML

cat >"$out/$package.installer.yaml" <<YAML
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.installer.$schema.schema.json

PackageIdentifier: $package
PackageVersion: $version
InstallerType: zip
NestedInstallerType: portable
NestedInstallerFiles:
- RelativeFilePath: specrail.exe
  PortableCommandAlias: specrail
Installers:
- Architecture: x64
  InstallerUrl: $repository/releases/download/v$version/specrail-$version-windows-amd64.zip
  InstallerSha256: $amd64
- Architecture: arm64
  InstallerUrl: $repository/releases/download/v$version/specrail-$version-windows-arm64.zip
  InstallerSha256: $arm64
ManifestType: installer
ManifestVersion: $schema
YAML

# winget has no way to say that specrail needs git, but to install winget's
# own git beside one that came from elsewhere, so the description says it.
# winget's policy 1.5.1 asks for a privacy policy, as the judge sends a
# project's specs and tests to the provider it names.
cat >"$out/$package.locale.en-US.yaml" <<YAML
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.defaultLocale.$schema.schema.json

PackageIdentifier: $package
PackageVersion: $version
PackageLocale: en-US
Publisher: specrail
PublisherUrl: https://specrail.dev
PublisherSupportUrl: $repository/issues
PackageName: specrail
PackageUrl: https://specrail.dev
PrivacyUrl: https://specrail.dev/docs/privacy/
License: AGPL-3.0-only
LicenseUrl: $repository/blob/v$version/LICENSE
ShortDescription: Keeps natural-language specs linked to the tests that prove them
Description: |-
  specrail keeps natural-language specs linked to the tests that prove them. Requirements live in numbered sections of Markdown files, and a test names the requirement it verifies in a one-line comment. "specrail check" fails while any finished requirement has no test, or while any comment no longer matches the section it names.
  specrail needs Git at run time.
Moniker: specrail
Tags:
- ai-agents
- cli
- coding-agents
- requirements-traceability
- spec-driven-development
- specifications
- testing
ReleaseNotesUrl: $repository/releases/tag/v$version
Documentations:
- DocumentLabel: Documentation
  DocumentUrl: https://specrail.dev/docs/
ManifestType: defaultLocale
ManifestVersion: $schema
YAML
