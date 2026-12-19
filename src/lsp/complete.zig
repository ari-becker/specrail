//! Completion for the language server: right after `specrail:`, the words
//! that say what kind of line it is; then spec file paths, and then the
//! headings of the file named, wherever a section is written in reference
//! form: on a reference or citation, after its word, and inside a
//! `dependencies` entry, and in the text of a link in a spec file, whether
//! in its prose or in a reason in a metadata block.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;

const links = @import("../spec/links.zig");
const nav = @import("nav.zig");
const refs = @import("../spec/refs.zig");
const rewrite = @import("../spec/rewrite.zig");
const spec = @import("../spec/spec.zig");
const text = @import("text.zig");
const toml = @import("../spec/toml.zig");

/// LSP's kinds for the three sorts of completion.
const file_kind = 17;
const keyword_kind = 14;
const reference_kind = 18;

/// One completion: what to show, and the edit that inserts it.
pub const Item = struct {
    label: []const u8,
    kind: u8,
    /// What the editor filters by, which is what was typed as written.
    filter: []const u8,
    range: nav.Range,
    insert: []const u8,

    /// Writes the item with the names LSP gives these fields.
    pub fn jsonStringify(item: Item, w: *json.Stringify) json.Stringify.Error!void {
        try w.write(.{
            .label = item.label,
            .kind = item.kind,
            .filterText = item.filter,
            .textEdit = .{ .range = item.range, .newText = item.insert },
        });
    }
};

/// Characters that may come before `specrail:` on a reference or citation.
const prefix_chars = " \t/*#-;%!<({";

/// Where the parts of a reference or citation start, given the line up to
/// the cursor.
const Marked = struct {
    /// The word after the marker.
    word: usize,
    /// The reference form, after the word and the blanks after it; null
    /// while the word is still being typed.
    form: ?usize,
};

fn isBlankChar(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Where the word and the reference form start on a reference or citation,
/// given the line up to the cursor; null when the line is neither there.
fn markedStart(before: []const u8) ?Marked {
    const at = std.mem.find(u8, before, refs.marker) orelse return null;
    for (before[0..at]) |c| {
        if (std.mem.findScalar(u8, prefix_chars, c) == null) return null;
    }
    var word = at + refs.marker.len;
    while (word < before.len and isBlankChar(before[word])) word += 1;
    var end = word;
    while (end < before.len and !isBlankChar(before[end])) end += 1;
    if (end == before.len) return .{ .word = word, .form = null };
    var form = end;
    while (form < before.len and isBlankChar(before[form])) form += 1;
    return .{ .word = word, .form = form };
}

/// The words a file's lines may carry after the marker: a spec file reads
/// only citations.
fn wordsFor(spec_file: bool) []const refs.Kind {
    return if (spec_file) &.{.citation} else &.{ .reference, .citation };
}

/// The words in `kinds` that complete `typed`, each followed by a space,
/// to replace it at `range`.
fn wordItems(
    arena: Allocator,
    typed: []const u8,
    range: nav.Range,
    kinds: []const refs.Kind,
) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(arena);
    for (kinds) |k| {
        if (!std.mem.startsWith(u8, k.word(), typed)) continue;
        try out.append(arena, .{
            .label = k.word(),
            .kind = keyword_kind,
            .filter = k.word(),
            .range = range,
            .insert = try arena.print("{s} ", .{k.word()}),
        });
    }
    return out.toOwnedSlice(arena);
}

/// Whether `word` is one of the words `kinds` allows.
fn allows(kinds: []const refs.Kind, word: []const u8) bool {
    const kind = refs.Kind.of(word) orelse return false;
    for (kinds) |k| {
        if (k == kind) return true;
    }
    return false;
}

/// The key of a `key = value` line, when the line is one.
fn keyOf(line: []const u8) ?[]const u8 {
    const eq = std.mem.findScalar(u8, line, '=') orelse return null;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    if (key.len == 0) return null;
    for (key) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    }
    return key;
}

fn isHeading(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " ");
    const signed = std.mem.find(u8, t, refs.section_sign) != null or
        std.mem.findScalar(u8, t, '%') != null;
    return t.len > 0 and t[0] == '#' and signed;
}

/// `line`, with its ending, without the blanks around it, and without every
/// carriage return at its end, which the parser takes off too.
fn trimmed(line: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.trimEnd(u8, line, "\r\n"), " \t");
}

/// The key whose value line `index` of `lines` lies in, in a metadata block;
/// null outside one. The lines are read as written, since a block being
/// edited may not parse.
fn metadataKey(lines: []const []const u8, index: usize) ?[]const u8 {
    var key: ?[]const u8 = null;
    var i = index + 1;
    // Each step moves one line up, so the loop ends at the top of the file.
    while (i > 0) {
        i -= 1;
        const l = trimmed(lines[i]);
        if (std.mem.startsWith(u8, l, "```")) {
            if (!std.mem.eql(u8, l, "```toml")) return null;
            // The block is a metadata block: the first thing after a heading.
            var above = i;
            while (above > 0) {
                above -= 1;
                const prev = trimmed(lines[above]);
                if (prev.len > 0) return if (isHeading(prev)) key else null;
            }
            return null;
        }
        if (key == null) key = keyOf(l);
    }
    return null;
}

