//! Links in a spec file's prose, as `specs/format/links.spec.md` defines
//! them: how a line scanner finds them and what their text names, the
//! targets that specrail writes for them, and the section numbers and spec
//! file paths written outside them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const flavors = @import("../markdown/flavors.zig");
const markdown = @import("../markdown/markdown.zig");
const refs = @import("refs.zig");

/// A stretch of a line, by byte offsets, `start` included and `end` not.
pub const Span = struct {
    end: usize,
    start: usize,

    /// The stretch's bytes in `line`.
    pub fn of(s: Span, line: []const u8) []const u8 {
        return line[s.start..s.end];
    }
};

/// What a link's text names.
pub const Names = union(enum) {
    /// Nothing that check follows: its target is an absolute URI.
    external,
    /// A spec file, by its path.
    file: []const u8,
    /// No section, though its text names one the way a section link would
    /// start to: why it does not parse.
    malformed: []const u8,
    /// Neither a section nor a spec file.
    other,
    /// A section, in reference form, with an empty path for a section of the
    /// link's own file.
    section: refs.Form,
};

/// A link on a line of a spec file.
pub const Link = struct {
    /// What its text names.
    names: Names,
    /// Where it is, from its `[` to past its `]`, or past its target's `)`.
    span: Span,
    /// Where its target is, between the parentheses; null when it has none.
    target: ?Span,
    /// Where its text is, between the brackets.
    text: Span,

    /// Whether it is a section link or a file link, whose target is for a
    /// browser alone.
    pub fn followed(l: Link) bool {
        return l.names == .section or l.names == .file;
    }
};

/// A link, and the 1-based number of the line it is on.
pub const Found = struct {
    line: u32,
    link: Link,
};

/// A code span on a line, or the part of one that is on it.
pub const CodeSpan = struct {
    /// What it holds, without whitespace at its ends, when that is all on
    /// the line.
    content: ?Span,
    whole: Span,
};

/// The code spans on each of `lines`, the lines of one paragraph, where a
/// code span can run over the end of a line.
pub fn codeOnLines(
    arena: Allocator,
    lines: []const []const u8,
) Allocator.Error![]const []const CodeSpan {
    const text = try std.mem.join(arena, "\n", lines);
    const spans = try codeSpans(arena, text);
    const out = try arena.alloc([]const CodeSpan, lines.len);
    var start: usize = 0;
    for (lines, out) |line, *on_line| {
        const end = start + line.len;
        var parts: std.ArrayList(CodeSpan) = .empty;
        errdefer parts.deinit(arena);
        spans: for (spans) |s| {
            const from = @max(s.whole.start, start);
            const to = @min(s.whole.end, end);
            if (from >= to) continue :spans;
            const content = s.content.of(text);
            const blanks = " \t\r\n";
            const first = s.content.start + content.len -
                std.mem.trimStart(u8, content, blanks).len;
            const last = s.content.start + std.mem.trimEnd(u8, content, blanks).len;
            const all_here = first < last and start <= first and last <= end;
            try parts.append(arena, .{
                .content = if (all_here) .{ .end = last - start, .start = first - start } else null,
                .whole = .{ .end = to - start, .start = from - start },
            });
        }
        on_line.* = parts.items;
        start = end + 1;
    }
    return out;
}

/// The code spans on `line`, which is all of its paragraph.
pub fn codeOn(arena: Allocator, line: []const u8) Allocator.Error![]const CodeSpan {
    return (try codeOnLines(arena, &.{line}))[0];
}

/// A code span of a text: the whole of it, and its content.
const Code = struct {
    content: Span,
    whole: Span,
};

/// The code spans of `line`, a line or the lines of a paragraph: a string of
/// backticks, which no backslash escapes, up to the next string of as many.
fn codeSpans(arena: Allocator, line: []const u8) Allocator.Error![]Code {
    var out: std.ArrayList(Code) = .empty;
    errdefer out.deinit(arena);
    var i: usize = 0;
    spans: while (i < line.len) {
        if (line[i] != '`' or escaped(line, i)) {
            i += 1;
            continue :spans;
        }
        const n = runLength(line, i);
        var j = i + n;
        const close: ?usize = closing: while (j < line.len) {
            if (line[j] != '`') {
                j += 1;
                continue :closing;
            }
            const m = runLength(line, j);
            if (m == n) break :closing j;
            j += m;
        } else null;
        if (close) |c| {
            try out.append(arena, .{
                .content = .{ .end = c, .start = i + n },
                .whole = .{ .end = c + n, .start = i },
            });
            i = c + n;
        } else {
            i += n;
        }
    }
    return out.items;
}

