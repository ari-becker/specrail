//! The plain text that a Markdown flavor renders a heading's inline content
//! into, which its anchor is made from (see `specs/format/links.spec.md`
//! § 8), and whether the content holds raw HTML or a footnote reference,
//! which make an anchor that cannot be known. It follows CommonMark's
//! reading of inline content, as cmark does it: code spans, backslash
//! escapes, character references, autolinks and raw HTML as they come, and
//! links and emphasis by the stacks of brackets and delimiter runs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const entities = @import("entities.zig");
const markdown = @import("markdown.zig");
const unicode = @import("unicode.zig");

/// What a heading's inline content renders into.
pub const Rendered = struct {
    /// Whether it holds a footnote reference.
    footnote: bool,
    /// Whether it holds raw HTML.
    raw_html: bool,
    /// Its plain text.
    text: []const u8,
};

/// What rendering depends on beyond the content itself.
pub const Context = struct {
    dialect: markdown.Dialect,
    /// The document's footnote definitions.
    footnotes: *const markdown.Labels,
    /// The document's link reference definitions.
    references: *const markdown.Labels,
};

/// Renders `content` into plain text, as `ctx` says.
pub fn render(arena: Allocator, content: []const u8, ctx: Context) Allocator.Error!Rendered {
    var r: Renderer = .{ .arena = arena, .ctx = ctx, .src = content };
    while (r.pos < r.src.len) try r.step();
    r.processEmphasis(0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    for (r.tokens.items) |t| {
        if (!t.drop) try out.appendSlice(arena, t.text);
    }
    return .{ .footnote = r.footnote, .raw_html = r.raw_html, .text = out.items };
}

/// A piece of the output: text, or a delimiter run whose text shrinks as
/// emphasis takes its characters.
const Token = struct {
    drop: bool = false,
    text: []const u8,
};

/// A delimiter run that may open or close emphasis or strikethrough.
const Delim = struct {
    can_close: bool,
    can_open: bool,
    char: u8,
    /// How many of its characters are left.
    count: usize,
    /// How many characters it had, which the rule of three reads.
    length: usize,
    token: usize,
};

/// An opening bracket that may start a link or an image.
const Bracket = struct {
    active: bool = true,
    /// Whether another bracket opened after it, which keeps its text from
    /// being a link label, as in cmark.
    after: bool = false,
    /// How many delimiters were on the stack when it opened.
    delims: usize,
    image: bool,
    /// Where its text starts.
    pos: usize,
    token: usize,
};

/// A closer, and the lowest place in the stack its opener may be.
const Search = struct {
    closer: usize,
    lowest: usize,
};

/// An opener and the closer it matches, by their places in the stack.
const Pair = struct {
    closer: usize,
    opener: usize,
};

const Renderer = struct {
    arena: Allocator,
    brackets: std.ArrayList(Bracket) = .empty,
    ctx: Context,
    delims: std.ArrayList(Delim) = .empty,
    footnote: bool = false,
    pos: usize = 0,
    raw_html: bool = false,
    src: []const u8,
    tokens: std.ArrayList(Token) = .empty,

    fn emit(r: *Renderer, text: []const u8) Allocator.Error!void {
        try r.tokens.append(r.arena, .{ .text = text });
    }

    fn step(r: *Renderer) Allocator.Error!void {
        switch (r.src[r.pos]) {
            '\\' => try r.backslash(),
            '`' => try r.codeSpan(),
            '*', '_', '~' => try r.delimiterRun(),
            '[' => try r.openBracket(.link),
            '!' => if (r.pos + 1 < r.src.len and r.src[r.pos + 1] == '[') {
                try r.openBracket(.image);
            } else {
                try r.emit("!");
                r.pos += 1;
            },
            ']' => try r.closeBracket(),
            '<' => try r.angle(),
            '&' => try r.reference(),
            '\n' => try r.lineBreak(),
            0 => {
                try r.emit("\u{FFFD}");
                r.pos += 1;
            },
            else => try r.plain(),
        }
    }

    fn plain(r: *Renderer) Allocator.Error!void {
        const start = r.pos;
        r.pos += 1;
        while (r.pos < r.src.len and !special(r.src[r.pos])) r.pos += 1;
        try r.emit(r.src[start..r.pos]);
    }

    fn special(c: u8) bool {
        return switch (c) {
            '\\', '`', '*', '_', '~', '[', ']', '!', '<', '&', '\n', 0 => true,
            else => false,
        };
    }

    fn backslash(r: *Renderer) Allocator.Error!void {
        const next = if (r.pos + 1 < r.src.len) r.src[r.pos + 1] else 0;
        if (markdown.isAsciiPunctuation(next)) {
            try r.emit(r.src[r.pos + 1 .. r.pos + 2]);
            r.pos += 2;
        } else if (next == '\n') {
            r.pos += 1;
            try r.lineBreak();
        } else {
            try r.emit("\\");
            r.pos += 1;
        }
    }

    /// A line break, soft or hard, gives what the flavor's dialect says,
    /// without the spaces at the end of the line before it or at the start
    /// of the line after it.
    fn lineBreak(r: *Renderer) Allocator.Error!void {
        if (r.tokens.items.len > 0) {
            const last = &r.tokens.items[r.tokens.items.len - 1];
            if (!last.drop and !r.isDelimToken(r.tokens.items.len - 1)) {
                last.text = std.mem.trimEnd(u8, last.text, " \t");
            }
        }
        try r.emit(r.ctx.dialect.line_break);
        r.pos += 1;
        while (r.pos < r.src.len and (r.src[r.pos] == ' ' or r.src[r.pos] == '\t')) r.pos += 1;
    }

    fn isDelimToken(r: *Renderer, token: usize) bool {
        for (r.delims.items) |d| {
            if (d.token == token) return true;
        }
        return false;
    }

    fn codeSpan(r: *Renderer) Allocator.Error!void {
        const start = r.pos;
        var n: usize = 0;
        while (start + n < r.src.len and r.src[start + n] == '`') n += 1;
        var i = start + n;
        while (i < r.src.len) {
            if (r.src[i] != '`') {
                i += 1;
                continue;
            }
            var m: usize = 0;
            while (i + m < r.src.len and r.src[i + m] == '`') m += 1;
            if (m == n) {
                try r.emit(try codeContent(r.arena, r.src[start + n .. i]));
                r.pos = i + m;
                return;
            }
            i += m;
        }
        try r.emit(r.src[start .. start + n]);
        r.pos = start + n;
    }

    fn openBracket(r: *Renderer, kind: enum { image, link }) Allocator.Error!void {
        const image = kind == .image;
        const len: usize = if (image) 2 else 1;
        if (r.brackets.items.len > 0) r.brackets.items[r.brackets.items.len - 1].after = true;
        try r.brackets.append(r.arena, .{
            .delims = r.delims.items.len,
            .image = image,
            .pos = r.pos + len,
            .token = r.tokens.items.len,
        });
        try r.emit(r.src[r.pos .. r.pos + len]);
        r.pos += len;
    }

    fn closeBracket(r: *Renderer) Allocator.Error!void {
        const close = r.pos;
        r.pos += 1;
        if (r.brackets.items.len == 0) return r.emit("]");
        const b = r.brackets.items[r.brackets.items.len - 1];
        if (!b.active) {
            _ = r.brackets.pop();
            return r.emit("]");
        }
        if (inlineLink(r.src, close + 1)) |end| return r.link(b, end);
        if (try r.referenceLink(b, close)) |end| return r.link(b, end);
        const text = r.src[b.pos..close];
        if (!b.image and text.len > 1 and text[0] == '^') {
            const key = try markdown.normalizeLabel(r.arena, text[1..]);
            if (r.ctx.footnotes.contains(key)) {
                r.footnote = true;
                for (r.tokens.items[b.token..]) |*t| t.drop = true;
                r.delims.shrinkRetainingCapacity(b.delims);
                _ = r.brackets.pop();
                return;
            }
        }
        _ = r.brackets.pop();
        try r.emit("]");
    }

    /// Where the reference link that the bracket `b` closed at `close`
    /// starts would end, when its label names a definition.
    fn referenceLink(r: *Renderer, b: Bracket, close: usize) Allocator.Error!?usize {
        const after = close + 1;
        var raw: ?[]const u8 = null;
        var end = after;
        if (markdown.label(r.src[after..])) |l| {
            end = after + l.len;
            if (l.inner.len > 0) raw = l.inner;
        }
        if (raw == null) {
            if (b.after) return null;
            raw = r.src[b.pos..close];
            if (markdown.label(r.src[after..]) == null) end = after;
        }
        const text = raw.?;
        if (text.len > markdown.label_max or std.mem.trim(u8, text, " \t\n").len == 0) return null;
        const key = try markdown.normalizeLabel(r.arena, text);
        return if (r.ctx.references.contains(key)) end else null;
    }

    /// Makes the bracket `b` a link or an image that ends at `end`.
    fn link(r: *Renderer, b: Bracket, end: usize) Allocator.Error!void {
        r.tokens.items[b.token].drop = true;
        r.processEmphasis(b.delims);
        if (b.image and r.ctx.dialect.image == .nothing) {
            for (r.tokens.items[b.token..]) |*t| t.drop = true;
        }
        _ = r.brackets.pop();
        if (!b.image) {
            for (r.brackets.items) |*o| {
                if (!o.image) o.active = false;
            }
        }
        r.pos = end;
    }

    fn angle(r: *Renderer) Allocator.Error!void {
        const rest = r.src[r.pos..];
        if (autolink(rest)) |n| {
            try r.emit(rest[1 .. n - 1]);
            r.pos += n;
        } else if (markdown.rawHtml(rest, r.ctx.dialect.version)) |n| {
            r.raw_html = true;
            r.pos += n;
        } else {
            try r.emit("<");
            r.pos += 1;
        }
    }

    /// A character reference gives its character; anything else that
    /// starts with `&` gives the `&`.
    fn reference(r: *Renderer) Allocator.Error!void {
        const rest = r.src[r.pos..];
        if (try characterReference(r.arena, rest, r.ctx.dialect)) |found| {
            try r.emit(found.text);
            r.pos += found.len;
        } else {
            try r.emit("&");
            r.pos += 1;
        }
    }

    fn delimiterRun(r: *Renderer) Allocator.Error!void {
        const c = r.src[r.pos];
        const start = r.pos;
        while (r.pos < r.src.len and r.src[r.pos] == c) r.pos += 1;
        const n = r.pos - start;
        const token = r.tokens.items.len;
        try r.emit(r.src[start..r.pos]);
        if (c == '~' and n > 2) return;
        const version = r.ctx.dialect.version;
        const before = if (start == 0) '\n' else lastCodepoint(r.src[0..start]);
        const after = if (r.pos == r.src.len) '\n' else unicode.decode(r.src, r.pos).codepoint;
        const before_space = markdown.isWhitespace(before);
        const after_space = markdown.isWhitespace(after);
        const before_punct = markdown.isPunctuation(before, version);
        const after_punct = markdown.isPunctuation(after, version);
        const left = !after_space and (!after_punct or before_space or before_punct);
        const right = !before_space and (!before_punct or after_space or after_punct);
        const can_open = if (c == '_') left and (!right or before_punct) else left;
        const can_close = if (c == '_') right and (!left or after_punct) else right;
        if (!can_open and !can_close) return;
        try r.delims.append(r.arena, .{
            .can_close = can_close,
            .can_open = can_open,
            .char = c,
            .count = n,
            .length = n,
            .token = token,
        });
    }

    /// Matches the delimiters above `bottom` into emphasis and
    /// strikethrough, as CommonMark's "process emphasis" does, takes the
    /// characters they use from their runs, and then removes them all from
    /// the stack.
    fn processEmphasis(r: *Renderer, bottom: usize) void {
        var floors: [64]?usize = @splat(null);
        var closer = bottom;
        while (closer < r.delims.items.len) {
            const c = r.delims.items[closer];
            if (!c.can_close) {
                closer += 1;
                continue;
            }
            const key = r.floorKey(c);
            const lowest = if (floors[key]) |f| @max(bottom, f + 1) else bottom;
            if (r.findOpener(.{ .closer = closer, .lowest = lowest })) |opener| {
                closer = r.match(.{ .closer = closer, .opener = opener }, &floors);
            } else {
                floors[key] = if (closer > 0) closer - 1 else null;
                if (!c.can_open) {
                    r.removeDelim(closer, &floors);
                } else {
                    closer += 1;
                }
            }
        }
        const kept = @min(bottom, r.delims.items.len);
        for (r.delims.items[kept..]) |d| {
            const t = &r.tokens.items[d.token];
            t.text = t.text[0..d.count];
        }
        r.delims.shrinkRetainingCapacity(kept);
    }

    /// Which floor a closer looks for openers above: one for each character,
    /// length modulo three and, from CommonMark 0.31, whether it can open.
    fn floorKey(r: *Renderer, c: Delim) usize {
        const char_index: usize = switch (c.char) {
            '*' => 0,
            '_' => 1,
            else => 2,
        };
        const by_opening = r.ctx.dialect.version == .commonmark_0_31;
        const can_open: usize = if (by_opening and c.can_open) 1 else 0;
        return char_index * 6 + @mod(c.length, 3) * 2 + can_open;
    }

    /// The opener for the closer that `search` gives, at or above its
    /// lowest place, if any.
    fn findOpener(r: *Renderer, search: Search) ?usize {
        const c = r.delims.items[search.closer];
        var j = search.closer;
        while (j > search.lowest) {
            j -= 1;
            const o = r.delims.items[j];
            if (o.char != c.char or !o.can_open or o.count == 0) continue;
            if (c.char == '~') {
                if (o.count == c.count) return j;
                continue;
            }
            const odd = (o.can_close or c.can_open) and @mod(o.length + c.length, 3) == 0 and
                !(@mod(o.length, 3) == 0 and @mod(c.length, 3) == 0);
            if (!odd) return j;
        }
        return null;
    }

    /// Matches the opener and the closer, and returns where the next closer
    /// to look at is.
    fn match(r: *Renderer, pair: Pair, floors: *[64]?usize) usize {
        const opener = pair.opener;
        var closer = pair.closer;
        const o = &r.delims.items[opener];
        const c = &r.delims.items[closer];
        const both_double = o.count >= 2 and c.count >= 2;
        const used: usize = if (c.char == '~') o.count else if (both_double) 2 else 1;
        o.count -= used;
        c.count -= used;
        // The delimiters between the two can match nothing any more.
        var between = closer - opener - 1;
        while (between > 0) : (between -= 1) {
            r.removeDelim(opener + 1, floors);
            closer -= 1;
        }
        if (r.delims.items[opener].count == 0) {
            r.removeDelim(opener, floors);
            closer -= 1;
        }
        if (r.delims.items[closer].count == 0) r.removeDelim(closer, floors);
        return closer;
    }

    /// Removes the delimiter at `i` from the stack, writing what is left of
    /// its run, and keeps the floors pointing where they did.
    fn removeDelim(r: *Renderer, i: usize, floors: *[64]?usize) void {
        const d = r.delims.orderedRemove(i);
        r.tokens.items[d.token].text = r.tokens.items[d.token].text[0..d.count];
        for (floors) |*f| {
            const at = f.* orelse continue;
            if (at == i) {
                f.* = null;
            } else if (at > i) {
                f.* = at - 1;
            }
        }
    }
};

/// The content of a code span between its backtick strings: line endings
/// become spaces, and one space at each end goes when both ends have one
/// and the content is not all spaces.
fn codeContent(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const text = try arena.dupe(u8, raw);
    for (text) |*c| {
        if (c.* == '\n') c.* = ' ';
    }
    const all_spaces = std.mem.trim(u8, text, " ").len == 0;
    if (text.len >= 2 and text[0] == ' ' and text[text.len - 1] == ' ' and !all_spaces) {
        return text[1 .. text.len - 1];
    }
    return text;
}

/// The code point that ends `s`.
fn lastCodepoint(s: []const u8) u21 {
    var i = s.len - 1;
    while (i > 0 and s.len - i < 4 and s[i] & 0xC0 == 0x80) i -= 1;
    const d = unicode.decode(s, i);
    return if (i + d.len == s.len) d.codepoint else unicode.replacement;
}

/// Where the inline link that starts at `s[i..]`, its destination and title
/// in parentheses, ends, or null when none does.
fn inlineLink(s: []const u8, i: usize) ?usize {
    if (i >= s.len or s[i] != '(') return null;
    const start = markdown.skipBlank(s, i + 1) orelse return null;
    if (start < s.len and s[start] == ')') return start + 1;
    const dest_end = markdown.destination(s, start) orelse return null;
    const ws = markdown.skipBlank(s, dest_end) orelse return null;
    if (ws < s.len and s[ws] == ')') return ws + 1;
    if (ws == dest_end) return null;
    const title_end = markdown.title(s, ws) orelse return null;
    const close = markdown.skipBlank(s, title_end) orelse return null;
    if (close < s.len and s[close] == ')') return close + 1;
    return null;
}

/// The length of the autolink at the start of `s`, its pointy brackets
/// included, or null when none is there.
fn autolink(s: []const u8) ?usize {
    if (s.len < 3 or s[0] != '<') return null;
    const close = std.mem.findScalar(u8, s, '>') orelse return null;
    const inner = s[1..close];
    if (isUri(inner) or isEmail(inner)) return close + 1;
    return null;
}

fn isUri(s: []const u8) bool {
    const colon = std.mem.findScalar(u8, s, ':') orelse return false;
    if (colon < 2 or colon > 32 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..colon]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '.' and c != '-') return false;
    }
    for (s[colon + 1 ..]) |c| {
        if (c <= ' ' or c == 0x7F or c == '<' or c == '>') return false;
    }
    return true;
}