/// Whether line `index` of `lines` lies in the `dependencies` value of a
/// metadata block.
fn inDependencies(lines: []const []const u8, index: usize) bool {
    return std.mem.eql(u8, metadataKey(lines, index) orelse return false, "dependencies");
}

/// Whether line `index` of `lines` holds a reason in a metadata block, which
/// names sections with links.
fn inReason(lines: []const []const u8, index: usize) bool {
    return spec.isReason(metadataKey(lines, index) orelse return false);
}

/// How a reference form is written: on a reference line as it is, in a
/// dependency entry's TOML string, of either kind, or in a link's text, in
/// prose or in a reason's TOML string, of either kind.
const Quoting = enum {
    basic,
    basic_link,
    link,
    literal,
    literal_link,
    none,

    /// How a link's text is written in a string written with `q`.
    fn linked(q: Quoting) Quoting {
        return switch (q) {
            .basic => .basic_link,
            .literal => .literal_link,
            .basic_link, .link, .literal_link, .none => .link,
        };
    }
};

/// Where a dependency entry's reference form starts, and the kind of string
/// it is written in.
const Entry = struct {
    start: usize,
    quoting: Quoting,
};

/// The dependency entry the cursor is in, given the line up to the cursor:
/// its form starts just after the quote that opens the string, read as TOML
/// reads it, so that a quote the string escapes, or a quote of the other
/// kind, ends nothing. Null when the cursor is not in a string.
fn entryStart(before: []const u8) ?Entry {
    var open: ?Entry = null;
    var i: usize = 0;
    while (i < before.len) : (i += 1) {
        const c = before[i];
        if (open) |o| {
            const close: u8 = if (o.quoting == .basic) '"' else '\'';
            if (o.quoting == .basic and c == '\\') {
                i += 1;
            } else if (c == close) {
                open = null;
            }
        } else if (c == '"' or c == '\'') {
            open = .{ .start = i + 1, .quoting = if (c == '"') .basic else .literal };
        }
    }
    return open;
}

/// The completions at byte `byte` of line `index`, counted from 0, of the
/// file at `path`.
pub fn complete(
    ix: *const nav.Index,
    arena: Allocator,
    path: []const u8,
    index: u32,
    byte: usize,
) Allocator.Error![]const Item {
    const content = ix.contents.get(path) orelse return &.{};
    const line = text.lineAt(content, index);
    const before = line[0..@min(byte, line.len)];
    const spec_file = ix.analysis.file(path) != null;
    if (spec_file) {
        const lines = try rewrite.splitLines(arena, content);
        if (index < lines.len and inDependencies(lines, index)) {
            const entry = entryStart(before) orelse return &.{};
            const span: Span = .{ .start = entry.start, .end = before.len };
            const quoting = entry.quoting;
            const t: Typing = .{ .line = line, .index = index, .span = span, .quoting = quoting };
            return forms(ix, arena, t);
        }
        var quoting: Quoting = .none;
        var opened: usize = 0;
        if (index < lines.len and inReason(lines, index)) {
            const entry = entryStart(before) orelse return &.{};
            quoting = entry.quoting;
            opened = entry.start;
        }
        if (linkTextStart(before[opened..])) |start| {
            const span: Span = .{ .start = opened + start, .end = before.len };
            const how = quoting.linked();
            const t: Typing = .{ .line = line, .index = index, .span = span, .quoting = how };
            return linkForms(ix, arena, path, t);
        }
    }
    const marked = markedStart(before) orelse return &.{};
    const kinds = wordsFor(spec_file);
    const from = marked.form orelse {
        const range = rangeOf(ix, line, index, .{ .start = marked.word, .end = before.len });
        return wordItems(arena, before[marked.word..], range, kinds);
    };
    if (!allows(kinds, std.mem.trimEnd(u8, before[marked.word..from], " \t"))) return &.{};
    const span: Span = .{ .start = from, .end = before.len };
    const t: Typing = .{
        .line = line,
        .index = index,
        .opening = before[0..marked.word],
        .span = span,
        .quoting = .none,
    };
    return forms(ix, arena, t);
}

/// Where the text of a link being typed starts in `before`, the line up to
/// the cursor: after the last `[` that opens a link and that no `]` closes
/// before the cursor. Null when the cursor is in no link's text.
fn linkTextStart(before: []const u8) ?usize {
    var i = before.len;
    var closes: usize = 0;
    while (i > 0) {
        i -= 1;
        switch (before[i]) {
            ']' => closes += 1,
            '[' => {
                const escaped = i > 0 and before[i - 1] == '\\';
                if (escaped) continue;
                if (closes > 0) {
                    closes -= 1;
                    continue;
                }
                if (i > 0 and before[i - 1] == '!') return null;
                return i + 1;
            },
            '(', ')' => if (closes == 0) return null,
            else => {},
        }
    }
    return null;
}

