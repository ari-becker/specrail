//! Lookups in the Unicode tables of `ucd.zig`: the properties and the case
//! mappings that the Markdown flavors use to render headings and make their
//! anchors (see `specs/format/links.spec.md`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const ucd = @import("ucd.zig");

/// The code point that stands in for bytes that are not UTF-8.
pub const replacement: u21 = 0xFFFD;

/// One code point decoded from UTF-8, and how many bytes it took.
pub const Decoded = struct {
    codepoint: u21,
    len: u3,
};

/// The code point that starts at `bytes[i]`, or the replacement character for
/// one byte when no valid UTF-8 sequence starts there, as a browser reads it.
pub fn decode(bytes: []const u8, i: usize) Decoded {
    std.debug.assert(i < bytes.len);
    const bad: Decoded = .{ .codepoint = replacement, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return bad;
    if (i + n > bytes.len) return bad;
    const cp = switch (n) {
        1 => bytes[i],
        2 => std.unicode.utf8Decode2(bytes[i..][0..2].*) catch return bad,
        3 => std.unicode.utf8Decode3(bytes[i..][0..3].*) catch return bad,
        else => std.unicode.utf8Decode4(bytes[i..][0..4].*) catch return bad,
    };
    return .{ .codepoint = cp, .len = n };
}

/// Whether `cp` lies in one of the sorted, disjoint `ranges`.
fn within(ranges: []const [2]u21, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + @divFloor(hi - lo, 2);
        if (cp < ranges[mid][0]) {
            hi = mid;
        } else if (cp > ranges[mid][1]) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// The properties and general categories that the tables give.
pub const Property = enum {
    alphabetic,
    case_ignorable,
    cased,
    connector_punctuation,
    decimal_number,
    join_control,
    letter,
    mark,
    number,
    punctuation,
    space_separator,
    symbol,
};

/// Whether `cp` has the property `p`.
pub fn has(cp: u21, p: Property) bool {
    return within(switch (p) {
        .alphabetic => &ucd.alphabetic,
        .case_ignorable => &ucd.case_ignorable,
        .cased => &ucd.cased,
        .connector_punctuation => &ucd.connector_punctuation,
        .decimal_number => &ucd.decimal_number,
        .join_control => &ucd.join_control,
        .letter => &ucd.letter,
        .mark => &ucd.mark,
        .number => &ucd.number,
        .punctuation => &ucd.punctuation,
        .space_separator => &ucd.space_separator,
        .symbol => &ucd.symbol,
    }, cp);
}

/// The up to three code points that one maps to.
pub const Mapped = struct {
    codepoints: [3]u21,
    len: u2,

    /// The code points themselves.
    pub fn slice(m: *const Mapped) []const u21 {
        return m.codepoints[0..m.len];
    }
};

fn one(cp: u21) Mapped {
    return .{ .codepoints = .{ cp, 0, 0 }, .len = 1 };
}

/// The row of `rows`, sorted by their first column, whose first column is
/// `cp`, if any.
fn row(comptime width: usize, rows: []const [width]u21, cp: u21) ?*const [width]u21 {
    var lo: usize = 0;
    var hi: usize = rows.len;
    while (lo < hi) {
        const mid = lo + @divFloor(hi - lo, 2);
        if (cp < rows[mid][0]) {
            hi = mid;
        } else if (cp > rows[mid][0]) {
            lo = mid + 1;
        } else {
            return &rows[mid];
        }
    }
    return null;
}

fn expansion(r: *const [4]u21) Mapped {
    var m: Mapped = .{ .codepoints = .{ r[1], r[2], r[3] }, .len = 1 };
    if (r[2] != 0) m.len = 2;
    if (r[3] != 0) m.len = 3;
    return m;
}

/// The full lowercase mapping of `cp` that holds in every context and
/// language: its special mapping where SpecialCasing.txt gives one, and its
/// simple mapping otherwise.
pub fn lowercase(cp: u21) Mapped {
    if (row(4, &ucd.special_lower, cp)) |r| return expansion(r);
    if (row(2, &ucd.lower, cp)) |r| return one(r[1]);
    return one(cp);
}

/// The full case folding of `cp`.
pub fn fold(cp: u21) Mapped {
    if (row(4, &ucd.folding, cp)) |r| return expansion(r);
    return one(cp);
}

const capital_sigma: u21 = 0x3A3;
const final_sigma: u21 = 0x3C2;

/// How `lowercaseAlloc` lowercases.
pub const Lowercasing = enum {
    /// Every mapping that holds in every context and language.
    context_free,
    /// Those, and Final_Sigma: a capital sigma at the end of a word becomes ς.
    final_sigma,
};

/// `text` lowercased by the full lowercase mappings, in the way `how` says,
/// with each byte that is not UTF-8 read as the replacement character.
pub fn lowercaseAlloc(arena: Allocator, text: []const u8, how: Lowercasing) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const d = decode(text, i);
        var m = lowercase(d.codepoint);
        const final = how == .final_sigma and d.codepoint == capital_sigma;
        if (final and endsWord(text, i, d.len)) m = one(final_sigma);
        for (m.slice()) |cp| try appendUtf8(arena, &out, cp);
        i += d.len;
    }
    return out.items;
}