fn runLength(line: []const u8, i: usize) usize {
    var n: usize = 0;
    while (i + n < line.len and line[i + n] == line[i]) n += 1;
    return n;
}

/// Whether an odd number of backslashes comes right before `line[i]`.
fn escaped(line: []const u8, i: usize) bool {
    var n: usize = 0;
    while (n < i and line[i - 1 - n] == '\\') n += 1;
    return @mod(n, 2) == 1;
}

/// Which bytes of a line of `len` bytes lie in one of `spans`.
fn inertMask(arena: Allocator, len: usize, spans: []const CodeSpan) Allocator.Error![]bool {
    const inert = try arena.alloc(bool, len);
    @memset(inert, false);
    for (spans) |s| @memset(inert[s.whole.start..s.whole.end], true);
    return inert;
}

/// The links of `line`, which is all of its paragraph, as a reason is.
pub fn scan(arena: Allocator, line: []const u8) Allocator.Error![]Link {
    return scanBeside(arena, line, try codeOn(arena, line));
}

/// The links of `line`, a line of a spec file's prose, outside `code`, the
/// code spans on it.
pub fn scanBeside(
    arena: Allocator,
    line: []const u8,
    code: []const CodeSpan,
) Allocator.Error![]Link {
    const inert = try inertMask(arena, line.len, code);
    var out: std.ArrayList(Link) = .empty;
    errdefer out.deinit(arena);
    var i: usize = 0;
    while (i < line.len) {
        const opens = line[i] == '[' and !inert[i] and !escaped(line, i) and
            !(i > 0 and line[i - 1] == '!');
        const close = if (opens) closeBracket(line, inert, i + 1) else null;
        const text_end = close orelse {
            i += 1;
            continue;
        };
        var link: Link = .{
            .names = .other,
            .span = .{ .end = text_end + 1, .start = i },
            .target = null,
            .text = .{ .end = text_end, .start = i + 1 },
        };
        if (text_end + 1 < line.len and line[text_end + 1] == '(') {
            if (closeParen(line, text_end + 2)) |paren| {
                link.target = .{ .end = paren, .start = text_end + 2 };
                link.span.end = paren + 1;
            }
        }
        link.names = try classify(arena, line, link);
        try out.append(arena, link);
        i = link.span.end;
    }
    return out.items;
}

/// Where the `]` that closes a link's text starting at `line[start]` is:
/// the first that no backslash escapes and that closes no `[` opened in
/// the text, outside code spans.
fn closeBracket(line: []const u8, inert: []const bool, start: usize) ?usize {
    var depth: usize = 0;
    var j = start;
    while (j < line.len) : (j += 1) {
        if (inert[j]) continue;
        switch (line[j]) {
            '\\' => if (j + 1 < line.len and markdown.isAsciiPunctuation(line[j + 1])) {
                j += 1;
            },
            '[' => depth += 1,
            ']' => {
                if (depth == 0) return j;
                depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

/// Where the `)` that closes a target starting at `line[start]` is, past
/// the parentheses opened within it and those a backslash escapes.
fn closeParen(line: []const u8, start: usize) ?usize {
    var depth: usize = 0;
    var j = start;
    while (j < line.len) : (j += 1) {
        switch (line[j]) {
            '\\' => if (j + 1 < line.len and markdown.isAsciiPunctuation(line[j + 1])) {
                j += 1;
            },
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return j;
                depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

/// `raw`, a link's text as written, with each backslash escape replaced by
/// the character it escapes.
pub fn unescape(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, raw, '\\') == null) return raw;
    var out: std.ArrayList(u8) = try .initCapacity(arena, raw.len);
    errdefer out.deinit(arena);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len and markdown.isAsciiPunctuation(raw[i + 1])) i += 1;
        try out.append(arena, raw[i]);
    }
    return out.items;
}

/// Whether `target` is an absolute URI: a scheme, of at least two
/// characters, and a colon.
fn isAbsoluteUri(target: []const u8) bool {
    const colon = std.mem.findScalar(u8, target, ':') orelse return false;
    if (colon < 2 or !std.ascii.isAlphabetic(target[0])) return false;
    for (target[1..colon]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '.' and c != '-') return false;
    }
    return true;
}

/// Whether `s` starts with a section sign, `§` or `%`, then blanks and a
/// digit, as a section's number does.
fn startsAddress(s: []const u8) bool {
    const sign_len: usize = if (std.mem.startsWith(u8, s, refs.section_sign))
        refs.section_sign.len
    else if (std.mem.startsWith(u8, s, "%"))
        1
    else
        return false;
    const rest = std.mem.trimStart(u8, s[sign_len..], " \t");
    return rest.len < s.len - sign_len and rest.len > 0 and std.ascii.isDigit(rest[0]);
}

/// Whether a blank followed by a section's number comes somewhere in `s`.
fn holdsAddress(s: []const u8) bool {
    if (s.len < 2) return false;
    for (1..s.len) |i| {
        if ((s[i - 1] == ' ' or s[i - 1] == '\t') and startsAddress(s[i..])) return true;
    }
    return false;
}

/// What the text of `link`, on `line`, names.
fn classify(arena: Allocator, line: []const u8, link: Link) Allocator.Error!Names {
    if (link.target) |t| {
        if (isAbsoluteUri(t.of(line))) return .external;
    }
    const text = std.mem.trim(u8, try unescape(arena, link.text.of(line)), " \t");
    if (startsAddress(text)) {
        return switch (refs.parseAddress(text, .required)) {
            .err => |e| .{ .malformed = e },
            .ok => |a| .{ .section = .{
                .alt_sign = a.alt_sign,
                .number = a.number,
                .path = "",
                .sign = a.sign,
                .title = a.title,
            } },
        };
    }
    if (holdsAddress(text)) {
        return switch (refs.parseForm(text, .required)) {
            .err => |e| .{ .malformed = e },
            .ok => |f| .{ .section = f },
        };
    }
    if (std.mem.endsWith(u8, text, ".spec.md")) return .{ .file = text };
    return .other;
}

// ---------------------------------------------------------------- targets

/// The parts of a target, which encode different bytes.
pub const Part = enum { fragment, path };

/// `s` as a target holds it, each byte that a Markdown link destination or
/// the part of a URL it is in cannot hold written as `%` and two uppercase
/// hexadecimal digits.
pub fn encode(arena: Allocator, s: []const u8, part: Part) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len);
    errdefer out.deinit(arena);
    for (s) |b| {
        const special = std.mem.findScalar(u8, "\"%()<>[\\]^`{|}", b) != null;
        const reserved = b < 0x21 or b == 0x7F or special;
        const in_path = part == .path and (b == '#' or b == '?');
        if (reserved or in_path) {
            try out.print(arena, "%{X:0>2}", .{b});
        } else {
            try out.append(arena, b);
        }
    }
    return out.items;
}