/// In the text of a link in the spec file at `own`: the headings of that
/// file after a section sign at the start, and otherwise what a reference
/// form being typed is offered.
fn linkForms(
    ix: *const nav.Index,
    arena: Allocator,
    own: []const u8,
    t: Typing,
) Allocator.Error![]const Item {
    const typed = t.line[t.span.start..t.span.end];
    const lead = std.mem.trimStart(u8, typed, " \t");
    const own_sign = std.mem.startsWith(u8, lead, refs.section_sign) or
        std.mem.startsWith(u8, lead, "%");
    if (!own_sign) return forms(ix, arena, t);
    const file = ix.analysis.file(own) orelse return &.{};
    const at = t.span.start + (typed.len - lead.len);
    const written = if (lead[0] == '%') "%" else refs.section_sign;
    const range = rangeOf(ix, t.line, t.index, .{ .start = at, .end = t.span.end });
    return headingItems(arena, file, .{
        .after = t.line[t.span.end..],
        .opening = "",
        .quoting = t.quoting,
        .range = range,
        .written = written,
    });
}

/// The part of a line being completed, in bytes.
const Span = struct {
    start: usize,
    end: usize,
};

/// A reference form being typed: the line, counted from 0, the part of it
/// typed so far, how the form is written there, and on a reference or
/// citation, the text before its word, where a block comment may open.
const Typing = struct {
    index: u32,
    line: []const u8,
    opening: []const u8 = "",
    quoting: Quoting,
    span: Span,
};

/// Where `sign` first follows a blank in `typed`.
fn afterBlank(typed: []const u8, sign: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.findPos(u8, typed, from, sign)) |at| : (from = at + 1) {
        if (at > 0 and isBlankChar(typed[at - 1])) return at;
    }
    return null;
}

/// Where the section sign is in `typed`, a reference form being typed: the
/// first `§` that follows a blank, as in reference form, which ends the path
/// there, or else the first such `%`, which may yet be followed by a number.
fn signAt(typed: []const u8) ?usize {
    return afterBlank(typed, refs.section_sign) orelse afterBlank(typed, "%");
}

/// `s` as a reference form written with `quoting` must hold it: escaped in a
/// basic string, and as it is elsewhere. Null when a literal string, which
/// escapes nothing, cannot hold it.
fn quoted(arena: Allocator, s: []const u8, quoting: Quoting) Allocator.Error!?[]const u8 {
    return switch (quoting) {
        .basic => try rewrite.basicInner(arena, s),
        .basic_link => try rewrite.basicInner(arena, try rewrite.escapeTitle(arena, s)),
        .link => try rewrite.escapeTitle(arena, s),
        .literal => if (rewrite.fitsQuotes('\'', s)) s else null,
        .literal_link => if (rewrite.fitsQuotes('\'', s))
            try rewrite.escapeTitle(arena, s)
        else
            null,
        .none => s,
    };
}

/// `s`, typed in a reference form written with `quoting`, as TOML reads it;
/// as it is when it does not read, as while an escape is being typed.
fn unescaped(arena: Allocator, s: []const u8, quoting: Quoting) Allocator.Error![]const u8 {
    return switch (quoting) {
        .basic => readBasic(arena, s),
        .basic_link => links.unescape(arena, try readBasic(arena, s)),
        .link, .literal_link => links.unescape(arena, s),
        .literal, .none => s,
    };
}

/// `s`, typed between the quotes of a basic string, as TOML reads it; as it
/// is when it does not read.
fn readBasic(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, s, '\\') == null) return s;
    const doc = try std.mem.concat(arena, u8, &.{ "k = \"", s, "\"" });
    return switch (try toml.parse(arena, doc)) {
        .ok => |d| if (d.get("k")) |e| e.value.string else s,
        .err => s,
    };
}

/// Spec file paths, or, once a section sign follows the path, the headings
/// of that spec file, as the form being typed must hold them.
fn forms(ix: *const nav.Index, arena: Allocator, t: Typing) Allocator.Error![]const Item {
    const typed = t.line[t.span.start..t.span.end];
    if (signAt(typed)) |at| {
        const path = try unescaped(arena, std.mem.trim(u8, typed[0..at], " \t"), t.quoting);
        const file = ix.analysis.file(path) orelse return &.{};
        const written = if (typed[at] == '%') "%" else refs.section_sign;
        const after_path: Span = .{ .start = t.span.start + at, .end = t.span.end };
        const range = rangeOf(ix, t.line, t.index, after_path);
        const how: Headings = .{
            .written = written,
            .range = range,
            .quoting = t.quoting,
            .opening = t.opening,
            .after = t.line[t.span.end..],
        };
        return headingItems(arena, file, how);
    }
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(arena);
    const range = rangeOf(ix, t.line, t.index, t.span);
    files: for (ix.analysis.specs) |file| {
        const insert = (try quoted(arena, file.path, t.quoting)) orelse continue :files;
        const item: Item = .{
            .label = file.path,
            .kind = file_kind,
            .filter = insert,
            .range = range,
            .insert = insert,
        };
        try out.append(arena, item);
    }
    return out.toOwnedSlice(arena);
}