/// Appends `cp` to `out` as UTF-8.
pub fn appendUtf8(arena: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    // Only a surrogate fails to encode, and nothing maps to one.
    const n = std.unicode.utf8Encode(cp, &buf) catch return out.appendSlice(arena, "\u{FFFD}");
    try out.appendSlice(arena, buf[0..n]);
}

/// Whether the character at `text[at..][0..len]` ends a word, as the
/// condition Final_Sigma of SpecialCasing.txt has it: a cased letter comes
/// before it, past any case-ignorable ones, and none comes after it, past
/// any case-ignorable ones.
fn endsWord(text: []const u8, at: usize, len: u3) bool {
    return casedBefore(text, at) and !casedAfter(text, at + len);
}

fn casedBefore(text: []const u8, end: usize) bool {
    var i = end;
    while (i > 0) {
        var start = i - 1;
        // Back up to the first byte of the character that ends at `i`.
        while (start > 0 and i - start < 4 and text[start] & 0xC0 == 0x80) start -= 1;
        const d = decode(text, start);
        const cp = if (start + d.len == i) d.codepoint else replacement;
        if (!has(cp, .case_ignorable)) return has(cp, .cased);
        i = if (start + d.len == i) start else i - 1;
    }
    return false;
}

fn casedAfter(text: []const u8, start: usize) bool {
    var i = start;
    while (i < text.len) {
        const d = decode(text, i);
        if (!has(d.codepoint, .case_ignorable)) return has(d.codepoint, .cased);
        i += d.len;
    }
    return false;
}

test "properties come from the tables" {
    try testing.expect(has('a', .alphabetic));
    try testing.expect(has(0x24B6, .alphabetic)); // Ⓐ, a symbol that is Alphabetic.
    try testing.expect(!has(0x24B6, .letter));
    try testing.expect(has(0x2460, .number)); // ①
    try testing.expect(!has(0x2460, .decimal_number));
    try testing.expect(has(0x663, .decimal_number)); // Arabic-Indic three.
    try testing.expect(has(0x203F, .connector_punctuation)); // ‿
    try testing.expect(has(0x200D, .join_control));
    try testing.expect(has(0x301, .mark));
    try testing.expect(has(0xA0, .space_separator));
    try testing.expect(has(0xA7, .punctuation)); // §
    try testing.expect(has(0x1F389, .symbol));
    // Beria Erfe, new in Unicode 17.
    try testing.expect(has(0x16EA0, .letter));
}

test "lowercasing follows the full mappings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const street = try lowercaseAlloc(a, "ÜBER STRAẞE", .context_free);
    try testing.expectEqualStrings("über straße", street);
    try testing.expectEqualStrings("i\u{307}", try lowercaseAlloc(a, "İ", .context_free));
    try testing.expectEqualStrings("k", try lowercaseAlloc(a, "\u{212A}", .context_free));
    try testing.expectEqualStrings("\u{16EBB}", try lowercaseAlloc(a, "\u{16EA0}", .context_free));
    try testing.expectEqualStrings("σασ", try lowercaseAlloc(a, "ΣΑΣ", .context_free));
    try testing.expectEqualStrings("\u{FFFD}a", try lowercaseAlloc(a, "\xFFA", .context_free));
}

test "Final_Sigma lowercases a sigma that ends a word" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("σας", try lowercaseAlloc(a, "ΣΑΣ", .final_sigma));
    try testing.expectEqualStrings("σσς", try lowercaseAlloc(a, "Σσς", .final_sigma));
    try testing.expectEqualStrings("σ", try lowercaseAlloc(a, "Σ", .final_sigma));
    try testing.expectEqualStrings("ας β", try lowercaseAlloc(a, "ΑΣ Β", .final_sigma));
    // A case-ignorable character between does not end the word.
    try testing.expectEqualStrings("α'σ'α", try lowercaseAlloc(a, "Α'Σ'Α", .final_sigma));
    try testing.expectEqualStrings("α'ς", try lowercaseAlloc(a, "Α'Σ", .final_sigma));
}

test "case folding is full" {
    try testing.expectEqualSlices(u21, &.{ 's', 's' }, fold(0x1E9E).slice());
    try testing.expectEqualSlices(u21, &.{'a'}, fold('A').slice());
    try testing.expectEqualSlices(u21, &.{'a'}, fold('a').slice());
}