fn isEmail(s: []const u8) bool {
    const at = std.mem.findScalar(u8, s, '@') orelse return false;
    if (at == 0) return false;
    for (s[0..at]) |c| {
        const local = ".!#$%&'*+/=?^_`{|}~-";
        const ok = std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, local, c) != null;
        if (!ok) return false;
    }
    var labels = std.mem.splitScalar(u8, s[at + 1 ..], '.');
    while (labels.next()) |l| {
        if (l.len == 0 or l.len > 63) return false;
        if (l[0] == '-' or l[l.len - 1] == '-') return false;
        for (l) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
        }
    }
    return true;
}

/// A character reference found: the text it gives and its length.
const Found = struct {
    len: usize,
    text: []const u8,
};

/// The character reference at the start of `s`, as `dialect` reads them,
/// or null when none is there.
fn characterReference(
    arena: Allocator,
    s: []const u8,
    dialect: markdown.Dialect,
) Allocator.Error!?Found {
    if (s.len < 3 or s[0] != '&') return null;
    if (s[1] == '#') return numericReference(arena, s, dialect);
    var end: usize = 1;
    while (end < s.len and end <= 33 and std.ascii.isAlphanumeric(s[end])) end += 1;
    if (end == 1 or end >= s.len or s[end] != ';' or !std.ascii.isAlphabetic(s[1])) return null;
    const entity = lookup(s[1..end]) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    for (entity.codepoints) |cp| {
        if (cp != 0) try unicode.appendUtf8(arena, &out, cp);
    }
    return .{ .len = end + 1, .text = out.items };
}

