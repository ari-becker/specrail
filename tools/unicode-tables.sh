#!/bin/sh
# Downloads the Unicode Character Database files and WHATWG's list of HTML
# named character references that src/markdown/ucd.zig and
# src/markdown/entities.zig are made from, checks that they are the files the
# tables were made from, and makes the tables again with
# tools/unicode/generate.zig.
#
#   tools/unicode-tables.sh
#
# To move to another Unicode version, change the version and the checksums
# below, and the version in tools/unicode/generate.zig, then run this.

set -eu

version=17.0.0

cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

fetch() {
    curl -sfSL -o "$dir/$1" "$2"
}

for f in UnicodeData.txt DerivedCoreProperties.txt PropList.txt SpecialCasing.txt CaseFolding.txt; do
    fetch "$f" "https://www.unicode.org/Public/$version/ucd/$f"
done
fetch entities.json https://html.spec.whatwg.org/entities.json

(cd "$dir" && shasum -a 256 -c) <<'EOF'
2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c  UnicodeData.txt
24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08  DerivedCoreProperties.txt
130dcddcaadaf071008bdfce1e7743e04fdfbc910886f017d9f9ac931d8c64dd  PropList.txt
efc25faf19de21b92c1194c111c932e03d2a5eaf18194e33f1156e96de4c9588  SpecialCasing.txt
ff8d8fefbf123574205085d6714c36149eb946d717a0c585c27f0f4ef58c4183  CaseFolding.txt
d741d877ac77c4194c4ad526b5b4a19aef8dfe411ab840a466891cdbb9f362e6  entities.json
EOF

zig run tools/unicode/generate.zig -- "$dir" src/markdown
zig fmt src/markdown/ucd.zig src/markdown/entities.zig