/// How the headings of a spec file are offered: after the section sign as
/// typed, to replace `range`, as a form written with `quoting` holds them,
/// on a line whose text before its word is `opening`, and after the cursor
/// `after`.
const Headings = struct {
    after: []const u8,
    opening: []const u8,
    quoting: Quoting,
    range: nav.Range,
    written: []const u8,
};

/// The headings of `file` that a form written as `how` says can hold.
fn headingItems(
    arena: Allocator,
    file: *const spec.SpecFile,
    how: Headings,
) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(arena);
    sections: for (file.sections) |s| {
        const label = try arena.print("{s} {s} {s}", .{ refs.section_sign, s.number, s.title });
        // A title that ends in the closer of the line's comment keeps it.
        const closer = refs.closerEnding(how.opening, s.title);
        const closed = try rewrite.closeTitle(arena, label, closer, how.after);
        const insert = (try quoted(arena, closed, how.quoting)) orelse continue :sections;
        const typed = try arena.print("{s} {s} {s}", .{ how.written, s.number, s.title });
        try out.append(arena, .{
            .label = label,
            .kind = reference_kind,
            .filter = (try quoted(arena, typed, how.quoting)) orelse insert,
            .range = how.range,
            .insert = insert,
        });
    }
    return out.toOwnedSlice(arena);
}

fn rangeOf(ix: *const nav.Index, line: []const u8, index: u32, span: Span) nav.Range {
    return .{
        .start = .{ .line = index, .character = text.column(line, span.start, ix.encoding) },
        .end = .{ .line = index, .character = text.column(line, span.end, ix.encoding) },
    };
}

test "a word follows specrail: behind comment markers only, and a form follows the word" {
    const expectEqual = std.testing.expectEqual;
    const verifies = markedStart("// specrail: verifies specs/a").?;
    try expectEqual(Marked{ .word = 13, .form = 22 }, verifies);
    try expectEqual(Marked{ .word = 13, .form = 18 }, markedStart("// specrail: see  ").?);
    try expectEqual(Marked{ .word = 15, .form = null }, markedStart("<!-- specrail: ").?);
    try expectEqual(Marked{ .word = 13, .form = null }, markedStart("// specrail: veri").?);
    try expectEqual(@as(?Marked, null), markedStart("const x = \"specrail: "));
    try expectEqual(@as(?Marked, null), markedStart("// a note"));
}

test "a dependency entry is found by the lines above it, even unparsed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const content =
        \\## § 1.1 Waits
        \\```toml
        \\status       = "planned"
        \\dependencies = [
        \\  "specs/a.spec.md § 1
        \\x-note = "specs
        \\```
        \\```toml
        \\dependencies = ["specs
    ;
    const lines = try rewrite.splitLines(arena_state.allocator(), content);
    try std.testing.expect(inDependencies(lines, 3));
    try std.testing.expect(inDependencies(lines, 4));
    try std.testing.expect(!inDependencies(lines, 5));
    try std.testing.expect(!inDependencies(lines, 2));
    // A toml block that does not follow a heading is not metadata.
    try std.testing.expect(!inDependencies(lines, 8));
    try std.testing.expectEqual(@as(usize, 3), entryStart("  \"spe").?.start);
    try std.testing.expectEqual(@as(?Entry, null), entryStart("  \"specs/a.spec.md § 1 One\","));
}

test "a dependency entry is found past lines that end in carriage returns" {
    // The parser takes every carriage return off the end of a line, so to it
    // ```toml\r\r opens a metadata block, and \r\r is a blank line.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, usize }{
        .{ "# § 1 Waits\n```toml\r\r\ndependencies = [\n  \"specs/a.spec.md § 1\n", 3 },
        .{ "# § 1 Waits\n\r\r\n```toml\ndependencies = [\n  \"specs/a.spec.md § 1\n", 4 },
    };
    for (cases) |c| {
        const whole = try std.mem.concat(arena, u8, &.{ c[0], "\",\n]\n```\nIt MUST wait.\n" });
        var found: diag.List = .empty;
        const file = try spec.parse(arena, "specs/b.spec.md", whole, .default, &found);
        try std.testing.expect(file.sections[0].metadata != null);
        const lines = try rewrite.splitLines(arena, c[0]);
        try std.testing.expect(inDependencies(lines, c[1]));
    }
}

