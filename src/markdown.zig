//! What the Markdown readers of `markdown_blocks.zig` and `markdown_inline.zig`
//! share: the ways the Markdown flavors' readers differ, which each flavor
//! sets (see `specs/format/links.spec.md` § 8), the classes of characters
//! CommonMark reads by, and the matching of link labels.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const unicode = @import("unicode.zig");

/// The version of CommonMark that a flavor's reader follows, where the
/// versions read a document differently.
pub const Version = enum {
    /// What GitHub's cmark-gfm follows.
    commonmark_0_29,
    /// What GitLab's comrak follows.
    commonmark_0_31,
};

/// How a flavor renders a heading into the text its anchor is made from,
/// where flavors differ.
pub const Dialect = struct {
    /// What an image gives: its alternative text, or nothing.
    image: enum { alt_text, nothing },
    /// What a line break inside a heading gives.
    line_break: []const u8,
    /// The most digits a decimal numeric character reference may have.
    decimal_digits_max: u8,
    /// The most digits a hexadecimal numeric character reference may have.
    hex_digits_max: u8,
    /// The CommonMark version the reader follows.
    version: Version,
};

/// Whether `c` is an ASCII punctuation character, as CommonMark has them.
pub fn isAsciiPunctuation(c: u8) bool {
    return switch (c) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}

/// Whether `cp` is a Unicode whitespace character, as CommonMark has them.
pub fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', 0x0C, '\r' => true,
        else => cp >= 0x80 and unicode.has(cp, .space_separator),
    };
}

/// Whether `cp` is a punctuation character, as CommonMark `version` has
/// them: 0.31 counts symbols too.
pub fn isPunctuation(cp: u21, version: Version) bool {
    if (cp < 0x80) return isAsciiPunctuation(@intCast(cp));
    if (unicode.has(cp, .punctuation)) return true;
    return version == .commonmark_0_31 and unicode.has(cp, .symbol);
}

/// A set of normalized link or footnote labels.
pub const Labels = std.StringHashMapUnmanaged(void);

/// The longest a link label may be, in characters.
pub const label_max = 999;

/// `raw`, a link label without its brackets, as labels are matched: its
/// whitespace collapsed to single spaces and trimmed, and case-folded.
pub fn normalizeLabel(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, raw.len);
    var space = false;
    var i: usize = 0;
    while (i < raw.len) {
        const d = unicode.decode(raw, i);
        i += d.len;
        if (isWhitespace(d.codepoint)) {
            space = out.items.len > 0;
            continue;
        }
        if (space) try out.append(arena, ' ');
        space = false;
        const folded = unicode.fold(d.codepoint);
        for (folded.slice()) |cp| try unicode.appendUtf8(arena, &out, cp);
    }
    return out.items;
}

/// Whether `s[i]` ends its line, or `s` ends there.
fn atLineEnd(s: []const u8, i: usize) bool {
    return i == s.len or s[i] == '\n';
}

/// The index past the spaces and tabs at `s[i..]`, and past at most one line
/// ending with the spaces and tabs after it, or null when a blank line comes
/// first: the whitespace CommonMark allows inside a link or a tag.
pub fn skipBlank(s: []const u8, start: usize) ?usize {
    var i = start;
    var endings: u8 = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) : (i += 1) {
        if (s[i] == '\n') {
            endings += 1;
            if (endings > 1) return null;
        }
    }
    return i;
}

/// Whether `c` may continue an HTML tag name.
fn isTagNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

/// The length of the tag name at `s[i..]`, or zero when none starts there.
fn tagName(s: []const u8, i: usize) usize {
    if (i >= s.len or !std.ascii.isAlphabetic(s[i])) return 0;
    var j = i + 1;
    while (j < s.len and isTagNameChar(s[j])) j += 1;
    return j - i;
}

/// The index past the attribute value at `s[i..]`, or null when none starts
/// there.
fn attributeValue(s: []const u8, i: usize) ?usize {
    if (i >= s.len) return null;
    if (s[i] == '"' or s[i] == '\'') {
        const close = std.mem.findScalarPos(u8, s, i + 1, s[i]) orelse return null;
        return close + 1;
    }
    var j = i;
    while (j < s.len) : (j += 1) {
        switch (s[j]) {
            ' ', '\t', '\n', '\r', '"', '\'', '=', '<', '>', '`' => break,
            else => {},
        }
    }
    return if (j > i) j else null;
}

/// Whether `c` may continue an attribute name.
fn isAttributeNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == ':' or c == '-';
}