fn numericReference(
    arena: Allocator,
    s: []const u8,
    dialect: markdown.Dialect,
) Allocator.Error!?Found {
    const hex = s.len > 2 and (s[2] == 'x' or s[2] == 'X');
    const start: usize = if (hex) 3 else 2;
    const max: usize = if (hex) dialect.hex_digits_max else dialect.decimal_digits_max;
    var end = start;
    while (end < s.len and end - start <= max and isDigit(s[end], hex)) end += 1;
    const digits = end - start;
    if (digits == 0 or digits > max or end >= s.len or s[end] != ';') return null;
    const value = std.fmt.parseInt(u64, s[start..end], if (hex) 16 else 10) catch return null;
    const valid = value != 0 and value <= 0x10FFFF and !(value >= 0xD800 and value <= 0xDFFF);
    const cp: u21 = if (valid) @intCast(value) else unicode.replacement;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try unicode.appendUtf8(arena, &out, cp);
    return .{ .len = end + 1, .text = out.items };
}

/// Whether `c` is a digit of a numeric character reference, hexadecimal or
/// decimal.
fn isDigit(c: u8, hex: bool) bool {
    return if (hex) std.ascii.isHex(c) else std.ascii.isDigit(c);
}

/// The named character reference `name`, if HTML defines it.
fn lookup(name: []const u8) ?*const entities.Entity {
    var lo: usize = 0;
    var hi: usize = entities.entities.len;
    while (lo < hi) {
        const mid = lo + @divFloor(hi - lo, 2);
        switch (std.mem.order(u8, name, entities.entities[mid].name)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return &entities.entities[mid],
        }
    }
    return null;
}

