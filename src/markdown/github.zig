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

// specrail: verifies specs/format/links.spec.md § 8.1.1 Heading text
test "github renders each kind of inline content into plain text" {
    try flavors.expectTexts(.github,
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
        "a  b  c",
        "a bold c",
        "a b",
        "* _ \\ [x] &amp; \\é",
        "snake_case 2 * 3 [undefined][nope] a < b & c",
        "a softline break",
        "a hardline break",
    });
}

// specrail: verifies specs/format/links.spec.md § 8.1.1 Heading text
test "github drops a heading's closing sequence and the whitespace at its ends" {
    const spaced = "#  \t both ends \t \n" ++ "\n  both ends  \n===\n";
    try flavors.expectTexts(.github, spaced, &.{ "both ends", "both ends" });
    try flavors.expectTexts(.github,
        \\# closed #
        \\## closed by more #####
        \\# not closed#
        \\# not closed \#
        \\# not closed # yet
    , &.{ "closed", "closed by more", "not closed#", "not closed #", "not closed # yet" });
}

// specrail: verifies specs/format/links.spec.md § 8.1.1 Heading text
test "github reads character references, numeric ones of up to eight digits" {
    try flavors.expectTexts(.github,
        \\# &amp; &eacute; &#233; &#xE9; &#Xe9;
        \\# &#00000233; &#x000000E9;
        \\# &#000000233; &#x0000000E9;
        \\# &#0; &#xD800; &#x110000; &#99999999;
        \\# &nope; &amp &#; &#x; &#xG;
    , &.{
        "& é é é é",
        "é é",
        // Nine digits make no reference, so the text gives itself.
        "&#000000233; &#x0000000E9;",
        "\u{FFFD} \u{FFFD} \u{FFFD} \u{FFFD}",
        "&nope; &amp &#; &#x; &#xG;",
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

// specrail: verifies specs/format/links.spec.md § 8.1.2 Slugs
test "github keeps each kind of word character in a slug, and drops any other" {
    try flavors.expectSlugs(.github, &.{
        .{ "Alphabetic aé中 Ⅷ Ⓐ", "alphabetic-aé中-ⅷ-ⓐ" },
        .{ "Mark e\u{301} x\u{20DD}", "mark-e\u{301}-x\u{20DD}" },
        .{ "Decimal_Number 09 \u{663}", "decimal_number-09-\u{663}" },
        .{ "Connector_Punctuation a_b\u{203F}c", "connector_punctuation-a_b\u{203F}c" },
        .{ "Join_Control a\u{200C}b\u{200D}c", "join_control-a\u{200C}b\u{200D}c" },
        .{ "a-b - c  d", "a-b---c--d" },
        // Other numbers, punctuation, symbols, whitespace and format characters.
        .{ "x½²①y", "xy" },
        .{ "§ 1.2 a,b:c;d!e?f(g)h/i'j\"k`l*m#n–o—p", "-12-abcdefghijklmnop" },
        .{ "x+=<>|~^$€🎉y", "xy" },
        .{ "x\ty\u{A0}z\u{2003}w", "xyzw" },
        .{ "x\u{200B}y\u{AD}z\u{FFFD}w", "xyzw" },
    });
}

// specrail: verifies specs/format/links.spec.md § 8.1.2 Slugs
test "github lowercases by full mappings, whatever the context or the language" {
    try flavors.expectSlugs(.github, &.{
        .{ "ABC ÀÉ ЖЯ 𐐀", "abc-àé-жя-𐐨" },
        // İ maps to two characters in full, and to one in its simple mapping.
        .{ "İ", "i\u{307}" },
        // A Σ that ends a word becomes ς only by a mapping that reads its context.
        .{ "ΟΔΟΣ ΟΔΟΣ", "οδοσ-οδοσ" },
        // In Turkish I becomes ı, and in Lithuanian Ì keeps its dot.
        .{ "I Ì", "i-ì" },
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

// specrail: verifies specs/format/links.spec.md § 8.1.4 Headings counted
test "github counts each earlier heading of a spec file, wherever it renders one" {
    // Each heading counted takes the next number for the ones after it.
    try flavors.expectAnchors(.github,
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

// specrail: verifies specs/format/links.spec.md § 8.1.4 Headings counted
test "github counts no heading in a code block or an HTML block" {
    try flavors.expectAnchors(.github,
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

// specrail: verifies specs/format/links.spec.md § 8.1.5 Unicode version
test "github lowercases letters as Unicode 17.0 has them" {
    // Garay is new in Unicode 16.0, and Beria Erfe in 17.0.
    try flavors.expectAnchors(.github, "## \u{10D50}\u{10D51} Garay \u{16EA0} Beria", &.{
        "\u{10D70}\u{10D71}-garay-\u{16EBB}-beria",
    });
}