/// The index past the attribute at `s[i..]`, its name and any value, or
/// null when none starts there.
fn attribute(s: []const u8, i: usize) ?usize {
    if (i >= s.len) return null;
    const first = s[i];
    if (!(std.ascii.isAlphabetic(first) or first == '_' or first == ':')) return null;
    var j = i + 1;
    while (j < s.len and isAttributeNameChar(s[j])) j += 1;
    const before_eq = skipBlank(s, j) orelse return j;
    if (before_eq >= s.len or s[before_eq] != '=') return j;
    const value = skipBlank(s, before_eq + 1) orelse return j;
    return attributeValue(s, value) orelse j;
}

/// The length of the open tag at the start of `s`, or null when none is.
pub fn openTag(s: []const u8) ?usize {
    if (s.len < 2 or s[0] != '<') return null;
    const name = tagName(s, 1);
    if (name == 0) return null;
    var i = 1 + name;
    // Each attribute follows whitespace.
    while (i < s.len) {
        const ws = skipBlank(s, i) orelse return null;
        if (ws == i) break;
        i = attribute(s, ws) orelse {
            i = ws;
            break;
        };
    }
    i = skipBlank(s, i) orelse return null;
    if (i < s.len and s[i] == '/') i += 1;
    if (i < s.len and s[i] == '>') return i + 1;
    return null;
}

/// The length of the closing tag at the start of `s`, or null when none is.
pub fn closingTag(s: []const u8) ?usize {
    if (s.len < 3 or s[0] != '<' or s[1] != '/') return null;
    const name = tagName(s, 2);
    if (name == 0) return null;
    const i = skipBlank(s, 2 + name) orelse return null;
    if (i < s.len and s[i] == '>') return i + 1;
    return null;
}

/// The length of the HTML comment at the start of `s`, as CommonMark
/// `version` has them, or null when none is.
fn comment(s: []const u8, version: Version) ?usize {
    if (!std.mem.startsWith(u8, s, "<!--")) return null;
    const body = s[4..];
    switch (version) {
        .commonmark_0_31 => {
            if (std.mem.startsWith(u8, body, ">")) return 5;
            if (std.mem.startsWith(u8, body, "->")) return 6;
            const end = std.mem.find(u8, body, "-->") orelse return null;
            return 4 + end + 3;
        },
        .commonmark_0_29 => {
            const opens_badly = std.mem.startsWith(u8, body, ">") or
                std.mem.startsWith(u8, body, "->");
            if (opens_badly) return null;
            const end = std.mem.find(u8, body, "--") orelse return null;
            if (!std.mem.startsWith(u8, body[end..], "-->")) return null;
            if (end > 0 and body[end - 1] == '-') return null;
            return 4 + end + 3;
        },
    }
}

/// The length of the raw HTML at the start of `s`, as CommonMark `version`
/// reads it in inline content, or null when none is there: an open tag, a
/// closing tag, a comment, a processing instruction, a declaration or a
/// CDATA section.
pub fn rawHtml(s: []const u8, version: Version) ?usize {
    if (s.len < 2 or s[0] != '<') return null;
    if (openTag(s)) |n| return n;
    if (closingTag(s)) |n| return n;
    if (comment(s, version)) |n| return n;
    if (std.mem.startsWith(u8, s, "<?")) {
        const end = std.mem.findPos(u8, s, 2, "?>") orelse return null;
        return end + 2;
    }
    if (std.mem.startsWith(u8, s, "<![CDATA[")) {
        const end = std.mem.findPos(u8, s, 9, "]]>") orelse return null;
        return end + 3;
    }
    if (s.len > 2 and s[1] == '!' and declarationStarts(s[2], version)) {
        const end = std.mem.findScalarPos(u8, s, 2, '>') orelse return null;
        return end + 1;
    }
    return null;
}

/// Whether a declaration may start with `c` after its `<!`: an uppercase
/// letter in 0.29, any ASCII letter in 0.31.
pub fn declarationStarts(c: u8, version: Version) bool {
    return switch (version) {
        .commonmark_0_29 => std.ascii.isUpper(c),
        .commonmark_0_31 => std.ascii.isAlphabetic(c),
    };
}

/// A link label found at the start of a text.
pub const Label = struct {
    /// The label without its brackets.
    inner: []const u8,
    /// The length of the label, its brackets included.
    len: usize,
};

/// The link label at the start of `s`, or null when none is: brackets
/// around at most 999 characters without an unescaped bracket.
pub fn label(s: []const u8) ?Label {
    if (s.len == 0 or s[0] != '[') return null;
    var i: usize = 1;
    while (i < s.len and i <= label_max + 1) : (i += 1) {
        switch (s[i]) {
            '[' => return null,
            ']' => return .{ .inner = s[1..i], .len = i + 1 },
            '\\' => if (i + 1 < s.len and isAsciiPunctuation(s[i + 1])) {
                i += 1;
            },
            else => {},
        }
    }
    return null;
}