/// The directory a path relative to the project root is in, empty for the
/// project root.
fn dirname(path: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return "";
    return path[0..slash];
}

/// The path of the spec file `to` as a link in the spec file `from` gives
/// it: `../` once for each directory that holds `from` but not `to`, then
/// the part of `to` below the deepest directory that holds both.
pub fn relativePath(arena: Allocator, from: []const u8, to: []const u8) Allocator.Error![]const u8 {
    const from_dir = dirname(from);
    var shared: usize = 0;
    var common_end: usize = 0;
    var from_parts = std.mem.splitScalar(u8, from_dir, '/');
    var to_parts = std.mem.splitScalar(u8, dirname(to), '/');
    while (from_dir.len > 0) {
        const f = from_parts.next() orelse break;
        const t = to_parts.next() orelse break;
        if (!std.mem.eql(u8, f, t)) break;
        shared += 1;
        common_end += f.len + 1;
    }
    const depth = if (from_dir.len == 0) 0 else std.mem.count(u8, from_dir, "/") + 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    for (shared..depth) |_| try out.appendSlice(arena, "../");
    try out.appendSlice(arena, to[@min(common_end, to.len)..]);
    return out.items;
}

/// The target that a link in the spec file `from` gives the section of the
/// spec file `to` whose anchor is `anchor`.
pub fn sectionTarget(
    arena: Allocator,
    from: []const u8,
    to: []const u8,
    anchor: []const u8,
) Allocator.Error![]const u8 {
    const fragment = try encode(arena, anchor, .fragment);
    if (std.mem.eql(u8, from, to)) return arena.print("#{s}", .{fragment});
    const path = try encode(arena, try relativePath(arena, from, to), .path);
    return arena.print("{s}#{s}", .{ path, fragment });
}

/// The target that a link in the spec file `from` gives the spec file `to`.
pub fn fileTarget(arena: Allocator, from: []const u8, to: []const u8) Allocator.Error![]const u8 {
    return encode(arena, try relativePath(arena, from, to), .path);
}

/// The anchor that `flavor` gives each section heading of the spec file
/// whose lines are `lines`, by the 1-based line of the heading, or none when
/// it can give none that can be known.
pub fn anchors(
    arena: Allocator,
    flavor: flavors.Flavor,
    lines: []const []const u8,
) Allocator.Error!std.AutoHashMapUnmanaged(u32, []const u8) {
    const text = try std.mem.join(arena, "\n", lines);
    var out: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    errdefer out.deinit(arena);
    for (try flavors.headings(arena, flavor, text)) |h| {
        if (h.knowable()) try out.put(arena, h.line, h.anchor);
    }
    return out;
}