/// The inserts completion offers at the end of `line`, a dependency entry
/// of a spec file whose sections are titled `It's` and `say "hi" \o/`.
fn entryInserts(arena: Allocator, line: []const u8) ![]const []const u8 {
    const titled = "# § 1 It's\n\nIt MUST be.\n\n# § 2 say \"hi\" \\o/\n\nIt MUST be.\n";
    const asking = try std.mem.concat(arena, u8, &.{ "# § 1 Waits\n```toml\n", line, "\n```\n" });
    const specs = [_]project.SourceFile{
        .{ .path = "specs/a.spec.md", .content = titled },
        .{ .path = "specs/b.spec.md", .content = asking },
    };
    const proj: project.Project = .{
        .root = "/nonexistent/specrail-test",
        .config = .{ .spec_root = "specs" },
        .spec_files = &specs,
        .source_files = &.{},
    };
    const ix = try nav.Index.build(arena, proj, .utf8, 0);
    const items = try complete(&ix, arena, "specs/b.spec.md", 2, line.len);
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *insert| insert.* = item.insert;
    return out;
}

/// Expects completion at the end of the dependency entry `line` to offer
/// `want`, in order.
fn expectInserts(arena: Allocator, line: []const u8, want: []const []const u8) !void {
    const got = try entryInserts(arena, line);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

/// What completion offers at the end of `line`, the third line of a spec
/// file beside `specs/b.spec.md`, as it inserts them.
fn linkInserts(arena: Allocator, line: []const u8) ![]const []const u8 {
    const content = try std.mem.concat(arena, u8, &.{ "# § 1 One\n\n", line, "\n" });
    const specs = [_]project.SourceFile{
        .{ .path = "specs/a.spec.md", .content = content },
        .{ .path = "specs/b.spec.md", .content = "# § 1 Bee [x]\n\nIt MUST buzz.\n" },
    };
    const proj: project.Project = .{
        .root = "/nonexistent/specrail-test",
        .config = .{ .spec_root = "specs" },
        .spec_files = &specs,
        .source_files = &.{},
    };
    const ix = try nav.Index.build(arena, proj, .utf8, 0);
    const items = try complete(&ix, arena, "specs/a.spec.md", 2, line.len);
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *insert| insert.* = item.insert;
    return out;
}

// specrail: verifies specs/format/links.spec.md § 7.11 Completion
test "completion in a link's text offers paths, then the headings of the file named" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const paths = try linkInserts(arena, "See [spe");
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("specs/a.spec.md", paths[0]);
    // A title's brackets are escaped, as a link's text holds them.
    const other = try linkInserts(arena, "See [specs/b.spec.md § ");
    try std.testing.expectEqualStrings("§ 1 Bee \\[x\\]", other[0]);
    const own = try linkInserts(arena, "See [§ ");
    try std.testing.expectEqual(@as(usize, 1), own.len);
    try std.testing.expectEqualStrings("§ 1 One", own[0]);
    // Past the text, or in an image's, nothing is offered.
    try std.testing.expectEqual(@as(usize, 0), (try linkInserts(arena, "See [§ 1 One](#")).len);
    try std.testing.expectEqual(@as(usize, 0), (try linkInserts(arena, "See ![spe")).len);
}

/// What completion offers at the end of `line`, in a metadata block of a
/// spec file beside one with a title that needs escapes, as it inserts them.
fn reasonInserts(arena: Allocator, line: []const u8) ![]const []const u8 {
    const content = try std.mem.concat(arena, u8, &.{ "# § 1 One\n```toml\n", line, "\n```\n" });
    const specs = [_]project.SourceFile{
        .{ .path = "specs/a.spec.md", .content = content },
        .{ .path = "specs/b.spec.md", .content = "# § 1 Say \"hi\" [x]\n\nIt MUST buzz.\n" },
    };
    const ix = try nav.Index.build(arena, .{
        .root = "/nonexistent/specrail-test",
        .config = .{ .spec_root = "specs" },
        .spec_files = &specs,
        .source_files = &.{},
    }, .utf8, 0);
    const items = try complete(&ix, arena, "specs/a.spec.md", 2, line.len);
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *insert| insert.* = item.insert;
    return out;
}

// specrail: verifies specs/format/links.spec.md § 9.13 Completion in reasons
test "completion in a link in a reason offers paths and headings, escaped for its string" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const expectEqual = std.testing.expectEqual;
    const expectEqualStrings = std.testing.expectEqualStrings;
    const paths = try reasonInserts(arena, "excluded_ios = \"as [spe");
    try expectEqual(@as(usize, 2), paths.len);
    try expectEqualStrings("specs/b.spec.md", paths[1]);
    const own = try reasonInserts(arena, "unjudged = \"as [§ ");
    try expectEqual(@as(usize, 1), own.len);
    try expectEqualStrings("§ 1 One", own[0]);
    // The link escapes the brackets, and a basic string the quotes and the
    // backslashes; a literal string escapes nothing.
    const basic = try reasonInserts(arena, "unjudged = \"as [specs/b.spec.md § ");
    try expectEqual(@as(usize, 1), basic.len);
    try expectEqualStrings("§ 1 Say \\\"hi\\\" \\\\[x\\\\]", basic[0]);
    const literal = try reasonInserts(arena, "unjudged_ios = 'as [specs/b.spec.md § ");
    try expectEqualStrings("§ 1 Say \"hi\" \\[x\\]", literal[0]);
    // Outside a link, and once the string is closed, nothing is offered.
    try expectEqual(@as(usize, 0), (try reasonInserts(arena, "unjudged = \"spe")).len);
    try expectEqual(@as(usize, 0), (try reasonInserts(arena, "unjudged = \"[spe\" ")).len);
}