/// The index past the link destination at `s[i..]`, or null when none is
/// there. A destination in pointy brackets may be empty; another may not.
pub fn destination(s: []const u8, i: usize) ?usize {
    if (i < s.len and s[i] == '<') {
        var j = i + 1;
        while (j < s.len) : (j += 1) {
            switch (s[j]) {
                '>' => return j + 1,
                '<', '\n' => return null,
                '\\' => if (j + 1 < s.len and isAsciiPunctuation(s[j + 1])) {
                    j += 1;
                },
                else => {},
            }
        }
        return null;
    }
    return bareDestination(s, i);
}

/// How deep parentheses may nest in a destination without pointy brackets.
const paren_depth_max = 32;

fn bareDestination(s: []const u8, i: usize) ?usize {
    var depth: usize = 0;
    var j = i;
    while (j < s.len) : (j += 1) {
        const c = s[j];
        if (c <= ' ' or c == 0x7F) break;
        switch (c) {
            '\\' => if (j + 1 < s.len and isAsciiPunctuation(s[j + 1])) {
                j += 1;
            },
            '(' => {
                depth += 1;
                if (depth > paren_depth_max) return null;
            },
            ')' => {
                if (depth == 0) break;
                depth -= 1;
            },
            else => {},
        }
    }
    if (depth != 0 or j == i) return null;
    return j;
}

/// The index past the link title at `s[i..]`, or null when none is there:
/// text in double quotes, single quotes or parentheses, without a blank line.
pub fn title(s: []const u8, i: usize) ?usize {
    if (i >= s.len) return null;
    const close: u8 = switch (s[i]) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var j = i + 1;
    while (j < s.len) : (j += 1) {
        const c = s[j];
        if (c == close) return j + 1;
        if (c == '(' and close == ')') return null;
        if (c == '\\' and j + 1 < s.len and isAsciiPunctuation(s[j + 1])) {
            j += 1;
        } else if (c == '\n' and j + 1 < s.len and lineIsBlank(s, j + 1)) {
            return null;
        }
    }
    return null;
}

/// Whether the line that starts at `s[i]` holds only spaces and tabs.
fn lineIsBlank(s: []const u8, i: usize) bool {
    var j = i;
    while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
    return atLineEnd(s, j);
}

test "labels match folded and with their whitespace collapsed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("foo bar", try normalizeLabel(a, "  Foo \t\n BAR "));
    try testing.expectEqualStrings("ss", try normalizeLabel(a, "ẞ"));
}

test "punctuation counts symbols only from CommonMark 0.31" {
    try testing.expect(isPunctuation('$', .commonmark_0_29));
    try testing.expect(!isPunctuation(0x20AC, .commonmark_0_29)); // €
    try testing.expect(isPunctuation(0x20AC, .commonmark_0_31));
    try testing.expect(isPunctuation(0xA7, .commonmark_0_29)); // §
    try testing.expect(isWhitespace(0xA0));
    try testing.expect(!isWhitespace(0x200B));
}

test "raw HTML is recognized as CommonMark has it" {
    try testing.expectEqual(@as(?usize, 3), rawHtml("<b>bold", .commonmark_0_29));
    const span = "<span title=\"x_y\">";
    try testing.expectEqual(@as(?usize, span.len), rawHtml(span ++ "s", .commonmark_0_29));
    try testing.expectEqual(@as(?usize, 4), rawHtml("</b>", .commonmark_0_29));
    // Words after a tag name are attributes without values.
    try testing.expectEqual(@as(?usize, 17), rawHtml("<not an autolink>", .commonmark_0_29));
    try testing.expectEqual(@as(?usize, null), rawHtml("<a b=>", .commonmark_0_29));
    try testing.expectEqual(@as(?usize, 5), rawHtml("<!-->", .commonmark_0_31));
    try testing.expectEqual(@as(?usize, null), rawHtml("<!-->", .commonmark_0_29));
    try testing.expectEqual(@as(?usize, null), rawHtml("<!decl>", .commonmark_0_29));
    try testing.expectEqual(@as(?usize, 7), rawHtml("<!decl>", .commonmark_0_31));
    try testing.expectEqual(@as(?usize, 4), rawHtml("<b/>", .commonmark_0_29));
}

test "link labels, destinations and titles" {
    try testing.expectEqualStrings("a b", label("[a b] x").?.inner);
    try testing.expectEqual(@as(?Label, null), label("[a [b]"));
    try testing.expectEqual(@as(?usize, 5), destination("<a b>", 0));
    try testing.expectEqual(@as(?usize, 5), destination("a(b)c d", 0));
    try testing.expectEqual(@as(?usize, null), destination("a(b", 0));
    try testing.expectEqual(@as(?usize, 4), title("\"x\"y\"", 0).? + 1);
    try testing.expectEqual(@as(?usize, null), title("\"a\n\nb\"", 0));
}