/// The spec file that `target`, a link's target in the spec file `from`,
/// names, with or without a fragment, as a path relative to the project
/// root; null when it names a fragment of `from` alone or no file at all.
pub fn targetPath(
    arena: Allocator,
    from: []const u8,
    target: []const u8,
) Allocator.Error!?[]const u8 {
    const hash = std.mem.findScalar(u8, target, '#') orelse target.len;
    const path = target[0..hash];
    if (path.len == 0) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    errdefer parts.deinit(arena);
    var base = std.mem.splitScalar(u8, dirname(from), '/');
    while (base.next()) |p| {
        if (p.len > 0) try parts.append(arena, p);
    }
    var it = std.mem.splitScalar(u8, try decode(arena, path), '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
        } else {
            try parts.append(arena, p);
        }
    }
    return try std.mem.join(arena, "/", parts.items);
}

/// `s` with each `%` and two hexadecimal digits replaced by the byte they
/// write.
fn decode(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, s, '%') == null) return s;
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len);
    errdefer out.deinit(arena);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const byte: ?u8 = if (s[i] == '%' and i + 2 < s.len)
            std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch null
        else
            null;
        if (byte) |b| {
            try out.append(arena, b);
            i += 2;
            continue;
        }
        try out.append(arena, s[i]);
    }
    return out.items;
}

/// Whether a link's target, `target`, names a fragment alone.
pub fn isFragment(target: []const u8) bool {
    return target.len > 0 and target[0] == '#';
}

// ---------------------------------------------------------------- reading

/// Writes `line`, whose links are `found`, with each section link and file
/// link without its target, as `[`, its text and `]`: as specrail shows
/// prose to an agent or a model.
pub fn writeWithoutTargets(
    w: *std.Io.Writer,
    line: []const u8,
    found: []const Found,
) std.Io.Writer.Error!void {
    var at: usize = 0;
    for (found) |f| {
        const l = f.link;
        if (!l.followed()) continue;
        const t = l.target orelse continue;
        try w.writeAll(line[at .. t.start - 1]);
        at = t.end + 1;
    }
    try w.writeAll(line[at..]);
}

/// `line`, whose links are `found`, as a verdict's key takes it: each
/// section link replaced by its title, and each file link by nothing, so
/// that renumbering or moving what it names leaves the key alone.
pub fn keyed(arena: Allocator, line: []const u8, found: []const Found) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, line.len);
    errdefer out.deinit(arena);
    var at: usize = 0;
    for (found) |f| {
        const l = f.link;
        const replacement: []const u8 = switch (l.names) {
            .section => |form| form.title,
            .file => "",
            .external, .malformed, .other => continue,
        };
        try out.appendSlice(arena, line[at..l.span.start]);
        try out.appendSlice(arena, replacement);
        at = l.span.end;
    }
    try out.appendSlice(arena, line[at..]);
    return out.items;
}

/// A text with targets dropped, and where a byte of it went.
pub const Dropped = struct {
    /// Where the byte that was at the offset asked about is now.
    offset: usize,
    text: []const u8,
};

/// `text`, lines of a spec's prose joined by line feeds, with each section
/// link and file link without its target, and where the byte at `keep`
/// went: as the judge quotes a requirement's sentence.
pub fn dropTargets(arena: Allocator, text: []const u8, keep: usize) Allocator.Error!Dropped {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    errdefer out.deinit(arena);
    var moved = keep;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(arena);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    const code = try codeOnLines(arena, lines.items);
    var start: usize = 0;
    for (lines.items, code) |line, spans| {
        defer start += line.len + 1;
        if (start > 0) try out.append(arena, '\n');
        var at: usize = 0;
        targets: for (try scanBeside(arena, line, spans)) |l| {
            if (!l.followed()) continue :targets;
            const t = l.target orelse continue :targets;
            try out.appendSlice(arena, line[at .. t.start - 1]);
            // The parentheses and the target between them go.
            if (keep >= start + t.end + 1) moved -= t.end + 1 - (t.start - 1);
            at = t.end + 1;
        }
        try out.appendSlice(arena, line[at..]);
    }
    return .{ .offset = moved, .text = out.items };
}

// ---------------------------------------------------------------- outside

/// A name written outside a link, which check reports.
pub const Outside = struct {
    /// The 1-based column it starts at.
    column: u32,
    kind: enum { bare_path, code_span_path, section_number },
    /// The path, for a path, or the number, for a section number.
    text: []const u8,
};