const github_like: markdown.Dialect = .{
    .image = .nothing,
    .line_break = "",
    .decimal_digits_max = 8,
    .hex_digits_max = 8,
    .version = .commonmark_0_29,
};

fn expectText(content: []const u8, want: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var refs: markdown.Labels = .empty;
    defer refs.deinit(a);
    try refs.put(a, "ref", {});
    const none = &markdown.Labels.empty;
    const ctx: Context = .{ .dialect = github_like, .footnotes = none, .references = &refs };
    const got = try render(a, content, ctx);
    try testing.expectEqualStrings(want, got.text);
}

test "emphasis takes its delimiters, by CommonMark's rules" {
    try expectText("*em* **strong** _under_ __double__ ***both***", "em strong under double both");
    try expectText("_a_b_ __x__y *a*b* _a*b_c*", "a_b __x__y ab* _ab_c");
    try expectText("foo_bar_ and _foo_bar baz_", "foo_bar_ and foo_bar baz");
    try expectText("*foo _bar* baz_", "foo _bar baz_");
    try expectText("__foo, __bar__, baz__", "foo, bar, baz");
}

test "links give their text, and code spans their content" {
    try expectText("[inline](https://example.com/a_b \"title_t\") link", "inline link");
    try expectText("[nested [brackets_n]](x_y) text", "nested [brackets_n] text");
    try expectText("[text_x][ref] and [undefined_u][nope]", "text_x and [undefined_u][nope]");
    try expectText("`code_span` and `` a`b `` and ` spaced `", "code_span and a`b and spaced");
    try expectText("![alt](i.png) image", " image");
}

test "references, escapes and autolinks give characters" {
    try expectText("&amp; &eacute; &notanentity; &#233; &#0;", "& é &notanentity; é \u{FFFD}");
    try expectText("a\\_b \\* c \\é", "a_b * c \\é");
    try expectText("<https://x.y/a_b> <me@x.y>", "https://x.y/a_b me@x.y");
}