// specrail: verifies specs/format/links.spec.md § 9.13 Completion in reasons
test "a link in a reason completes to what the same link in prose does, but for TOML's escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const specs = [_]project.SourceFile{
        .{ .path = "specs/a.spec.md", .content = "" },
        .{
            .path = "specs/b.spec.md",
            .content = "# § 1 Say \"hi\" [x]\n\n## § 1.1 A \\ B\n\nIt MUST buzz.\n",
        },
    };
    const typed = [_][]const u8{
        "as [", "as [spe",
        "as [§ ",
        "[specs/b.spec.md § ",
        "spe",
        "[a] § ",
    };
    for (typed) |before| {
        errdefer std.debug.print("typed: {s}\n", .{before});
        var offered: [3][]const []const u8 = undefined;
        // In prose, in a basic string and in a literal one.
        const lines = [_][]const u8{ "", "unjudged = \"", "excluded_ios = '" };
        for (lines, &offered) |start, *inserts| {
            const line = try std.mem.concat(arena, u8, &.{ start, before });
            const fence = if (start.len > 0) "```" else "";
            const open = if (start.len > 0) "```toml" else "";
            var files = specs;
            const around = "# § 1 One\n{s}\n{s}\n{s}\n";
            files[0].content = try arena.print(around, .{ open, line, fence });
            const ix = try nav.Index.build(arena, .{
                .root = "/nonexistent/specrail-test",
                .config = .{ .spec_root = "specs" },
                .spec_files = &files,
                .source_files = &.{},
            }, .utf8, 0);
            const items = try complete(&ix, arena, "specs/a.spec.md", 2, line.len);
            const out = try arena.alloc([]const u8, items.len);
            for (items, out) |item, *insert| insert.* = item.insert;
            inserts.* = out;
        }
        const prose, const basic, const literal = offered;
        try std.testing.expectEqualDeep(prose, literal);
        try std.testing.expectEqual(prose.len, basic.len);
        for (prose, basic) |plain, escaped| {
            // A basic string escapes each backslash, and then each quote.
            const slashes = try std.mem.replaceOwned(u8, arena, plain, "\\", "\\\\");
            const want = try std.mem.replaceOwned(u8, arena, slashes, "\"", "\\\"");
            try std.testing.expectEqualStrings(want, escaped);
        }
        // There is something to offer in a link, and nothing outside one.
        const in_link = std.mem.find(u8, before, "[a]") == null and before[0] != 's';
        try std.testing.expectEqual(in_link, prose.len > 0);
    }
}

// specrail: verifies specs/lsp.spec.md § 2.4 Completion
test "completion in a dependency entry reads its string as TOML does, and writes what it holds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A basic string escapes what it must.
    const escaped = [_][]const u8{ "§ 1 It's", "§ 2 say \\\"hi\\\" \\\\o/" };
    try expectInserts(arena, "dependencies = [\"specs/a.spec.md § ", &escaped);
    // A quote it escapes, or one of the other kind, does not end it.
    try expectInserts(arena, "dependencies = [\"specs/a.spec.md § 2 say \\\"hi", &escaped);
    try expectInserts(arena, "dependencies = [\"specs/a.spec.md § 1 It'", &escaped);
    // A literal string escapes nothing, and so cannot hold a title with `'`.
    const as_is = [_][]const u8{"§ 2 say \"hi\" \\o/"};
    try expectInserts(arena, "dependencies = ['specs/a.spec.md § ", &as_is);
    // Once the string is closed, the cursor is in no entry.
    try expectInserts(arena, "dependencies = [\"specs/a.spec.md\", ", &.{});
}

// specrail: verifies specs/format/references.spec.md § 1.4 Block comment closers
test "completion keeps a title's closer on a line that opens the comment" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const specs = [_]project.SourceFile{
        .{ .path = "specs/a.spec.md", .content = "# § 1 x -->\n\nIt MUST be.\n" },
    };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "<!-- specrail: see specs/a.spec.md § ", "§ 1 x --> -->" },
        .{ "<!-- specrail: see specs/a.spec.md § -->", "§ 1 x -->" },
        .{ "// specrail: see specs/a.spec.md § ", "§ 1 x -->" },
    };
    for (cases) |c| {
        const sources = [_]project.SourceFile{.{ .path = "src/t.zig", .content = c[0] }};
        const proj: project.Project = .{
            .root = "/nonexistent/specrail-test",
            .config = .{ .spec_root = "specs" },
            .spec_files = &specs,
            .source_files = &sources,
        };
        const ix = try nav.Index.build(arena, proj, .utf8, 0);
        const cursor = (std.mem.find(u8, c[0], "§ ") orelse return error.TestUnexpectedResult) + 3;
        const items = try complete(&ix, arena, "src/t.zig", 0, cursor);
        try std.testing.expectEqual(@as(usize, 1), items.len);
        try std.testing.expectEqualStrings(c[1], items[0].insert);
    }
}