/// What a line of a spec file's prose holds.
pub const OnLine = struct {
    code: []const CodeSpan,
    links: []const Link,
};

/// The section numbers and spec file paths on `line`, a line of a spec
/// file's prose that holds `on_line`, that are outside links: what
/// `specs/format/links.spec.md` § 2 reports. `paths` are the project's spec
/// files.
pub fn outside(
    arena: Allocator,
    line: []const u8,
    on_line: OnLine,
    paths: []const []const u8,
) Allocator.Error![]Outside {
    var out: std.ArrayList(Outside) = .empty;
    errdefer out.deinit(arena);
    const spans = on_line.code;
    const found = on_line.links;
    for (spans) |s| {
        const content = (s.content orelse continue).of(line);
        if (isOneOf(content, paths)) try out.append(arena, .{
            .column = @intCast(s.whole.start + 1),
            .kind = .code_span_path,
            .text = content,
        });
    }
    // Section numbers: outside code spans and every link.
    const numbers = try inertMask(arena, line.len, spans);
    for (found) |l| @memset(numbers[l.span.start..l.span.end], true);
    try sectionNumbers(arena, line, numbers, &out);
    // Paths: outside code spans, the text of section and file links, and
    // every target.
    const bare = try inertMask(arena, line.len, spans);
    for (found) |l| {
        if (l.names == .section or l.names == .file) @memset(bare[l.text.start..l.text.end], true);
        if (l.target) |t| @memset(bare[t.start..t.end], true);
    }
    for (paths) |p| try barePaths(arena, line, bare, p, &out);
    std.mem.sort(Outside, out.items, {}, outsideLess);
    return out.items;
}

fn outsideLess(_: void, a: Outside, b: Outside) bool {
    return a.column < b.column;
}

fn isOneOf(s: []const u8, set: []const []const u8) bool {
    for (set) |x| {
        if (std.mem.eql(u8, s, x)) return true;
    }
    return false;
}

/// Adds to `out` each section sign on `line`, not where `inert` says, that a
/// space and a digit follow.
fn sectionNumbers(
    arena: Allocator,
    line: []const u8,
    inert: []const bool,
    out: *std.ArrayList(Outside),
) Allocator.Error!void {
    const sign = refs.section_sign;
    var i: usize = 0;
    while (std.mem.findPos(u8, line, i, sign)) |at| {
        i = at + sign.len;
        const after = at + sign.len;
        if (inert[at] or after + 1 >= line.len) continue;
        if (line[after] != ' ' or !std.ascii.isDigit(line[after + 1])) continue;
        var end = after + 1;
        while (end < line.len and (std.ascii.isDigit(line[end]) or line[end] == '.')) end += 1;
        const number = std.mem.trimEnd(u8, line[after + 1 .. end], ".");
        try out.append(arena, .{
            .column = @intCast(at + 1),
            .kind = .section_number,
            .text = number,
        });
    }
}

/// Whether a path written outside a link may start right after `before`.
fn opensPath(line: []const u8, at: usize) bool {
    if (at == 0) return true;
    const c = line[at - 1];
    if (c == ' ' or c == '\t' or c == '(' or c == '"' or c == '\'') return true;
    return endsWithAny(line[0..at], &.{ "“", "‘" });
}

/// Whether a path written outside a link may end right before `line[at]`.
fn closesPath(line: []const u8, at: usize) bool {
    if (at == line.len) return true;
    const c = line[at];
    if (std.mem.findScalar(u8, " \t.,;:!?)\"'", c) != null) return true;
    return startsWithAny(line[at..], &.{ "”", "’" });
}

fn endsWithAny(s: []const u8, suffixes: []const []const u8) bool {
    for (suffixes) |x| {
        if (std.mem.endsWith(u8, s, x)) return true;
    }
    return false;
}

fn startsWithAny(s: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |x| {
        if (std.mem.startsWith(u8, s, x)) return true;
    }
    return false;
}

/// Adds to `out` each place on `line`, not where `inert` says, where the
/// spec file path `path` is written on its own.
fn barePaths(
    arena: Allocator,
    line: []const u8,
    inert: []const bool,
    path: []const u8,
    out: *std.ArrayList(Outside),
) Allocator.Error!void {
    var i: usize = 0;
    while (std.mem.findPos(u8, line, i, path)) |at| {
        i = at + 1;
        const end = at + path.len;
        const covered = for (inert[at..end]) |b| {
            if (b) break true;
        } else false;
        if (covered) continue;
        if (!opensPath(line, at) or !closesPath(line, end)) continue;
        try out.append(arena, .{ .column = @intCast(at + 1), .kind = .bare_path, .text = path });
    }
}

