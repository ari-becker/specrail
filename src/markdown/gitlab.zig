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

// specrail: verifies specs/format/links.spec.md § 8.2.1 Heading text
test "gitlab renders each kind of inline content into plain text" {
    try flavors.expectTexts(.gitlab,
        \\# a `code * span` b
        \\# *em* _em_ **strong** __strong__ ~~struck~~
        \\# [*inline*](/url "title") [full][ref] [ref][] [ref]
        \\# <https://example.com/a?b> <me@example.com>
        \\# a ![image](i.png) b ![reference][ref] c
        \\# a <b class="x">bold</b> c<br/>
        \\# a[^note] b
        \\# \* \_ \\ \[x\] \&amp; \é
        \\# snake_case 2 * 3 [undefined][nope] a < b & c
        \\
        \\a soft
        \\line break
        \\===
        \\
        \\a hard\
        \\line break
        \\---
        \\
        \\[ref]: /url
        \\[^note]: A note.
    , &.{
        "a code * span b",
        "em em strong strong struck",
        "inline full ref ref",
        "https://example.com/a?b me@example.com",
        "a image b reference c",
        "a bold c",
        "a b",
        "* _ \\ [x] &amp; \\é",
        "snake_case 2 * 3 [undefined][nope] a < b & c",
        "a soft line break",
        "a hard line break",
    });
}

// specrail: verifies specs/format/links.spec.md § 8.2.1 Heading text
test "gitlab drops a heading's closing sequence and the whitespace at its ends" {
    const spaced = "#  \t both ends \t \n" ++ "\n  both ends  \n===\n";
    try flavors.expectTexts(.gitlab, spaced, &.{ "both ends", "both ends" });
    try flavors.expectTexts(.gitlab,
        \\# closed #
        \\## closed by more #####
        \\# not closed#
        \\# not closed \#
        \\# not closed # yet
    , &.{ "closed", "closed by more", "not closed#", "not closed #", "not closed # yet" });
}

// specrail: verifies specs/format/links.spec.md § 8.2.1 Heading text
test "gitlab reads character references, numeric ones of up to seven or six digits" {
    try flavors.expectTexts(.gitlab,
        \\# &amp; &eacute; &#233; &#xE9; &#Xe9;
        \\# &#0000233; &#x0000E9;
        \\# &#00000233; &#x00000E9;
        \\# &#0; &#xD800; &#x110000; &#9999999;
        \\# &nope; &amp &#; &#x; &#xG;
    , &.{
        "& é é é é",
        // Seven decimal digits, and six hexadecimal ones.
        "é é",
        // One digit more makes no reference, so the text gives itself.
        "&#00000233; &#x00000E9;",
        "\u{FFFD} \u{FFFD} \u{FFFD} \u{FFFD}",
        "&nope; &amp &#; &#x; &#xG;",
    });
}

// specrail: verifies specs/format/links.spec.md § 8.2.2 Slugs
test "gitlab keeps each kind of word character in a slug, and drops any other" {
    try flavors.expectSlugs(.gitlab, &.{
        .{ "Letter aé中", "letter-aé中" },
        .{ "Mark e\u{301} x\u{20DD}", "mark-e\u{301}-x\u{20DD}" },
        .{ "Number 09 \u{663} Ⅷ ⅻ 〇 ½²①", "number-09-\u{663}-ⅷ-ⅻ-〇-½²①" },
        .{ "Connector_Punctuation a_b\u{203F}c", "connector_punctuation-a_b\u{203F}c" },
        .{ "a-b - c  d", "a-b---c--d" },
        // Ⓐ and ⓐ, which are symbols and no letters to Unicode, then joiners,
        // punctuation, other symbols, whitespace and format characters.
        .{ "xⒶⓐy", "xy" },
        .{ "x\u{200C}y\u{200D}z", "xyz" },
        .{ "§ 1.2 a,b:c;d!e?f(g)h/i'j\"k`l*m#n–o—p", "-12-abcdefghijklmnop" },
        .{ "x\u{2010}y hyphen x\u{2212}y minus", "xy-hyphen-xy-minus" },
        .{ "x+=<>|~^$€🎉y", "xy" },
        .{ "x\ty\u{A0}z\u{2003}w", "xyzw" },
        .{ "x\u{200B}y\u{AD}z\u{FFFD}w", "xyzw" },
    });
}

// specrail: verifies specs/format/links.spec.md § 8.2.2 Slugs
test "gitlab lowercases by full mappings, a final sigma's too, whatever the language" {
    try flavors.expectSlugs(.gitlab, &.{
        .{ "ABC ÀÉ Über ẞ ЖЯ 𐐀", "abc-àé-über-ß-жя-𐐨" },
        // İ maps to two characters in full, and to one in its simple mapping.
        .{ "İ", "i\u{307}" },
        // A Σ becomes ς where it ends a word, and σ anywhere else.
        .{ "ΟΔΟΣ ΟΔΟΣ ΣΟΣΟ Σ", "οδος-οδος-σοσο-σ" },
        // In Turkish I becomes ı, and in Lithuanian Ì keeps its dot.
        .{ "I Ì ı", "i-ì-ı" },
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

// specrail: verifies specs/format/links.spec.md § 8.2.4 Headings counted
test "gitlab counts each earlier heading of a spec file, wherever it renders one" {
    // Each heading counted takes the next number for the ones after it.
    try flavors.expectAnchors(.gitlab,
        \\# Same
        \\
        \\Same
        \\===
        \\
        \\Same
        \\---
        \\
        \\> # Same
        \\>
        \\> Same
        \\> ===
        \\
        \\- # Same
        \\
        \\  Same
        \\  ---
        \\
        \\> ## § 1 Quoted
        \\
        \\---
        \\
        \\# § 1 Quoted
        \\
        \\> # § 1 Quoted
        \\
        \\# Same
    , &.{
        "same",
        "same-1",
        "same-2",
        "same-3",
        "same-4",
        "same-5",
        "same-6",
        "-1-quoted",
        "-1-quoted-1",
        "-1-quoted-2",
        "same-7",
    });
}

// specrail: verifies specs/format/links.spec.md § 8.2.4 Headings counted
test "gitlab counts no heading in a code block or an HTML block" {
    try flavors.expectAnchors(.gitlab,
        \\```
        \\# Same
        \\```
        \\
        \\~~~
        \\# Same
        \\~~~
        \\
        \\    # Same
        \\
        \\<div>
        \\# Same
        \\</div>
        \\
        \\<!--
        \\# Same
        \\-->
        \\
        \\---
        \\
        \\# Same
        \\
        \\# Same
    , &.{ "same", "same-1" });
}

// specrail: verifies specs/format/links.spec.md § 8.2.5 Unicode version
test "gitlab lowercases letters as Unicode 17.0 has them" {
    // Garay is new in Unicode 16.0, and Beria Erfe in 17.0.
    try flavors.expectAnchors(.gitlab, "## \u{10D50}\u{10D51} Garay \u{16EA0} Beria", &.{
        "\u{10D70}\u{10D71}-garay-\u{16EBB}-beria",
    });
}