// ---------------------------------------------------------------- fuzz tests

const testing = std.testing;

const diag = @import("../diag.zig");
const edit = @import("../refactor/edit.zig");
const fuzzing = @import("../testing/fuzzing.zig");
const project = @import("../project.zig");

const fuzzed = edit.fuzzed;

/// The comment markers a made-up reference line starts with; the last is
/// not one, so its line is no reference line.
const line_starts = [_][]const u8{ "// ", "# ", "-- ", "<!-- ", "/* ", "  ", "x = \"" };

/// A reference form cut short: part of a spec file's path, or its whole
/// path and a section sign, then maybe part of one of its headings, or the
/// path of no spec file.
fn partialForm(smith: *testing.Smith, arena: Allocator, ix: *const nav.Index) ![]const u8 {
    const file = &ix.analysis.specs[smith.index(ix.analysis.specs.len)];
    const path = if (smith.boolWeighted(7, 1)) "specs/none.spec.md" else file.path;
    // A seed read back says no to every choice, so this one also turns on the
    // made-up file, for seeds to try both sides.
    const cut_path = smith.value(bool) != (file.sections.len % 2 == 0);
    if (cut_path) return path[0..smith.index(path.len + 1)];
    const sign = if (smith.value(bool)) "%" else refs.section_sign;
    var heading: []const u8 = "";
    if (file.sections.len > 0) {
        const s = file.sections[smith.index(file.sections.len)];
        heading = try arena.print("{s} {s}", .{ s.number, s.title });
    }
    const spaces = if (smith.value(bool)) " " else "  ";
    // An editor's text is UTF-8, so the cut falls between characters.
    var cut = smith.index(heading.len + 1);
    while (cut < heading.len and heading[cut] & 0xc0 == 0x80) cut -= 1;
    const typed = heading[0..cut];
    return arena.print("{s}{s}{s} {s}", .{ path, spaces, sign, typed });
}

/// What completion should offer for `typed`, the reference form so far.
const Expected = union(enum) {
    headings: *const spec.SpecFile,
    nothing,
    paths,
};

fn expected(ix: *const nav.Index, typed: []const u8) Expected {
    const at = signAt(typed) orelse return .paths;
    const file = ix.analysis.file(std.mem.trim(u8, typed[0..at], " \t")) orelse return .nothing;
    return .{ .headings = file };
}

/// `line` with `item` made, as an editor makes it.
fn applied(arena: Allocator, line: []const u8, item: Item, encoding: text.Encoding) ![]const u8 {
    const start = text.byteOffset(line, item.range.start.character, encoding);
    const end = text.byteOffset(line, item.range.end.character, encoding);
    return std.mem.concat(arena, u8, &.{ line[0..start], item.insert, line[end..] });
}

/// Whether `form` names a section of `file` exactly.
fn namesExactly(file: *const spec.SpecFile, form: refs.Form) bool {
    if (!std.mem.eql(u8, form.path, file.path)) return false;
    for (file.sections) |s| {
        if (std.mem.eql(u8, s.number, form.number) and std.mem.eql(u8, s.title, form.title)) {
            return true;
        }
    }
    return false;
}

/// Where the made-up completion is asked for: the file, its line, the text
/// of the line, and the bytes of it before the cursor.
const Ask = struct {
    path: []const u8,
    index: u32,
    line: []const u8,
    cursor: usize,
    /// The form completed lies between this byte and the cursor.
    form_start: usize,
};

/// A project with one more file, which holds a reference form cut short:
/// on a reference line, or in a dependency entry of a spec file.
fn askingProject(
    smith: *testing.Smith,
    arena: Allocator,
    before: project.Project,
    partial: []const u8,
) !struct { project.Project, Ask } {
    var proj = before;
    // A seed read back says no to every choice, so this one also turns on the
    // made-up project, for seeds to try both kinds of line.
    const on_reference_line = smith.value(bool) != (before.source_files[0].content.len % 2 == 0);
    if (on_reference_line) {
        const start = fuzzing.pick(smith, &line_starts);
        const word = if (smith.value(bool)) "see " else "verifies ";
        const line = try arena.print("{s}specrail: {s}{s}", .{ start, word, partial });
        const sources = try std.mem.concat(arena, project.SourceFile, &.{
            before.source_files,
            &.{.{ .path = "src/asked.zig", .content = line }},
        });
        proj.source_files = sources;
        const form_start = start.len + "specrail: ".len + word.len;
        const ask: Ask = .{
            .path = "src/asked.zig",
            .index = 0,
            .line = line,
            .cursor = line.len,
            .form_start = form_start,
        };
        return .{ proj, ask };
    }
    // The form is typed as a basic string holds it.
    const entry = "dependencies = [\"";
    const typed = try rewrite.basicInner(arena, partial);
    const line = try arena.print("{s}{s}\"]", .{ entry, typed });
    const content = try arena.print("# § 1 Waits\n```toml\n{s}\n```\n\nIt MUST wait.\n", .{line});
    const specs = try std.mem.concat(arena, project.SourceFile, &.{
        before.spec_files,
        &.{.{ .path = "specs/asked.spec.md", .content = content }},
    });
    proj.spec_files = specs;
    const cursor = entry.len + typed.len;
    const ask: Ask = .{
        .path = "specs/asked.spec.md",
        .index = 2,
        .line = line,
        .cursor = cursor,
        .form_start = entry.len,
    };
    return .{ proj, ask };
}

