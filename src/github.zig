//! The `github` Markdown flavor: GitHub Flavored Markdown, as github.com
//! renders the Markdown files of a repository, as
//! `specs/format/links.spec.md` § 8.1 defines it.

const flavors = @import("flavors.zig");
const markdown = @import("markdown.zig");
const unicode = @import("unicode.zig");

/// How GitHub renders a heading into the text of its anchor, where flavors
/// differ: cmark-gfm follows CommonMark 0.29, leaves an image and a line
/// break out, and reads numeric character references of up to eight digits.
pub const dialect: markdown.Dialect = .{
    .image = .nothing,
    .line_break = "",
    .decimal_digits_max = 8,
    .hex_digits_max = 8,
    .version = .commonmark_0_29,
};

/// How GitHub lowercases a heading's text: every Σ becomes σ.
pub const lowercasing: unicode.Lowercasing = .context_free;

/// Whether GitHub keeps `cp` in a slug: Alphabetic, a Mark, a
/// Decimal_Number, a Connector_Punctuation or a Join_Control.
pub fn isWordChar(cp: u21) bool {
    return unicode.has(cp, .alphabetic) or unicode.has(cp, .mark) or
        unicode.has(cp, .decimal_number) or unicode.has(cp, .connector_punctuation) or
        unicode.has(cp, .join_control);
}

// specrail: verifies specs/format/links.spec.md § 8.1.1 Heading text
test "github renders a heading's text without its markup" {
    try flavors.expectAnchors(.github,
        \\## `code_span` and `` a`b `` and ` spaced ` and `  two  `
        \\## [inline](https://example.com/a_b "title_t") link
        \\## ![alt_a text](img.png) image and ![ref_img][ref]
        \\## &#233; &#xE9; &#X41; &#0; &#99999999; &#x110000;
        \\## a\_b \* c \\ d \# e \é f
        \\## *em* **strong** _under_ __double__ ***both***
        \\## trailing hashes ##
        \\
        \\Two line
        \\setext heading
        \\--------------
        \\
        \\[ref]: /url
    , &.{
        "code_span-and-ab-and-spaced-and--two-",
        "inline-link",
        "-image-and-",
        "é-é-a---",
        "a_b--c--d--e-é-f",
        "em-strong-under-double-both",
        "trailing-hashes",
        "two-linesetext-heading",
    });
}

// specrail: verifies specs/format/links.spec.md § 8.1.2 Slugs
test "github lowercases a heading's text and keeps its word characters" {
    try flavors.expectAnchors(.github, "## Ü Über Straße İ ı Σσς ΣΑΣ ẞ\n" ++
        "## Ⓐ ⓐ ① ½ ² Ⅻ ⅻ 〇\n" ++
        "## a\u{200D}b\u{200C}c zwj zwnj\n" ++
        "## x\u{2010}y hyphen x\u{2212}y minus a\u{A0}b nbsp", &.{
        "ü-über-straße-i\u{307}-ı-σσς-σασ-ß",
        "ⓐ-ⓐ----ⅻ-ⅻ-〇",
        "a\u{200D}b\u{200C}c-zwj-zwnj",
        "xy-hyphen-xy-minus-ab-nbsp",
    });
}

// specrail: verifies specs/format/links.spec.md § 8.1.3 Numbered anchors
test "github numbers an anchor that an earlier heading has" {
    try flavors.expectAnchors(.github,
        \\# Foo
        \\# Foo
        \\# Foo 1
        \\# Foo
        \\# foo-1
        \\## Foo-1
    , &.{ "foo", "foo-1", "foo-1-1", "foo-2", "foo-1-2", "foo-1-3" });
}

// specrail: verifies specs/format/links.spec.md § 8.1.4 Headings counted
test "github counts the headings in containers, not in code or HTML" {
    try flavors.expectAnchors(.github,
        \\Para
        \\
        \\    ## Not, indented code
        \\
        \\> ## Quoted
        \\- ## Listed
        \\
        \\```
        \\## Not, fenced
        \\```
        \\<div>
        \\## Not, HTML
        \\</div>
        \\
        \\Setext
        \\===
    , &.{ "quoted", "listed", "setext" });
}

// specrail: verifies specs/format/links.spec.md § 8.1.5 Unicode version
test "github lowercases letters as Unicode 17.0 has them" {
    // Garay is new in Unicode 16.0, and Beria Erfe in 17.0.
    try flavors.expectAnchors(.github, "## \u{10D50}\u{10D51} Garay \u{16EA0} Beria", &.{
        "\u{10D70}\u{10D71}-garay-\u{16EBB}-beria",
    });
}