fn expectNames(line: []const u8, want: []const std.meta.Tag(Names)) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try scan(arena_state.allocator(), line);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqual(w, std.meta.activeTag(g.names));
}

// specrail: verifies specs/format/links.spec.md § 1.1 Link text
test "a link's text starts after a [ that no ! or backslash precedes, outside code" {
    try expectNames("See [§ 6.1 The unjudged key](#-61-the-unjudged-key).", &.{.section});
    try expectNames("[specs/a.spec.md § 2 B] and [specs/a.spec.md]", &.{ .section, .file });
    try expectNames("![§ 1 Image](x) and `[§ 1 Code](x)` and \\[§ 1 Escaped]", &.{});
    try expectNames(
        "[§ 1](#-1) [see § 1 below](x) [nested [b] c](d)",
        &.{ .malformed, .section, .other },
    );
    const rfc = "https://www.rfc-editor.org/rfc/rfc9110";
    try expectNames("[RFC 9110 § 15.5 Client Error](" ++ rfc ++ ")", &.{.external});
    try expectNames("[§ 1 Unclosed](#x and [§ 2 Open", &.{.section});
    try expectNames("[] and [ ] and [x]", &.{ .other, .other, .other });
}

// specrail: verifies specs/format/links.spec.md § 1.1 Link text
test "a link's text ends before the first ] that is not escaped and closes no [ in the text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "see [one] and [two]", &.{ "one", "two" } },
        .{ "[a [b] c [d [e]]] f]", &.{"a [b] c [d [e]]"} },
        .{ "[a \\] b] c]", &.{"a \\] b"} },
        .{ "[a \\[ b] c]", &.{"a \\[ b"} },
        // A backslash that another one escapes escapes nothing itself.
        .{ "[a \\\\] b]", &.{"a \\\\"} },
        .{ "\\[a] \\\\[b] \\\\\\[c]", &.{"b"} },
        .{ "![a] ! [b]", &.{"b"} },
        // A code span hides the brackets in it, at either end of a link.
        .{ "`[a` b] [c `]` d] ``[e] ` [f]``", &.{"c `]` d"} },
        // Nothing closes the first [, so the second starts the only link.
        .{ "[a [b] c", &.{"b"} },
    };
    for (cases) |c| {
        const line, const want = c;
        errdefer std.debug.print("line: {s}\n", .{line});
        const got = try scan(a, line);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try testing.expectEqualStrings(w, g.text.of(line));
    }
}

// specrail: verifies specs/format/links.spec.md § 1.3 Link target
test "a link's target is between the parentheses right after its text, on its line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const line = "x [a \\] [b] c](d (e) f) y";
    const got = try scan(a, line);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("a \\] [b] c", got[0].text.of(line));
    try testing.expectEqualStrings("d (e) f", got[0].target.?.of(line));
    try testing.expectEqualStrings("[a \\] [b] c](d (e) f)", got[0].span.of(line));
    // A ( that nothing closes on the line, or no ( at all, gives no target.
    const open = try scan(a, "[§ 1 A](#x and [§ 2 B] (#y)");
    try testing.expectEqual(@as(usize, 2), open.len);
    try testing.expectEqual(@as(?Span, null), open[0].target);
    try testing.expectEqual(@as(?Span, null), open[1].target);
}

// specrail: verifies specs/format/links.spec.md § 1.3 Link target
test "a link's target counts the parentheses within it, but not those a backslash escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "[a](b)", "b" },
        .{ "[a]() b)", "" },
        .{ "[a](b) (c) d)", "b" },
        .{ "[a](b (c (d)) e) f)", "b (c (d)) e" },
        .{ "[a](b \\( c) d)", "b \\( c" },
        .{ "[a](b \\) c) d)", "b \\) c" },
        .{ "[a](b (c \\) d) e) f)", "b (c \\) d) e" },
        // Without a ( directly after the ], there is no target.
        .{ "[a]", null },
        .{ "[a] (b)", null },
        .{ "[a]: (b)", null },
        // Nothing closes the ( on the line.
        .{ "[a](b", null },
        .{ "[a](b (c)", null },
        .{ "[a](b \\)", null },
    };
    for (cases) |c| {
        const line, const want = c;
        errdefer std.debug.print("line: {s}\n", .{line});
        const got = try scan(a, line);
        try testing.expectEqual(@as(usize, 1), got.len);
        const target: ?[]const u8 = if (got[0].target) |t| t.of(line) else null;
        try testing.expectEqualDeep(want, target);
    }
}