/// The reference form on `line`, a reference line or a dependency entry,
/// once completed.
fn formOn(arena: Allocator, line: []const u8, ask: Ask) !?refs.Form {
    if (std.mem.endsWith(u8, ask.path, ".spec.md")) {
        const doc = switch (try toml.parse(arena, line)) {
            .ok => |doc| doc,
            .err => return null,
        };
        const items = (doc.get("dependencies") orelse return null).value.array;
        if (items.len != 1) return null;
        return switch (refs.parseForm(items[0].value.string, .required)) {
            .ok => |f| f,
            .err => null,
        };
    }
    const found = refs.scanLine(line) orelse return null;
    return switch (found.result) {
        .ok => |f| f,
        .err => null,
    };
}

/// Completing a reference form cut short offers every spec file path before
/// a section sign, and after one every heading of the file named, each of
/// which, once made, names its section exactly; anywhere else, nothing.
fn completeAForm(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try fuzzed.madeUp(smith, arena);
    const encoding: text.Encoding = if (smith.value(bool)) .utf16 else .utf8;
    const partial = try partialForm(smith, arena, &try nav.Index.build(arena, before, encoding, 0));
    const proj, const ask = try askingProject(smith, arena, before, partial);
    const ix = try nav.Index.build(arena, proj, encoding, 0);
    const items = try complete(&ix, arena, ask.path, ask.index, ask.cursor);
    const shown = .{ ask.line, ask.cursor, items.len };
    errdefer std.debug.print("completing '{s}' at byte {d}: {d} items\n", shown);
    const reference_line = std.mem.endsWith(u8, ask.path, ".spec.md") or
        !std.mem.startsWith(u8, ask.line, "x = ");
    const want: Expected = if (reference_line) expected(&ix, partial) else .nothing;
    switch (want) {
        .nothing => try testing.expectEqual(@as(usize, 0), items.len),
        .paths => try testing.expectEqual(ix.analysis.specs.len, items.len),
        .headings => |file| try testing.expectEqual(file.sections.len, items.len),
    }
    const cursor_column = text.column(ask.line, ask.cursor, encoding);
    for (items) |item| {
        try testing.expectEqual(ask.index, item.range.start.line);
        try testing.expectEqual(ask.index, item.range.end.line);
        try testing.expectEqual(cursor_column, item.range.end.character);
        const made = try applied(arena, ask.line, item, encoding);
        switch (want) {
            .nothing => unreachable,
            .paths => {
                try testing.expect(ix.analysis.file(item.insert) != null);
                const at = text.byteOffset(ask.line, item.range.start.character, encoding);
                try testing.expectEqual(ask.form_start, at);
            },
            .headings => |file| {
                const form = (try formOn(arena, made, ask)) orelse
                    return error.TestUnexpectedResult;
                try testing.expect(namesExactly(file, form));
            },
        }
    }
}

// specrail: see specs/lsp.spec.md § 1.4 Position encoding
// specrail: see specs/lsp.spec.md § 2.4 Completion
test "fuzz: completing a reference or dependency names a section exactly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, completeAForm, .{ .corpus = corpus });
}

/// Completion anywhere in any file offers only edits that replace text on
/// the cursor's line, up to the cursor.
fn completeAnywhere(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const proj = try fuzzed.madeUp(smith, arena);
    const encoding: text.Encoding = if (smith.value(bool)) .utf16 else .utf8;
    const ix = try nav.Index.build(arena, proj, encoding, 0);
    const paths = fuzzing.spec_paths ++ [_][]const u8{ "src/t.zig", "src/none.zig" };
    const path = fuzzing.pick(smith, &paths);
    const index = smith.valueRangeAtMost(u32, 0, 40);
    const byte: usize = smith.valueRangeAtMost(u8, 0, 120);
    const items = try complete(&ix, arena, path, index, byte);
    const line = text.lineAt(ix.contents.get(path) orelse "", index);
    const cursor_column = text.column(line, @min(byte, line.len), encoding);
    for (items) |item| {
        try testing.expectEqual(index, item.range.start.line);
        try testing.expectEqual(index, item.range.end.line);
        try testing.expect(item.range.start.character <= item.range.end.character);
        try testing.expectEqual(cursor_column, item.range.end.character);
    }
}

// specrail: see specs/lsp.spec.md § 2.4 Completion
test "fuzz: completion anywhere edits only up to the cursor" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, completeAnywhere, .{ .corpus = corpus });
}
