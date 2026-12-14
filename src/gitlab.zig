//! The `gitlab` Markdown flavor: GitLab Flavored Markdown, as gitlab.com
//! renders the Markdown files of a repository, as
//! `specs/format/links.spec.md` § 8.2 defines it.

const flavors = @import("flavors.zig");
const markdown = @import("markdown.zig");
const unicode = @import("unicode.zig");

/// How GitLab renders a heading into the text of its anchor, where flavors
/// differ: comrak follows CommonMark 0.31, gives an image's alternative text
/// and a line break as a space, and reads numeric character references of
/// up to seven decimal or six hexadecimal digits.
pub const dialect: markdown.Dialect = .{
    .image = .alt_text,
    .line_break = " ",
    .decimal_digits_max = 7,
    .hex_digits_max = 6,
    .version = .commonmark_0_31,
};

/// How GitLab lowercases a heading's text: a Σ that ends a word becomes ς.
pub const lowercasing: unicode.Lowercasing = .final_sigma;

/// Whether GitLab keeps `cp` in a slug: a Letter, a Mark, a Number or a
/// Connector_Punctuation.
pub fn isWordChar(cp: u21) bool {
    return unicode.has(cp, .letter) or unicode.has(cp, .mark) or unicode.has(cp, .number) or
        unicode.has(cp, .connector_punctuation);
}

// specrail: verifies specs/format/links.spec.md § 8.2.1 Heading text
test "gitlab renders a heading's text without its markup" {
    try flavors.expectAnchors(.gitlab,
        \\## `code_span` and `` a`b `` and ` spaced ` and `  two  `
        \\## [inline](https://example.com/a_b "title_t") link
        \\## ![alt_a text](img.png) image and ![ref_img][ref]
        \\## &#1234567; &#12345678; &#123456789; seven eight nine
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
        "alt_a-text-image-and-ref_img",
        "-12345678-123456789-seven-eight-nine",
        "a_b--c--d--e-é-f",
        "em-strong-under-double-both",
        "trailing-hashes",
        "two-line-setext-heading",
    });
}

// specrail: verifies specs/format/links.spec.md § 8.2.2 Slugs
test "gitlab lowercases a heading's text and keeps its word characters" {
    try flavors.expectAnchors(.gitlab, "## Ü Über Straße İ ı Σσς ΣΑΣ ẞ\n" ++
        "## Ⓐ ⓐ ① ½ ² Ⅻ ⅻ 〇\n" ++
        "## a\u{200D}b\u{200C}c zwj zwnj\n" ++
        "## x\u{2010}y hyphen x\u{2212}y minus a\u{A0}b nbsp", &.{
        "ü-über-straße-i\u{307}-ı-σσς-σας-ß",
        "--①-½-²-ⅻ-ⅻ-〇",
        "abc-zwj-zwnj",
        "xy-hyphen-xy-minus-ab-nbsp",
    });
}

// specrail: verifies specs/format/links.spec.md § 8.2.3 Numbered anchors
test "gitlab numbers an anchor that an earlier heading has" {
    try flavors.expectAnchors(.gitlab,
        \\# Foo
        \\# Foo
        \\# Foo 1
        \\# Foo
        \\# foo-1
        \\## Foo-1
    , &.{ "foo", "foo-1", "foo-1-1", "foo-2", "foo-1-2", "foo-1-3" });
}

// specrail: verifies specs/format/links.spec.md § 8.2.4 Headings counted
test "gitlab counts the headings in containers, not in code or HTML" {
    try flavors.expectAnchors(.gitlab,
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

// specrail: verifies specs/format/links.spec.md § 8.2.5 Unicode version
test "gitlab lowercases letters as Unicode 17.0 has them" {
    // Garay is new in Unicode 16.0, and Beria Erfe in 17.0.
    try flavors.expectAnchors(.gitlab, "## \u{10D50}\u{10D51} Garay \u{16EA0} Beria", &.{
        "\u{10D70}\u{10D71}-garay-\u{16EBB}-beria",
    });
}