// specrail: verifies specs/format/links.spec.md § 4.3 Relative paths
test "a target's path is relative to the directory of the link's file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const judge = "specs/cli/judge.spec.md";
    const config = try relativePath(a, judge, "specs/config.spec.md");
    try testing.expectEqualStrings("../config.spec.md", config);
    const down = try relativePath(a, "specs/root.spec.md", judge);
    try testing.expectEqualStrings("cli/judge.spec.md", down);
    const beside = try relativePath(a, "specs/x/a.spec.md", "specs/x/b.spec.md");
    try testing.expectEqualStrings("b.spec.md", beside);
    const up = try relativePath(a, "specs/b.spec.md", "a.spec.md");
    try testing.expectEqualStrings("../a.spec.md", up);
    try testing.expectEqualStrings("x/a.spec.md", try relativePath(a, "b.spec.md", "x/a.spec.md"));
    const across = try relativePath(a, "specs/x/y/a.spec.md", "specs/z/b.spec.md");
    try testing.expectEqualStrings("../../z/b.spec.md", across);
}

// specrail: verifies specs/format/links.spec.md § 4.4 Encoding
test "a target writes the bytes a link destination cannot hold as %XX" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const judge = "specs/cli/judge.spec.md";
    try testing.expectEqualStrings("#-61-key", try sectionTarget(a, judge, judge, "-61-key"));
    const spaced = try sectionTarget(a, judge, "specs/my (draft) #1?.spec.md", "-1-a");
    try testing.expectEqualStrings("../my%20%28draft%29%20%231%3F.spec.md#-1-a", spaced);
    // A fragment keeps # and ?, and every byte above 0x7F as it is.
    try testing.expectEqualStrings("über#?", try encode(a, "über#?", .fragment));
    try testing.expectEqualStrings("%22%25%3C%3E%5B%5C%5D%5E%60%7B%7C%7D%7F%09", try encode(
        a,
        "\"%<>[\\]^`{|}\x7f\t",
        .fragment,
    ));
    const back = try targetPath(a, judge, "../my%20%28draft%29%20%231%3F.spec.md#-1-a");
    try testing.expectEqualStrings("specs/my (draft) #1?.spec.md", back.?);
    try testing.expectEqual(@as(?[]const u8, null), try targetPath(a, judge, "#-61-key"));
}

// specrail: verifies specs/format/links.spec.md § 4.4 Encoding
test "each byte of a path or an anchor is written as it is, or as % and two hex digits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*b, value| b.* = @intCast(value);
    // Every byte below 0x21, then those of ASCII from 0x21 on.
    const controls = "%00%01%02%03%04%05%06%07%08%09%0A%0B%0C%0D%0E%0F" ++
        "%10%11%12%13%14%15%16%17%18%19%1A%1B%1C%1D%1E%1F%20";
    const anchor = "!%22#$%25&'%28%29*+,-./0123456789:;%3C=%3E?@" ++
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60abcdefghijklmnopqrstuvwxyz%7B%7C%7D~%7F";
    const path = "!%22%23$%25&'%28%29*+,-./0123456789:;%3C=%3E%3F@" ++
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60abcdefghijklmnopqrstuvwxyz%7B%7C%7D~%7F";
    const ascii = bytes[0..0x80];
    try testing.expectEqualStrings(controls ++ anchor, try encode(a, ascii, .fragment));
    try testing.expectEqualStrings(controls ++ path, try encode(a, ascii, .path));
    // Bytes above 0x7F, as in a title that is not English, stay as they are.
    const high = bytes[0x80..];
    try testing.expectEqualStrings(high, try encode(a, high, .fragment));
    try testing.expectEqualStrings(high, try encode(a, high, .path));
}

test "section numbers and spec file paths outside links are found" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = [_][]const u8{"specs/config.spec.md"};
    const line = "As § 6.1 says, `§ 2` and `specs/config.spec.md`, " ++
        "(specs/config.spec.md) and [specs/config.spec.md](../config.spec.md), " ++
        "not xspecs/config.spec.md or [§ 1 A](#-1-a).";
    const found = try scan(a, line);
    const on_line: OnLine = .{ .code = try codeOn(a, line), .links = found };
    const got = try outside(a, line, on_line, &paths);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(.section_number, got[0].kind);
    try testing.expectEqualStrings("6.1", got[0].text);
    try testing.expectEqual(.code_span_path, got[1].kind);
    try testing.expectEqual(.bare_path, got[2].kind);
}

test "a line is read without targets, and keyed with titles alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const line = "As [§ 6.1 The key](#-61-the-key) and [specs/a.spec.md](a.spec.md) say, " ++
        "see [RFC](https://x.y).";
    const scanned = try scan(a, line);
    const found = try a.alloc(Found, scanned.len);
    for (scanned, found) |l, *f| f.* = .{ .line = 1, .link = l };
    var out: std.Io.Writer.Allocating = .init(a);
    try writeWithoutTargets(&out.writer, line, found);
    const read = "As [§ 6.1 The key] and [specs/a.spec.md] say, see [RFC](https://x.y).";
    try testing.expectEqualStrings(read, out.written());
    const key = "As The key and  say, see [RFC](https://x.y).";
    try testing.expectEqualStrings(key, try keyed(a, line, found));
    const text = "It [§ 1 A](#-1-a) MUST\nhold [§ 2 B](#-2-b).";
    const dropped = try dropTargets(a, text, std.mem.find(u8, text, "MUST").?);
    try testing.expectEqualStrings("It [§ 1 A] MUST\nhold [§ 2 B].", dropped.text);
    try testing.expectEqualStrings("MUST", dropped.text[dropped.offset..][0..4]);
}

// specrail: verifies specs/format/links.spec.md § 1.2 Escapes
test "a backslash before ASCII punctuation in a link's text stands for it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("a] [b \\c", try unescape(a, "a\\] \\[b \\\\c"));
    const got = try scan(a, "[§ 1 Arrays \\[deprecated\\]](#x)");
    try testing.expectEqualStrings("Arrays [deprecated]", got[0].names.section.title);
}

// specrail: verifies specs/format/links.spec.md § 1.4 Section links
test "a link whose text is a section in reference form, or § and a number and title, names it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const line = "[ § 1.2 Own title ] [specs/a.spec.md § 3 Other] [% 4 Typed] [§ 5]";
    const got = try scan(a, line);
    try testing.expectEqual(@as(usize, 4), got.len);
    const own = got[0].names.section;
    try testing.expectEqualStrings("", own.path);
    try testing.expectEqualStrings("1.2", own.number);
    try testing.expectEqualStrings("Own title", own.title);
    try testing.expectEqualStrings("specs/a.spec.md", got[1].names.section.path);
    try testing.expect(got[2].names.section.alt_sign);
    // A title is part of reference form, so § and a number alone are not.
    try testing.expectEqual(.malformed, std.meta.activeTag(got[3].names));
}

// specrail: verifies specs/format/links.spec.md § 1.4 Section links
test "% stands in for § in a section link, with a path before it or without" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "[§ 1.2 A title](#-12-a-title)", "" },
        .{ "[% 1.2 A title](#-12-a-title)", "" },
        .{ "[ \t% 1.2 A title\t ]", "" },
        .{ "[specs/a.spec.md § 1.2 A title](a.spec.md#-12-a-title)", "specs/a.spec.md" },
        .{ "[specs/a.spec.md % 1.2 A title](a.spec.md#-12-a-title)", "specs/a.spec.md" },
        .{ "[ \tspecs/a.spec.md % 1.2 A title\t ]", "specs/a.spec.md" },
    };
    for (cases) |c| {
        const line, const path = c;
        errdefer std.debug.print("line: {s}\n", .{line});
        const got = try scan(a, line);
        try testing.expectEqual(@as(usize, 1), got.len);
        const section = got[0].names.section;
        try testing.expectEqualStrings(path, section.path);
        try testing.expectEqualStrings("1.2", section.number);
        try testing.expectEqualStrings("A title", section.title);
    }
}

// specrail: verifies specs/format/links.spec.md § 1.4 Section links
test "a link whose text lacks a part of a section's address is no section link" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const texts = [_][]const u8{
        "[1.2 A title]",
        "[§ A title]",
        "[§1.2 A title]",
        "[§ 1.2]",
        "[%1.2 A title]",
        "[% 1.2]",
        "[specs/a.spec.md 1.2 A title]",
        "[specs/a.spec.md § 1.2]",
        "[specs/a.spec.md]",
        "[specs/a.spec.md % 1.2]",
    };
    for (texts) |line| {
        errdefer std.debug.print("line: {s}\n", .{line});
        const got = try scan(a, line);
        try testing.expectEqual(@as(usize, 1), got.len);
        try testing.expect(got[0].names != .section);
    }
}

// specrail: verifies specs/format/links.spec.md § 1.5 File links
test "a link whose text is a path ending in .spec.md names a spec file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const got = try scan(a, "[ specs/a.spec.md ](a.spec.md) [docs/a.md](a.md) [a.spec.mdx](x)");
    try testing.expectEqualStrings("specs/a.spec.md", got[0].names.file);
    try testing.expectEqual(.other, std.meta.activeTag(got[1].names));
    try testing.expectEqual(.other, std.meta.activeTag(got[2].names));
}
