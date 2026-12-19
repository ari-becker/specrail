//! Spec files: context, the `---` separator, numbered sections, metadata
//! blocks, and the checks that need only one file.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const date = @import("date.zig");
const diag = @import("../diag.zig");
const document = @import("../markdown/blocks.zig");
const flavors = @import("../markdown/flavors.zig");
const links = @import("links.zig");
const refs = @import("refs.zig");
const toml = @import("toml.zig");

/// Where a section is in its lifecycle. A section with no status is done.
pub const Status = enum {
    done,
    in_progress,
    planned,
    /// Built, but no test proves it yet.
    unverified,

    /// The status as written in metadata blocks.
    pub fn name(s: Status) []const u8 {
        return switch (s) {
            .done => "done",
            .in_progress => "in-progress",
            .planned => "planned",
            .unverified => "unverified",
        };
    }

    /// Reads a status as written in metadata blocks; null for anything else.
    pub fn parse(s: []const u8) ?Status {
        if (std.mem.eql(u8, s, "planned")) return .planned;
        if (std.mem.eql(u8, s, "in-progress")) return .in_progress;
        if (std.mem.eql(u8, s, "unverified")) return .unverified;
        if (std.mem.eql(u8, s, "done")) return .done;
        return null;
    }

    /// Whether a section with this effective status is in the product:
    /// `done`, or `unverified`.
    pub fn isBuilt(s: Status) bool {
        return switch (s) {
            .done, .unverified => true,
            .in_progress, .planned => false,
        };
    }

    /// How far the work has come: `planned`, then `in-progress`, then
    /// `unverified`, then `done`.
    pub fn progress(s: Status) u8 {
        return switch (s) {
            .planned => 0,
            .in_progress => 1,
            .unverified => 2,
            .done => 3,
        };
    }

    /// The less finished of two statuses.
    pub fn lessFinished(a: Status, b: Status) Status {
        return if (b.progress() < a.progress()) b else a;
    }
};

/// One entry of a section's `dependencies`.
pub const Dependency = struct {
    form: refs.Form,
    line: u32,
    column: u32,
};

/// A name in a metadata block, and where it is written.
pub const Name = struct {
    name: []const u8,
    line: u32,
    column: u32,
};

/// A key that joins one of a few keys to a platform's name with `_`, such as
/// `status_ios`: what the key says of the section, for that platform alone.
pub const PlatformKey = struct {
    base: Base,
    /// The platform's name, after the `_`.
    platform: []const u8,
    /// 1-based position of the key.
    line: u32,
    column: u32,
    value: Value,

    /// The keys a platform's name can follow.
    pub const Base = enum {
        assigned,
        assigned_until,
        due,
        excluded,
        status,
        unjudged,

        /// The key as written, before the `_`.
        pub fn name(b: Base) []const u8 {
            return switch (b) {
                .assigned => "assigned",
                .assigned_until => "assigned-until",
                .due => "due",
                .excluded => "excluded",
                .status => "status",
                .unjudged => "unjudged",
            };
        }

        /// Where fmt writes the key among a platform's keys: `excluded`,
        /// `status`, `due`, `assigned`, `assigned-until`, `unjudged`.
        pub fn rank(b: Base) u8 {
            return switch (b) {
                .excluded => 0,
                .status => 1,
                .due => 2,
                .assigned => 3,
                .assigned_until => 4,
                .unjudged => 5,
            };
        }

        /// Whether the key holds a reason: why the platform, or the cell's
        /// verdict, is left out.
        pub fn isReason(b: Base) bool {
            return b == .excluded or b == .unjudged;
        }

        /// The base `text` names; null for any other text.
        pub fn parse(text: []const u8) ?Base {
            for (std.enums.values(Base)) |b| {
                if (std.mem.eql(u8, text, b.name())) return b;
            }
            return null;
        }
    };

    /// What the key holds: a status, a due date, a reason or an assignee, or
    /// an expiry.
    pub const Value = union(enum) {
        due: date.Date,
        status: Status,
        text: []const u8,
        until: toml.DateTime,
    };

    /// The key as written, such as `status_ios`.
    pub fn key(k: PlatformKey, arena: Allocator) Allocator.Error![]const u8 {
        return arena.print("{s}_{s}", .{ k.base.name(), k.platform });
    }
};

/// A metadata key split at its `_`: the key before it, and the platform's name
/// after it.
pub const SplitKey = struct {
    base: PlatformKey.Base,
    platform: []const u8,
};

/// `key` split into the key it extends and a platform's name, when it is a
/// per-platform key; null otherwise. No other key specrail defines contains
/// `_`, so this needs no configuration, and extension keys are left alone.
pub fn splitKey(key: []const u8) ?SplitKey {
    if (std.mem.startsWith(u8, key, "x-")) return null;
    const at = std.mem.findScalar(u8, key, '_') orelse return null;
    const base = PlatformKey.Base.parse(key[0..at]) orelse return null;
    const platform = key[at + 1 ..];
    if (!config.isPlatformName(platform)) return null;
    return .{ .base = base, .platform = platform };
}

/// A section's status for one platform alone, before its general status
/// holds it back: the nearest `status_<platform>` on the section or above
/// it, and the index of the section that has it.
pub const Chained = struct {
    status: Status = .done,
    /// The index of the section that has it; null when no section has one,
    /// and the status is `done`.
    section: ?usize = null,
};

/// The nearest `status_<platform>` on the section at `i` of `sections` or
/// above it; `done` when there is none.
pub fn platformStatus(sections: []const Section, i: usize, platform: []const u8) Chained {
    var at: ?usize = i;
    // Each step moves to a parent, which comes earlier in the file.
    while (at) |x| {
        if (sections[x].metadata) |m| {
            if (m.platformKey(.status, platform)) |k| {
                return .{ .status = k.value.status, .section = x };
            }
        }
        at = sections[x].parent;
    }
    return .{};
}

/// Whether the section at `i` of `sections`, or one above it, has a
/// `platforms` key, which gives it a scope.
pub fn isScoped(sections: []const Section, i: usize) bool {
    var at: ?usize = i;
    // Each step moves to a parent, which comes earlier in the file.
    while (at) |x| {
        if (sections[x].metadata) |m| {
            if (m.platforms != null) return true;
        }
        at = sections[x].parent;
    }
    return false;
}

/// The contents of a section's metadata block.
pub const Metadata = struct {
    /// Line of the opening fence.
    line: u32,
    /// Line of the closing fence; 0 when the block is never closed.
    close_line: u32 = 0,
    status: ?Status = null,
    due: ?date.Date = null,
    assigned: ?[]const u8 = null,
    assigned_until: ?toml.DateTime = null,
    dependencies: []const Dependency = &.{},
    /// The platforms and groups the section, and every section below it,
    /// must be verified on; null without a `platforms` key.
    platforms: ?[]const Name = null,
    /// The per-platform keys, such as `status_ios`, in the order written.
    platform_keys: []const PlatformKey = &.{},
    /// Why the section and those below it are not judged; null when they
    /// are, as far as this block says.
    unjudged: ?[]const u8 = null,

    /// The key that joins `base` to `platform`, when the block has it.
    pub fn platformKey(m: Metadata, base: PlatformKey.Base, platform: []const u8) ?PlatformKey {
        for (m.platform_keys) |k| {
            if (k.base == base and std.mem.eql(u8, k.platform, platform)) return k;
        }
        return null;
    }
};

/// A reason in a metadata block: the string that an `excluded_<platform>`,
/// `unjudged` or `unjudged_<platform>` key holds. It names sections and spec
/// files with links, as prose does.
pub const Reason = struct {
    /// 1-based position of its opening quote.
    line: u32,
    column: u32,
    /// Its links, in order, by their offsets in `text`.
    links: []const links.Found,
    /// What it says, as TOML reads it.
    text: []const u8,
    /// How it is written, with its quotes.
    written: []const u8,

    /// The 1-based column of the byte at `offset` of `text`.
    pub fn columnOf(r: Reason, offset: usize) u32 {
        return r.column + @as(u32, @intCast(toml.offsetIn(r.written, offset)));
    }
};

/// Whether the metadata key `key` holds a reason.
pub fn isReason(key: []const u8) bool {
    if (std.mem.eql(u8, key, "unjudged")) return true;
    const k = splitKey(key) orelse return false;
    return k.base.isReason();
}

/// What check says of a leaf whose own prose states no requirement, given
/// its number and title.
pub const no_requirement = "leaf § {s} {s} states no requirement; state it with a requirement " ++
    "keyword (MUST, SHOULD, MAY, ...) or move the text into context";

/// A numbered section of a spec file.
pub const Section = struct {
    number: []const u8,
    title: []const u8,
    level: u8,
    /// 1-based line of the heading.
    line: u32,
    parent: ?usize = null,
    is_leaf: bool = true,
    metadata: ?Metadata = null,
    /// Own prose holds at least one requirement keyword.
    has_keyword: bool = false,
    effective: Status = .done,
    /// Number of references naming this section; filled in by `check`.
    references: u32 = 0,
    /// For a leaf with a scope, the number of references that cover each of
    /// its cells, by the index of the cell's platform among the declared
    /// entries; filled in by `check`.
    cell_references: []u32 = &.{},
    /// 0-based index of the first line of the section's own prose, after its
    /// heading and metadata block.
    own_start: u32 = 0,
    /// 0-based index of the line after the section's own text: its heading,
    /// metadata block and own prose.
    own_end: u32 = 0,
    /// 0-based index of the line after the section and all its descendants.
    subtree_end: u32 = 0,
};

/// The number of the parent that `number` points into: `number` without its
/// last component, or empty for a number of one component.
pub fn parentNumber(number: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, number, '.') orelse return "";
    return number[0..dot];
}

/// Whether section `i` of `sections` sits under the parent that `number`
/// points into: the section numbered `parentNumber(number)`, as written or by
/// its position, or no section, for a number of one component. A number
/// drifts within its parent, and a section with the same title under another
/// parent is more likely another one, which a deleted section shared its
/// title with. The position counts too, so that fmt, which renumbers by
/// position, follows on its first run every title it would follow on its
/// second.
pub fn underParentOf(sections: []const Section, i: usize, number: []const u8) bool {
    const parent_number = parentNumber(number);
    const parent = sections[i].parent orelse return parent_number.len == 0;
    if (parent_number.len == 0) return false;
    if (std.mem.eql(u8, sections[parent].number, parent_number)) return true;
    var numbering: Numbering = .{};
    for (sections[0 .. parent + 1]) |s| numbering.advance(s.level);
    return numbering.lastIs(sections[parent].level, parent_number);
}

/// Says that the spec file at `path` has neither a section numbered `number`
/// nor one titled `title` under the parent `number` points into, the way
/// every command words a dangling section.
pub fn missingSection(
    arena: Allocator,
    path: []const u8,
    number: []const u8,
    title: []const u8,
) Allocator.Error![]const u8 {
    const parent = parentNumber(number);
    if (parent.len == 0) return arena.print(
        "{s} has no § {s} and no top-level section titled '{s}'",
        .{ path, number, title },
    );
    return arena.print(
        "{s} has no § {s} and no section titled '{s}' under § {s}",
        .{ path, number, title, parent },
    );
}

/// A parsed spec file.
pub const SpecFile = struct {
    path: []const u8,
    sections: []Section,
    /// The file's lines, without line endings.
    lines: []const []const u8,
    /// The lines of the file's context.
    context: Range,
    /// 0-based index of the `---` separator, if the file has one.
    separator: ?usize,
    /// The file has a problem that keeps `specrail fmt` from rewriting it
    /// safely: its section tree cannot be built, or a metadata block cannot
    /// be read, or holds comments that rewriting would lose.
    broken: bool,
    /// Two sections share a number and a title.
    duplicate: bool,
    /// The Markdown flavor the file was read in, which decides its setext
    /// headings, and where its paragraphs and so its code spans end.
    flavor: flavors.Flavor,
    /// The 0-based index of the opening line of a fenced code block that is
    /// never closed, and so runs to the end of the file.
    open_fence: ?usize = null,
    /// The citations in the file's context and prose, outside fenced code
    /// blocks and heading lines, in order. Other lines with the marker are
    /// ignored in a spec file.
    citations: []const refs.Found = &.{},
    /// The code spans on each line, by its 0-based index.
    code: []const []const links.CodeSpan = &.{},
    /// The links in the file's context and prose, in order.
    links: []const links.Found = &.{},
    /// The 1-based numbers of the lines scanned for links: those of its
    /// context and prose outside fenced code blocks, heading lines and the
    /// lines of references and citations.
    prose: []const u32 = &.{},
    /// The reasons in the file's metadata blocks, in order, each on a line of
    /// its own.
    reasons: []const Reason = &.{},

    /// The reason on the 1-based line `n`, if any.
    pub fn reasonOn(file: *const SpecFile, n: u32) ?Reason {
        for (file.reasons) |r| {
            if (r.line == n) return r;
        }
        return null;
    }

    /// The links on the 1-based line `n`.
    pub fn linksOn(file: *const SpecFile, n: u32) []const links.Found {
        var start: usize = 0;
        while (start < file.links.len and file.links[start].line < n) start += 1;
        var end = start;
        while (end < file.links.len and file.links[end].line == n) end += 1;
        return file.links[start..end];
    }

    /// Whether `specrail mv`, `specrail swap` and the language server's
    /// rename may rewrite the file. Not when it is broken or has a duplicate
    /// heading, nor when it ends inside an unclosed code block: a section
    /// moved out of it would carry the block along, and one moved in after
    /// it would be buried in it.
    pub fn rewritable(file: *const SpecFile) bool {
        return !file.broken and !file.duplicate and file.open_fence == null;
    }

    /// Whether a section other than the one at `index` has `number` and
    /// `title`, which retitling that one to `title` would duplicate.
    pub fn titleTaken(
        file: *const SpecFile,
        index: usize,
        number: []const u8,
        title: []const u8,
    ) bool {
        for (file.sections, 0..) |s, i| {
            if (i == index or !std.mem.eql(u8, s.number, number)) continue;
            if (std.mem.eql(u8, s.title, title)) return true;
        }
        return false;
    }
};

/// Numbers sections by position. Each call to `next` takes the heading level
/// of the next section in the file and returns the number its position
/// implies.
pub const Numbering = struct {
    counters: [7]u32 = @splat(0),

    /// Counts the next section, which has heading level `level`.
    pub fn advance(n: *Numbering, level: u8) void {
        n.counters[level] += 1;
        for (level + 1..7) |d| n.counters[d] = 0;
    }

    /// Whether the last section counted, which has heading level `level`, is
    /// numbered `number` by its position.
    pub fn lastIs(n: *const Numbering, level: u8, number: []const u8) bool {
        var parts = std.mem.splitScalar(u8, number, '.');
        for (n.counters[1 .. level + 1]) |c| {
            const part = parts.next() orelse return false;
            const leading_zero = part.len > 1 and part[0] == '0';
            const value = std.fmt.parseInt(u32, part, 10) catch return false;
            if (leading_zero or value != c) return false;
        }
        return parts.next() == null;
    }

    /// The number of the next section, which has heading level `level`.
    pub fn next(n: *Numbering, arena: Allocator, level: u8) Allocator.Error![]const u8 {
        n.advance(level);
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(arena);
        for (n.counters[1 .. level + 1], 0..) |c, k| {
            if (k > 0) try buf.append(arena, '.');
            try buf.print(arena, "{d}", .{c});
        }
        return buf.toOwnedSlice(arena);
    }
};

/// Parses a spec file and reports into `out` every problem that can be found
/// in that file alone. `flavor` is the project's Markdown flavor.
pub fn parse(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    flavor: flavors.Flavor,
    out: *diag.List,
) Allocator.Error!SpecFile {
    var p: Parser = .{
        .arena = arena,
        .path = path,
        .flavor = flavor,
        .out = out,
        .lines = try splitLines(arena, content, flavor),
    };
    return p.run();
}

// ---------------------------------------------------------------- lines

const LineKind = enum { blank, fence, heading, in_fence, text };

const Line = struct {
    text: []const u8,
    kind: LineKind,
    level: u8 = 0,
    /// Heading text after the `#` characters, trimmed.
    heading: []const u8 = "",
    fence_open: bool = false,
    fence_info: []const u8 = "",
    /// The citation on this line of text, if it is one.
    citation: ?refs.LineRef = null,
    /// Whether the line has the marker of a reference or a citation, which
    /// makes it no prose to scan for links.
    marker: bool = false,
    /// The code spans on the line, the parts of those that run over its start
    /// or its end included.
    code: []const links.CodeSpan = &.{},
    /// Whether the line makes the paragraph above it a setext heading.
    underline: bool = false,
};

const Fence = struct {
    char: u8,
    len: usize,
    info: []const u8,
};

fn leadingSpaces(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len and text[i] == ' ') i += 1;
    return i;
}

fn openFence(text: []const u8) ?Fence {
    const i = leadingSpaces(text);
    if (i > 3 or i >= text.len) return null;
    const c = text[i];
    if (c != '`' and c != '~') return null;
    var n: usize = 0;
    while (i + n < text.len and text[i + n] == c) n += 1;
    if (n < 3) return null;
    const info = std.mem.trim(u8, text[i + n ..], " \t");
    if (c == '`' and std.mem.findScalar(u8, info, '`') != null) return null;
    return .{ .char = c, .len = n, .info = info };
}

/// Whether the first non-blank line of `rest`, the lines after a metadata
/// block with their endings, opens a `toml` fenced block. Removing the
/// metadata block would make that block the section's metadata block.
pub fn tomlBlockFollows(rest: []const []const u8) bool {
    for (rest) |raw| {
        const text = std.mem.trimEnd(u8, raw, "\r\n");
        if (std.mem.trim(u8, text, " \t").len == 0) continue;
        const f = openFence(text) orelse return false;
        return std.mem.eql(u8, f.info, "toml");
    }
    return false;
}

fn closesFence(text: []const u8, f: Fence) bool {
    const i = leadingSpaces(text);
    if (i > 3) return false;
    var n: usize = 0;
    while (i + n < text.len and text[i + n] == f.char) n += 1;
    if (n < f.len) return false;
    return std.mem.trim(u8, text[i + n ..], " \t").len == 0;
}

fn headingLevel(text: []const u8) ?u8 {
    var n: usize = 0;
    while (n < text.len and text[n] == '#') n += 1;
    if (n == 0 or n > 6 or n >= text.len or text[n] != ' ') return null;
    return @intCast(n);
}

fn splitLines(
    arena: Allocator,
    content: []const u8,
    flavor: flavors.Flavor,
) Allocator.Error![]Line {
    var lines: std.ArrayList(Line) = .empty;
    errdefer lines.deinit(arena);
    var it = std.mem.splitScalar(u8, content, '\n');
    var fence: ?Fence = null;
    while (it.next()) |raw| {
        if (it.index == null and raw.len == 0) break;
        const text = std.mem.trimEnd(u8, raw, "\r");
        var line: Line = .{ .text = text, .kind = .text };
        if (fence) |f| {
            if (closesFence(text, f)) {
                line.kind = .fence;
                fence = null;
            } else line.kind = .in_fence;
        } else if (openFence(text)) |f| {
            line.kind = .fence;
            line.fence_open = true;
            line.fence_info = f.info;
            fence = f;
        } else if (isBlank(text)) {
            line.kind = .blank;
        } else if (headingLevel(text)) |lvl| {
            line.kind = .heading;
            line.level = lvl;
            line.heading = std.mem.trim(u8, text[lvl + 1 ..], " \t");
        } else if (refs.scanLine(text)) |found| {
            if (found.kind == .citation) line.citation = found;
            line.marker = true;
        }
        try lines.append(arena, line);
    }
    const out = try lines.toOwnedSlice(arena);
    try readParagraphs(arena, out, flavor);
    return out;
}

/// Notes on each of `lines`, which hold a whole document or the prose of one
/// section, the code spans on it and whether it makes a setext heading, as
/// `flavor` reads the paragraphs they are in.
fn readParagraphs(
    arena: Allocator,
    lines: []Line,
    flavor: flavors.Flavor,
) Allocator.Error!void {
    const texts = try arena.alloc([]const u8, lines.len);
    for (lines, texts) |*l, *t| {
        t.* = l.text;
        if (l.kind == .text) l.code = try links.codeOn(arena, l.text);
    }
    const text = try std.mem.join(arena, "\n", texts);
    const doc = try document.parse(arena, text, flavor.dialect().version);
    for (doc.underlines) |n| lines[n - 1].underline = true;
    for (doc.paragraphs) |p| {
        // The code spans of a line on its own are read already.
        if (p.start == p.end) continue;
        const start = p.start - 1;
        const code = try links.codeOnLines(arena, texts[start..p.end]);
        for (lines[start..p.end], code) |*l, spans| l.code = spans;
    }
}

/// Whether `text`, a line as `SpecFile.lines` holds it, is blank outside a
/// fenced code block.
pub fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t").len == 0;
}

/// Whether `text`, a line as `SpecFile.lines` holds it, is a `---` line.
pub fn isSeparator(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "---") and std.mem.trim(u8, text[3..], " \t").len == 0;
}

/// The separator: the first `---` line outside fenced code blocks that follows
/// a blank line.
fn findSeparator(lines: []const Line) ?usize {
    for (lines, 0..) |l, i| {
        if (i > 0 and l.kind == .text and isSeparator(l.text) and lines[i - 1].kind == .blank) {
            return i;
        }
    }
    return null;
}

fn hasSectionHeading(lines: []const Line) bool {
    for (lines) |l| {
        if (l.kind == .heading and refs.startsWithSign(l.heading)) return true;
    }
    return false;
}

fn isListItem(text: []const u8) bool {
    return listMarkerEnd(text) != null;
}

/// Where the marker of the list item that `text` starts ends, such as `-`
/// or `1.`, with the spaces before it; null when `text` starts none.
fn listMarkerEnd(text: []const u8) ?usize {
    const lead = leadingSpaces(text);
    const t = text[lead..];
    if (t.len >= 2 and (t[0] == '-' or t[0] == '*' or t[0] == '+') and (t[1] == ' ' or
        t[1] == '\t')) return lead + 1;
    var i: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    const ordered = i > 0 and i + 1 < t.len and (t[i] == '.' or t[i] == ')') and
        (t[i + 1] == ' ' or t[i + 1] == '\t');
    return if (ordered) lead + i + 1 else null;
}

// ---------------------------------------------------------------- keywords

/// The RFC 2119 requirement keywords specrail recognizes. Each negated form,
/// such as `MUST NOT`, contains one of them.
pub const keywords = [_][]const u8{
    "MUST",
    "REQUIRED",
    "SHALL",
    "SHOULD",
    "RECOMMENDED",
    "MAY",
    "OPTIONAL",
};

const Hit = struct {
    line: usize,
    column: u32,
    word: []const u8,
};

/// The requirement keywords in the lines `range` of `lines`, with each
/// `Hit.line` an index into `lines`.
fn keywordsIn(arena: Allocator, lines: []const Line, range: Range) Allocator.Error![]const Hit {
    var hits: std.ArrayList(Hit) = .empty;
    errdefer hits.deinit(arena);
    var i = range.start;
    while (i < range.end) {
        if (!isProse(lines[i])) {
            i += 1;
            continue;
        }
        const j = paragraphEnd(lines, .{ .start = i, .end = range.end });
        const buf = try maskedRun(arena, lines[i..j]);
        defer arena.free(buf);
        var it = std.mem.splitScalar(u8, buf, '\n');
        var line = i;
        while (it.next()) |text| : (line += 1) try scanWords(arena, text, line, &hits);
        i = j;
    }
    return hits.toOwnedSlice(arena);
}

/// Whether `line` is a line of prose: text that is not blank, in a fenced
/// code block, a heading or a citation, which quotes a title and states no
/// requirement.
fn isProse(line: Line) bool {
    return line.kind == .text and line.citation == null;
}

/// The index of the line after the paragraph or list item that starts at
/// `lines[within.start]`, a line of prose, and ends by `within.end` at the
/// latest. A code span, and a sentence, ends with it.
fn paragraphEnd(lines: []const Line, within: Range) usize {
    var j = within.start + 1;
    while (j < within.end and isProse(lines[j]) and !isListItem(lines[j].text)) j += 1;
    return j;
}

/// `run`, the lines of a paragraph or list item, joined with `\n`, with its
/// inline code spans blanked out. It is as long as the joined lines, so
/// offsets into it are offsets into them.
fn maskedRun(arena: Allocator, run: []const Line) Allocator.Error![]u8 {
    const texts = try arena.alloc([]const u8, run.len);
    defer arena.free(texts);
    for (run, texts) |l, *t| t.* = l.text;
    const buf = try std.mem.join(arena, "\n", texts);
    var start: usize = 0;
    for (run) |l| {
        defer start += l.text.len + 1;
        const masked = buf[start..][0..l.text.len];
        for (l.code) |c| @memset(masked[c.whole.start..c.whole.end], ' ');
        try maskLinks(arena, masked, l);
    }
    return buf;
}

/// Masks, in `masked`, the text of `line`, a line of a run of prose, the
/// text of each section link, whose title quotes another section and states
/// no requirement, and each stop in any link, which ends no sentence.
fn maskLinks(arena: Allocator, masked: []u8, line: Line) Allocator.Error!void {
    for (try links.scanBeside(arena, line.text, line.code)) |l| {
        if (l.names == .section) @memset(masked[l.text.start..l.text.end], ' ');
        for (masked[l.span.start..l.span.end]) |*c| {
            if (c.* == '.' or c.* == '!' or c.* == '?') c.* = ' ';
        }
    }
}

/// One requirement of a leaf: a `MUST`, `REQUIRED` or `SHALL` in its own
/// prose, which RFC 2119 makes absolute, with the sentence it is in.
pub const Requirement = struct {
    /// The keyword: `MUST`, `REQUIRED` or `SHALL`.
    word: []const u8,
    /// The 1-based line and column of the keyword.
    line: u32,
    column: u32,
    /// The sentence the keyword is in, its lines joined with `\n`.
    sentence: []const u8,
    /// Where the keyword starts in `sentence`.
    offset: usize,
    /// The part of the sentence that the keyword governs, which is all of
    /// it when it holds no other keyword.
    clause: []const u8,
    /// Where the keyword starts in `clause`.
    clause_offset: usize,
};

/// The requirements of the leaf at `index` of `file`, in the order their
/// keywords appear.
pub fn requirements(
    arena: Allocator,
    file: *const SpecFile,
    index: usize,
) Allocator.Error![]const Requirement {
    const s = file.sections[index];
    // The own prose read again on its own, as the parser read it: no fenced
    // code block is open where it starts, after a heading or a metadata block.
    const own = try std.mem.join(arena, "\n", file.lines[s.own_start..s.own_end]);
    const lines = try splitLines(arena, own, file.flavor);
    const hits = try keywordsIn(arena, lines, .{ .start = 0, .end = lines.len });
    var out: std.ArrayList(Requirement) = .empty;
    errdefer out.deinit(arena);
    // Sentences end with their paragraph or list item.
    var i: usize = 0;
    while (i < lines.len) {
        if (!isProse(lines[i])) {
            i += 1;
            continue;
        }
        const j = paragraphEnd(lines, .{ .start = i, .end = lines.len });
        const stretch: Stretch = .{ .lines = lines, .range = .{ .start = i, .end = j } };
        try stretch.requirements(arena, hits, s.own_start, &out);
        i = j;
    }
    return out.toOwnedSlice(arena);
}

/// Whether `word`, a requirement keyword, is one that RFC 2119 makes
/// absolute: `MUST`, `REQUIRED` or `SHALL`.
fn isAbsolute(word: []const u8) bool {
    for ([_][]const u8{ "MUST", "REQUIRED", "SHALL" }) |k| {
        if (std.mem.eql(u8, word, k)) return true;
    }
    return false;
}

/// A paragraph or a list item of own prose, which a sentence never runs
/// past.
const Stretch = struct {
    /// The own prose's lines.
    lines: []const Line,
    range: Range,

    /// Appends to `out` the requirement of each absolute keyword among
    /// `hits` in the stretch, with its sentence. `first` is the 0-based
    /// index of the own prose's first line in its file.
    fn requirements(
        st: Stretch,
        arena: Allocator,
        hits: []const Hit,
        first: u32,
        out: *std.ArrayList(Requirement),
    ) Allocator.Error!void {
        const run = st.lines[st.range.start..st.range.end];
        const texts = try arena.alloc([]const u8, run.len);
        for (run, texts) |l, *t| t.* = l.text;
        const text = try std.mem.join(arena, "\n", texts);
        // A stop in a code span ends no sentence, and a list item's marker,
        // such as `1.`, is part of none.
        // A list item's marker, such as `1.`, is part of no sentence.
        const marker = listMarkerEnd(text) orelse 0;
        const masked = try maskedRun(arena, run);
        const sentences = try sentencesIn(arena, text, masked, marker);
        // Where every keyword in the stretch starts, in order, whether or not
        // it states a requirement: each one bounds the others' clauses.
        var all: std.ArrayList(usize) = .empty;
        defer all.deinit(arena);
        var line_start: usize = 0;
        for (run, st.range.start..) |l, li| {
            defer line_start += l.text.len + 1;
            for (hits) |h| {
                if (h.line == li) try all.append(arena, line_start + h.column - 1);
            }
        }
        line_start = 0;
        for (run, st.range.start..) |l, li| {
            defer line_start += l.text.len + 1;
            keywords: for (hits) |h| {
                if (h.line != li or !isAbsolute(h.word)) continue :keywords;
                const at = line_start + h.column - 1;
                const sentence = for (sentences) |span| {
                    if (at >= span.start and at < span.end) break span;
                } else unreachable; // A keyword is never whitespace between sentences.
                const in: InSentence = .{ .text = text, .masked = masked, .sentence = sentence };
                const clause = try clauseOf(arena, in, all.items, at);
                try out.append(arena, .{
                    .word = h.word,
                    .line = first + @as(u32, @intCast(li)) + 1,
                    .column = h.column,
                    .sentence = text[sentence.start..sentence.end],
                    .offset = at - sentence.start,
                    .clause = text[clause.start..clause.end],
                    .clause_offset = at - clause.start,
                });
            }
        }
    }
};

/// A sentence of a stretch of prose, as `clauseOf` reads it.
const InSentence = struct {
    /// The stretch's text.
    text: []const u8,
    /// `text` with its code spans blanked out, so that what they hold groups
    /// and hands over nothing.
    masked: []const u8,
    /// Where the sentence is in `text`.
    sentence: Range,
};

/// The part of the sentence `in` that the keyword at `at` governs, given
/// where every keyword in the text starts, `starts`, in order: among the
/// keywords of its group, from where the keyword before it hands over to it,
/// or where the group's text starts, up to where it hands over to the next
/// one, or where the group's text ends.
fn clauseOf(
    arena: Allocator,
    in: InSentence,
    starts: []const usize,
    at: usize,
) Allocator.Error!Range {
    var scope: Scope = .{
        .masked = in.masked,
        .groups = try groupsIn(arena, in.masked, in.sentence),
        .home = null,
    };
    scope.home = scope.groupOf(at);
    const inside: Range = if (scope.home) |g| scope.groups[g].inner else in.sentence;
    var start = inside.start;
    var end = inside.end;
    for (starts) |k| {
        if (k < inside.start or k >= inside.end or !scope.holds(k)) continue;
        if (k < at) start = scope.handover(k, at).begins;
        if (k > at) {
            end = scope.handover(at, k).ends;
            break;
        }
    }
    const blanks = " \t\n";
    while (start < end and std.mem.findScalar(u8, blanks, in.text[start]) != null) start += 1;
    while (end > start and std.mem.findScalar(u8, blanks, in.text[end - 1]) != null) end -= 1;
    return .{ .start = start, .end = end };
}

/// A pair of marks in a sentence that groups the text between them: a pair
/// of brackets, or of quotes.
const Group = struct {
    /// The text between the marks.
    inner: Range,
};

/// The kinds of mark that group text.
const MarkKind = enum { brace, bracket, curly_double, curly_single, paren, straight };

/// A mark that groups text: one that opens a group, closes one, or, as a
/// straight double quote does, either.
const Mark = struct {
    kind: MarkKind,
    opens: bool,
    closes: bool,
    /// Its length in bytes.
    len: usize,
};

/// The mark that starts at `i` of `text`, if one does.
fn markAt(text: []const u8, i: usize) ?Mark {
    return switch (text[i]) {
        '(' => .{ .kind = .paren, .opens = true, .closes = false, .len = 1 },
        ')' => .{ .kind = .paren, .opens = false, .closes = true, .len = 1 },
        '[' => .{ .kind = .bracket, .opens = true, .closes = false, .len = 1 },
        ']' => .{ .kind = .bracket, .opens = false, .closes = true, .len = 1 },
        '{' => .{ .kind = .brace, .opens = true, .closes = false, .len = 1 },
        '}' => .{ .kind = .brace, .opens = false, .closes = true, .len = 1 },
        '"' => .{ .kind = .straight, .opens = true, .closes = true, .len = 1 },
        // The curly quotes, “ ” ‘ ’, are E2 80 9C, 9D, 98 and 99 in UTF-8.
        0xE2 => if (i + 2 < text.len and text[i + 1] == 0x80) switch (text[i + 2]) {
            0x9C => .{ .kind = .curly_double, .opens = true, .closes = false, .len = 3 },
            0x9D => .{ .kind = .curly_double, .opens = false, .closes = true, .len = 3 },
            0x98 => .{ .kind = .curly_single, .opens = true, .closes = false, .len = 3 },
            0x99 => .{ .kind = .curly_single, .opens = false, .closes = true, .len = 3 },
            else => null,
        } else null,
        else => null,
    };
}

/// The groups of the sentence `sentence` of `masked`: each pair of marks of
/// one kind that opens and then closes, with no group left open between
/// them. A mark that pairs with none groups nothing.
fn groupsIn(arena: Allocator, masked: []const u8, sentence: Range) Allocator.Error![]const Group {
    const Open = struct { kind: MarkKind, after: usize };
    var open: std.ArrayList(Open) = .empty;
    defer open.deinit(arena);
    var out: std.ArrayList(Group) = .empty;
    errdefer out.deinit(arena);
    var i = sentence.start;
    while (i < sentence.end) {
        const m = markAt(masked, i) orelse {
            i += 1;
            continue;
        };
        const top = if (open.items.len > 0) open.items[open.items.len - 1] else null;
        if (m.closes and top != null and top.?.kind == m.kind) {
            _ = open.pop();
            try out.append(arena, .{ .inner = .{ .start = top.?.after, .end = i } });
        } else if (m.opens) {
            try open.append(arena, .{ .kind = m.kind, .after = i + m.len });
        }
        i += m.len;
    }
    return out.toOwnedSlice(arena);
}

/// The keywords and separators that count for one keyword: those in the
/// same group, and not in a group inside it.
const Scope = struct {
    masked: []const u8,
    groups: []const Group,
    /// The index of the group, or null for the sentence itself.
    home: ?usize,

    /// The innermost group that holds `at`, as an index; null for none.
    fn groupOf(s: Scope, at: usize) ?usize {
        var best: ?usize = null;
        for (s.groups, 0..) |g, gi| {
            if (at < g.inner.start or at >= g.inner.end) continue;
            if (best) |b| if (s.groups[b].inner.start >= g.inner.start) continue;
            best = gi;
        }
        return best;
    }

    /// Whether `at` is in the scope's group, and not in a group inside it.
    fn holds(s: Scope, at: usize) bool {
        return std.meta.eql(s.groupOf(at), s.home);
    }

    /// Where the clause of the keyword at `from` hands over to the next
    /// keyword's, at `to`: at the last separator between them in the scope,
    /// with the separators right before it, as `, and` is one; and at the
    /// later keyword itself when there is none. The separators belong to
    /// neither clause.
    fn handover(s: Scope, from: usize, to: usize) Handover { // order: reads as from < to
        var i = to;
        const last = while (i > from) {
            i -= 1;
            if (!s.holds(i)) continue;
            if (separatorAt(s.masked, i)) |len| break .{ .start = i, .end = i + len };
        } else return .{ .ends = to, .begins = to };
        var first = last.start;
        // Each step moves `first` back past one separator, at least a byte.
        for (0..to - from) |_| {
            var k = first;
            while (k > from and isBlankByte(s.masked[k - 1])) k -= 1;
            const before = separatorEndingAt(s.masked, from, k) orelse break;
            if (!s.holds(before)) break;
            first = before;
        }
        return .{ .ends = first, .begins = last.end };
    }
};

/// Where, between two keywords, the earlier one's clause ends and the later
/// one's begins.
const Handover = struct { ends: usize, begins: usize };

/// The words that join clauses.
const conjunctions = [_][]const u8{ "and", "or", "but" };

/// The length of the separator that starts at `i` of `text`, if one does: a
/// `;`; a `,` or `:` before whitespace; a `—` or `–`; a `-` or `--` with
/// whitespace on both sides; or a conjunction as a word of its own.
fn separatorAt(text: []const u8, i: usize) ?usize {
    const before_blank = i == 0 or isBlankByte(text[i - 1]);
    switch (text[i]) {
        ';' => return 1,
        ',', ':' => return if (blankAt(text, i + 1)) 1 else null,
        '-' => {
            if (!before_blank) return null;
            if (blankAt(text, i + 1)) return 1;
            if (i + 1 < text.len and text[i + 1] == '-' and blankAt(text, i + 2)) return 2;
            return null;
        },
        // The dashes, — and –, are E2 80 94 and 93 in UTF-8.
        0xE2 => {
            const dash = i + 2 < text.len and text[i + 1] == 0x80 and
                (text[i + 2] == 0x94 or text[i + 2] == 0x93);
            return if (dash) 3 else null;
        },
        else => {},
    }
    if (!before_blank) return null;
    for (conjunctions) |word| {
        const end = i + word.len;
        if (end >= text.len or !std.mem.startsWith(u8, text[i..], word)) continue;
        if (isBlankByte(text[end])) return word.len;
    }
    return null;
}

/// Where the separator that ends at `k` of `text` starts, if one does, no
/// earlier than `lo`.
fn separatorEndingAt(text: []const u8, lo: usize, k: usize) ?usize { // order: reads as lo <= k
    for (1..4) |len| {
        if (k < lo + len) break;
        if (separatorAt(text, k - len) == len) return k - len;
    }
    return null;
}

/// Whether `text` ends at `i`, or has a blank there.
fn blankAt(text: []const u8, i: usize) bool {
    return i == text.len or isBlankByte(text[i]);
}

fn isBlankByte(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

/// Where the sentences of `text` start and end, from `from` on. Each ends at
/// a `.`, `!` or `?` followed by whitespace or by the end of `text`, unless
/// a code span holds it, which `masked`, `text` with its code spans blanked
/// out, tells; the last ends at the end of `text`. None has whitespace at
/// either end.
fn sentencesIn(
    arena: Allocator,
    text: []const u8,
    masked: []const u8,
    from: usize,
) Allocator.Error![]const Range {
    const blanks = " \t\n";
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(arena);
    var start = std.mem.findNonePos(u8, text, from, blanks) orelse text.len;
    for (masked, 0..) |c, t| {
        if (t < start or (c != '.' and c != '!' and c != '?')) continue;
        if (t + 1 < text.len and std.mem.findScalar(u8, blanks, text[t + 1]) == null) continue;
        try out.append(arena, .{ .start = start, .end = t + 1 });
        start = std.mem.findNonePos(u8, text, t + 1, blanks) orelse text.len;
    }
    const end = std.mem.trimEnd(u8, text, blanks).len;
    if (start < end) try out.append(arena, .{ .start = start, .end = end });
    return out.toOwnedSlice(arena);
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn scanWords(
    arena: Allocator,
    text: []const u8,
    line: usize,
    hits: *std.ArrayList(Hit),
) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        if (!std.ascii.isUpper(text[i]) or (i > 0 and isWordChar(text[i - 1]))) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < text.len and std.ascii.isUpper(text[j])) j += 1;
        if (j >= text.len or !isWordChar(text[j])) {
            for (keywords) |k| {
                if (std.mem.eql(u8, k, text[i..j])) {
                    try hits.append(arena, .{ .line = line, .column = @intCast(i + 1), .word = k });
                    break;
                }
            }
        }
        i = j;
    }
}

// ---------------------------------------------------------------- parser

/// A run of lines, as 0-based indices; `end` is not included.
pub const Range = struct { start: usize, end: usize };

const Parser = struct {
    arena: Allocator,
    path: []const u8,
    flavor: flavors.Flavor,
    out: *diag.List,
    lines: []Line,
    sections: std.ArrayList(Section) = .empty,
    /// Own prose of each section, as a range of line indices.
    prose: std.ArrayList(Range) = .empty,
    /// The reasons in the metadata blocks read so far.
    reasons: std.ArrayList(Reason) = .empty,
    broken: bool = false,
    duplicate: bool = false,

    fn report(
        p: *Parser,
        severity: diag.Severity,
        code: diag.Code,
        at: diag.Position,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        try p.out.append(p.arena, .{
            .path = p.path,
            .line = at.line,
            .column = at.column,
            .severity = severity,
            .code = code,
            .message = try p.arena.print(fmt, args),
        });
    }

    /// Reports an error at a 0-based line index.
    fn err(
        p: *Parser,
        code: diag.Code,
        index: usize,
        column: u32,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        const at: diag.Position = .{ .line = @intCast(index + 1), .column = column };
        try p.report(.err, code, at, fmt, args);
    }

    fn findKeywords(p: *Parser, lines: Range) Allocator.Error![]const Hit {
        return keywordsIn(p.arena, p.lines, lines);
    }

    fn run(p: *Parser) Allocator.Error!SpecFile {
        const n = p.lines.len;
        const sep = findSeparator(p.lines);
        const ctx_end: usize, const sec_start: usize = if (sep) |s|
            .{ s, s + 1 }
        else if (hasSectionHeading(p.lines))
            .{ 0, 0 }
        else
            .{ n, n };
        try p.checkLayout(sep);
        try p.checkContext(ctx_end);
        try p.readSections(sec_start);
        try p.buildTree();
        try p.checkProse();
        const open_fence = try p.checkFences();
        p.markExtents();
        const texts = try p.arena.alloc([]const u8, n);
        const code = try p.arena.alloc([]const links.CodeSpan, n);
        var citations: std.ArrayList(refs.Found) = .empty;
        errdefer citations.deinit(p.arena);
        var found: std.ArrayList(links.Found) = .empty;
        errdefer found.deinit(p.arena);
        var prose: std.ArrayList(u32) = .empty;
        errdefer prose.deinit(p.arena);
        for (p.lines, 0..) |l, i| {
            texts[i] = l.text;
            code[i] = l.code;
            const number: u32 = @intCast(i + 1);
            if (l.kind == .text and !l.marker) {
                try prose.append(p.arena, number);
                for (try links.scanBeside(p.arena, l.text, l.code)) |link| {
                    try found.append(p.arena, .{ .line = number, .link = link });
                }
            }
            const ref = l.citation orelse continue;
            try citations.append(p.arena, .{ .line = number, .ref = ref });
        }
        return .{
            .path = p.path,
            .sections = p.sections.items,
            .lines = texts,
            .context = .{ .start = 0, .end = ctx_end },
            .separator = sep,
            .broken = p.broken,
            .duplicate = p.duplicate,
            .flavor = p.flavor,
            .open_fence = open_fence,
            .citations = try citations.toOwnedSlice(p.arena),
            .code = code,
            .links = try found.toOwnedSlice(p.arena),
            .prose = try prose.toOwnedSlice(p.arena),
            .reasons = p.reasons.items,
        };
    }

    /// Reports a fenced code block that is never closed, and returns the
    /// index of its opening line.
    fn checkFences(p: *Parser) Allocator.Error!?usize {
        var open: ?usize = null;
        for (p.lines, 0..) |l, i| {
            if (l.kind != .fence) continue;
            open = if (l.fence_open) i else null;
        }
        const at = open orelse return null;
        const msg = "this code block is never closed, so everything after it, sections " ++
            "included, is code; close it with a line of the same backticks or tildes";
        try p.err(.unclosed_code_block, at, 1, msg, .{});
        return at;
    }

    /// Records where each section's own prose starts and its own text ends,
    /// and where its subtree ends.
    fn markExtents(p: *Parser) void {
        const secs = p.sections.items;
        for (secs, 0..) |*s, idx| {
            s.own_start = @intCast(p.prose.items[idx].start);
            s.own_end = @intCast(p.prose.items[idx].end);
            s.subtree_end = @intCast(p.lines.len);
            for (secs[idx + 1 ..]) |later| {
                if (later.level <= s.level) {
                    s.subtree_end = later.line - 1;
                    break;
                }
            }
        }
    }

    /// Reports a separator with nothing before it, and setext underlines anywhere.
    fn checkLayout(p: *Parser, sep: ?usize) Allocator.Error!void {
        const lines = p.lines;
        if (sep) |s| {
            const empty = for (lines[0..s]) |l| {
                if (l.kind != .blank) break false;
            } else true;
            if (empty) try p.err(
                .empty_context,
                s,
                1,
                "separator with no context before it; remove it",
                .{},
            );
        }
        for (lines, 0..) |l, i| {
            if (l.underline and l.kind == .text) try p.err(
                .setext_heading,
                i,
                1,
                "this underline makes the line above a heading that specrail does not " ++
                    "recognize; use a '#' heading",
                .{},
            );
        }
    }

    /// Reports section headings and requirement keywords in the context, which is
    /// the lines before `ctx_end`.
    fn checkContext(p: *Parser, ctx_end: usize) Allocator.Error!void {
        for (p.lines[0..ctx_end], 0..) |l, i| {
            if (l.kind == .heading and refs.startsWithSign(l.heading)) {
                try p.err(
                    .section_heading_in_context,
                    i,
                    1,
                    "section heading in the context; move it below the '---' separator",
                    .{},
                );
            }
        }
        for (try p.findKeywords(.{ .start = 0, .end = ctx_end })) |h| {
            try p.err(
                .requirement_outside_leaf,
                h.line,
                h.column,
                "requirement keyword '{s}' in context; requirements belong in leaf sections",
                .{h.word},
            );
        }
    }

    /// Reports requirement keywords in the prose of parent sections, and leaves
    /// whose prose states no requirement.
    fn checkProse(p: *Parser) Allocator.Error!void {
        for (p.sections.items, 0..) |*s, idx| {
            const hits = try p.findKeywords(p.prose.items[idx]);
            if (!s.is_leaf) {
                for (hits) |h| {
                    try p.err(
                        .requirement_outside_leaf,
                        h.line,
                        h.column,
                        "requirement keyword '{s}' in the prose of parent section § {s}; " ++
                            "requirements belong in leaf sections",
                        .{ h.word, s.number },
                    );
                }
                continue;
            }
            s.has_keyword = hits.len > 0;
            // Whether a leaf with a scope is built depends on its platforms,
            // which check reads from specrail.toml, so check reports it.
            if (s.has_keyword or isScoped(p.sections.items, idx)) continue;
            const severity: diag.Severity = if (s.effective.isBuilt()) .err else .warning;
            const at: diag.Position = .{ .line = s.line, .column = 1 };
            try p.report(severity, .leaf_without_requirement, at, no_requirement, .{
                s.number,
                s.title,
            });
        }
    }

    fn readSections(p: *Parser, start: usize) Allocator.Error!void {
        const lines = p.lines;
        const n = lines.len;
        var cur: ?usize = null;
        var seen_heading = false;
        var preamble_reported = false;
        var i = start;
        while (i < n) : (i += 1) {
            const l = lines[i];
            if (l.kind != .heading) {
                if (!seen_heading and l.kind != .blank and !preamble_reported) {
                    preamble_reported = true;
                    try p.err(
                        .content_before_first_section,
                        i,
                        1,
                        "content before the first section heading; a '---' separator is missing " ++
                            "or misplaced",
                        .{},
                    );
                }
                continue;
            }
            seen_heading = true;
            if (cur) |c| p.prose.items[c].end = i;
            cur = null;
            const a = switch (refs.parseAddress(l.heading, .required)) {
                .ok => |a| a,
                .err => |msg| {
                    p.broken = true;
                    try p.err(
                        .malformed_section_heading,
                        i,
                        1,
                        "not a section heading: {s}; section headings look like '# § 1 Title'",
                        .{msg},
                    );
                    continue;
                },
            };
            try p.sections.append(
                p.arena,
                .{
                    .number = a.number,
                    .title = a.title,
                    .level = l.level,
                    .line = @intCast(i + 1),
                },
            );
            var prose_start = i + 1;
            var j = i + 1;
            while (j < n and lines[j].kind == .blank) j += 1;
            const metadata_block = j < n and lines[j].kind == .fence and lines[j].fence_open and
                std.mem.eql(u8, lines[j].fence_info, "toml");
            if (metadata_block) {
                var k = j + 1;
                while (k < n and lines[k].kind == .in_fence) k += 1;
                p.sections.items[p.sections.items.len - 1].metadata = try p.readMetadata(
                    .{ .start = j, .end = k },
                );
                prose_start = @min(k + 1, n);
                i = prose_start - 1;
            }
            try p.prose.append(p.arena, .{ .start = prose_start, .end = n });
            cur = p.sections.items.len - 1;
        }
    }

    fn buildTree(p: *Parser) Allocator.Error!void {
        const secs = p.sections.items;
        var stack: [7]?usize = @splat(null);
        var counters: [7]u32 = @splat(0);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(p.arena);
        for (secs, 0..) |*s, idx| {
            try p.checkLevel(idx);
            var lvl: usize = s.level - 1;
            while (lvl > 0) : (lvl -= 1) {
                if (stack[lvl]) |parent| {
                    s.parent = parent;
                    secs[parent].is_leaf = false;
                    break;
                }
            }
            stack[s.level] = idx;
            for (s.level + 1..7) |d| stack[d] = null;
            counters[s.level] += 1;
            for (s.level + 1..7) |d| counters[d] = 0;
            try p.checkNumber(s.*, counters);
            const key = try p.arena.print("{s}\x00{s}", .{ s.number, s.title });
            const gop = try seen.getOrPut(p.arena, key);
            if (gop.found_existing) {
                p.duplicate = true;
                try p.err(
                    .duplicate_section,
                    s.line - 1,
                    1,
                    "duplicate section § {s} {s}; references cannot tell the two apart",
                    .{ s.number, s.title },
                );
            }
        }
        for (secs) |*s| {
            const inherited: Status = if (s.parent) |parent| secs[parent].effective else .done;
            s.effective = if (s.metadata) |m| m.status orelse inherited else inherited;
        }
    }

    /// Reports a first section heading that is not level 1, and a heading more
    /// than one level deeper than the one before it.
    fn checkLevel(p: *Parser, idx: usize) Allocator.Error!void {
        const s = p.sections.items[idx];
        if (idx == 0 and s.level != 1) {
            p.broken = true;
            try p.err(
                .first_heading_not_level_1,
                s.line - 1,
                1,
                "the first section heading is level {d}; it must be level 1 ('#')",
                .{s.level},
            );
        }
        if (idx == 0) return;
        const prev = p.sections.items[idx - 1].level;
        if (s.level > prev + 1) {
            p.broken = true;
            try p.err(
                .heading_level_jump,
                s.line - 1,
                1,
                "heading jumps from level {d} to level {d}; levels go down one at a time",
                .{ prev, s.level },
            );
        }
    }

    /// Reports a section number that its position contradicts, given the counters
    /// for each level so far, and a heading level that does not match its depth.
    fn checkNumber(p: *Parser, s: Section, counters: [7]u32) Allocator.Error!void {
        const gap = for (1..s.level) |d| {
            if (counters[d] == 0) break true;
        } else false;
        if (!gap) {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(p.arena);
            for (counters[1 .. s.level + 1], 0..) |c, k| {
                if (k > 0) try buf.append(p.arena, '.');
                try buf.print(p.arena, "{d}", .{c});
            }
            if (!std.mem.eql(u8, buf.items, s.number)) {
                try p.err(
                    .section_out_of_order,
                    s.line - 1,
                    1,
                    "§ {s} is out of order; by its position it is § {s}",
                    .{ s.number, buf.items },
                );
            }
        }
        if (refs.depth(s.number) != s.level) {
            try p.err(
                .heading_level_mismatch,
                s.line - 1,
                1,
                "heading level {d} does not match § {s}, which has {d} components",
                .{ s.level, s.number, refs.depth(s.number) },
            );
        }
    }

    /// Reads the metadata block whose fences are the lines `fences.start` and
    /// `fences.end`.
    fn readMetadata(p: *Parser, fences: Range) Allocator.Error!Metadata {
        var m: Metadata = .{ .line = @intCast(fences.start + 1) };
        if (fences.end < p.lines.len) {
            m.close_line = @intCast(fences.end + 1);
        } else p.broken = true;
        // The parsed document borrows keys and strings from this text, and the
        // metadata borrows from the document, so it is freed only on error.
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(p.arena);
        for (p.lines[fences.start + 1 .. fences.end], 0..) |l, k| {
            if (k > 0) try buf.append(p.arena, '\n');
            try buf.appendSlice(p.arena, l.text);
        }
        // TOML line 1 is the line after the opening fence.
        const base: u32 = @intCast(fences.start + 1);
        // Every error of the block is reported, and what parses of it is
        // read as well, so that one run of check finds all its problems.
        const parsed = try toml.parseAll(p.arena, buf.items, .{});
        for (parsed.errors) |e| {
            p.broken = true;
            const at: diag.Position = .{ .line = base + e.line, .column = e.column };
            try p.report(.err, e.code, at, "invalid metadata: {s}", .{e.message});
        }
        const doc = parsed.document;
        if (doc.comment_lines.len > 0) p.broken = true;
        for (doc.comment_lines) |cl| {
            try p.report(
                .err,
                .comment_in_metadata,
                .{ .line = base + cl, .column = 1 },
                "comments are not allowed in metadata blocks, because 'specrail fmt' reorders " ++
                    "keys; use an x- key instead",
                .{},
            );
        }
        var read: Read = .{};
        for (doc.entries) |e| try p.readEntry(&m, &read, base, e);
        if (m.assigned_until != null and m.assigned == null) {
            try p.report(
                .err,
                .expiry_without_assignee,
                .{ .line = base + doc.get("assigned-until").?.line, .column = 1 },
                "'assigned-until' needs an 'assigned' key naming who holds the claim",
                .{},
            );
        }
        for (read.platform_keys.items) |k| {
            if (k.base != .assigned_until) continue;
            const holder = for (read.platform_keys.items) |other| {
                const same = std.mem.eql(u8, other.platform, k.platform);
                if (other.base == .assigned and same) break true;
            } else false;
            if (!holder) try p.report(
                .err,
                .expiry_without_assignee,
                .{ .line = k.line, .column = 1 },
                "'assigned-until_{s}' needs an 'assigned_{s}' key naming who holds the claim",
                .{ k.platform, k.platform },
            );
        }
        m.dependencies = try read.dependencies.toOwnedSlice(p.arena);
        m.platform_keys = try read.platform_keys.toOwnedSlice(p.arena);
        return m;
    }

    /// What a metadata block holds beyond single values, as it is read.
    const Read = struct {
        dependencies: std.ArrayList(Dependency) = .empty,
        platform_keys: std.ArrayList(PlatformKey) = .empty,
    };

    /// Reads one metadata key into `m`, and dependency entries and
    /// per-platform keys into `read`. `base` turns the document's line numbers
    /// into the file's.
    fn readEntry(
        p: *Parser,
        m: *Metadata,
        read: *Read,
        base: u32,
        e: toml.Entry,
    ) Allocator.Error!void {
        const line = base + e.line;
        if (std.mem.eql(u8, e.key, "status")) {
            if (e.value != .string) return p.wrongType(line, e, "a string");
            m.status = Status.parse(e.value.string) orelse return p.report(
                .err,
                .unknown_status,
                .{ .line = line, .column = e.column },
                "'{s}' is not a status; use planned, in-progress, unverified or done",
                .{e.value.string},
            );
        } else if (std.mem.eql(u8, e.key, "due")) {
            if (e.value != .date) return p.wrongType(line, e, "a local date such as 2027-06-29");
            m.due = e.value.date;
        } else if (std.mem.eql(u8, e.key, "assigned")) {
            if (e.value != .string) return p.wrongType(line, e, "a string");
            m.assigned = e.value.string;
        } else if (std.mem.eql(u8, e.key, "assigned-until")) {
            if (e.value != .datetime) {
                return p.wrongType(line, e, "an offset date-time such as 2026-11-17T16:00:00Z");
            }
            m.assigned_until = e.value.datetime;
        } else if (std.mem.eql(u8, e.key, "unjudged")) {
            if (e.value != .string) return p.wrongType(line, e, "a string");
            if (std.mem.trim(u8, e.value.string, " \t").len == 0) {
                const msg = "'unjudged' must give the reason the section is not judged";
                const at: diag.Position = .{ .line = line, .column = e.column };
                return p.report(.err, .empty_unjudged_reason, at, msg, .{});
            }
            m.unjudged = e.value.string;
            try p.addReason(line, e);
        } else if (std.mem.eql(u8, e.key, "dependencies")) {
            if (e.value != .array) return p.wrongType(line, e, "an array of strings");
            try p.readDependencies(&read.dependencies, base, e.value.array);
        } else if (std.mem.eql(u8, e.key, "platforms")) {
            m.platforms = try p.readPlatforms(base, e);
        } else if (splitKey(e.key)) |k| {
            const value = try p.platformValue(line, k, e) orelse return;
            if (k.base.isReason()) try p.addReason(line, e);
            try read.platform_keys.append(p.arena, .{
                .base = k.base,
                .platform = k.platform,
                .line = line,
                .column = e.column,
                .value = value,
            });
        } else if (!std.mem.startsWith(u8, e.key, "x-")) {
            try p.report(
                .err,
                .unknown_metadata_key,
                .{ .line = line, .column = e.column },
                "unknown metadata key '{s}'; the keys are status, due, assigned, " ++
                    "assigned-until, unjudged, dependencies and platforms, the per-platform " ++
                    "keys join status, due, excluded, assigned, assigned-until or unjudged " ++
                    "to a platform's name with '_', and extension keys start with 'x-'",
                .{e.key},
            );
        }
    }

    /// Adds the reason that `e`, on line `line` of the file, holds.
    fn addReason(p: *Parser, line: u32, e: toml.Entry) Allocator.Error!void {
        const text = e.value.string;
        const scanned = try links.scan(p.arena, text);
        const found = try p.arena.alloc(links.Found, scanned.len);
        for (scanned, found) |l, *f| f.* = .{ .line = line, .link = l };
        try p.reasons.append(p.arena, .{
            .column = e.value_column,
            .line = line,
            .links = found,
            .text = text,
            .written = e.text,
        });
    }

    /// The names a `platforms` key holds; null, once reported, when it is
    /// not a non-empty array of strings.
    fn readPlatforms(p: *Parser, base: u32, e: toml.Entry) Allocator.Error!?[]const Name {
        const line = base + e.line;
        const kind = "a non-empty array of the names of platforms and groups";
        if (e.value != .array) {
            try p.wrongType(line, e, kind);
            return null;
        }
        // An array, but an empty one: saying it is not an array would be
        // wrong.
        if (e.value.array.len == 0) {
            const at: diag.Position = .{ .line = line, .column = e.column };
            const msg = "'{s}' must be {s}, not an empty array";
            try p.report(.err, .wrong_metadata_type, at, msg, .{ e.key, kind });
            return null;
        }
        const names = try p.arena.alloc(Name, e.value.array.len);
        for (e.value.array, names) |item, *n| {
            if (item.value != .string) {
                try p.report(
                    .err,
                    .wrong_metadata_type,
                    .{ .line = base + item.line, .column = item.column },
                    "'platforms' names platforms and groups with strings, not {s}",
                    .{item.value.kind()},
                );
                return null;
            }
            n.* = .{ .name = item.value.string, .line = base + item.line, .column = item.column };
        }
        return names;
    }

    /// The value of the per-platform key `k`, written as `e`; null, once
    /// reported, when it has the wrong type, or is a reason left empty.
    fn platformValue(
        p: *Parser,
        line: u32,
        k: SplitKey,
        e: toml.Entry,
    ) Allocator.Error!?PlatformKey.Value {
        switch (k.base) {
            .status => {
                if (e.value != .string) return p.wrongTypeOrNull(line, e, "a string");
                return .{ .status = Status.parse(e.value.string) orelse {
                    try p.report(
                        .err,
                        .unknown_status,
                        .{ .line = line, .column = e.column },
                        "'{s}' is not a status; use planned, in-progress, unverified or done",
                        .{e.value.string},
                    );
                    return null;
                } };
            },
            .due => {
                if (e.value != .date) {
                    return p.wrongTypeOrNull(line, e, "a local date such as 2027-06-29");
                }
                return .{ .due = e.value.date };
            },
            .excluded, .assigned, .unjudged => {
                if (e.value != .string) return p.wrongTypeOrNull(line, e, "a string");
                const empty = std.mem.trim(u8, e.value.string, " \t").len == 0;
                if (!empty or k.base == .assigned) return .{ .text = e.value.string };
                // An exclusion or an exemption gives its reason.
                const at: diag.Position = .{ .line = line, .column = e.column };
                const args = .{ e.key, k.platform };
                if (k.base == .excluded) {
                    const msg = "'{s}' must give the reason the requirement cannot arise on {s}";
                    try p.report(.err, .empty_exclusion_reason, at, msg, args);
                } else {
                    const msg = "'{s}' must give the reason the section is not judged on {s}";
                    try p.report(.err, .empty_unjudged_reason, at, msg, args);
                }
                return null;
            },
            .assigned_until => {
                if (e.value != .datetime) {
                    const kind = "an offset date-time such as 2026-11-17T16:00:00Z";
                    return p.wrongTypeOrNull(line, e, kind);
                }
                return .{ .until = e.value.datetime };
            },
        }
    }

    /// Reads dependency entries, each a string in reference form.
    fn readDependencies(
        p: *Parser,
        deps: *std.ArrayList(Dependency),
        base: u32,
        items: []const toml.Item,
    ) Allocator.Error!void {
        for (items) |item| {
            const at: diag.Position = .{ .line = base + item.line, .column = item.column };
            if (item.value != .string) {
                try p.report(
                    .err,
                    .wrong_metadata_type,
                    at,
                    "dependency entries must be strings, not {s}",
                    .{item.value.kind()},
                );
                continue;
            }
            switch (refs.parseForm(item.value.string, .required)) {
                .ok => |f| try deps.append(
                    p.arena,
                    .{ .form = f, .line = at.line, .column = at.column },
                ),
                .err => |msg| {
                    const fmt = "invalid dependency entry: {s}";
                    try p.report(.err, .malformed_dependency, at, fmt, .{msg});
                },
            }
        }
    }

    fn wrongType(p: *Parser, line: u32, e: toml.Entry, expected: []const u8) Allocator.Error!void {
        try p.report(
            .err,
            .wrong_metadata_type,
            .{ .line = line, .column = e.column },
            "'{s}' must be {s}, not {s}",
            .{ e.key, expected, e.value.kind() },
        );
    }

    /// Reports `e` as `wrongType` does, and gives no value.
    fn wrongTypeOrNull(
        p: *Parser,
        line: u32,
        e: toml.Entry,
        expected: []const u8,
    ) Allocator.Error!?PlatformKey.Value {
        try p.wrongType(line, e, expected);
        return null;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    file: SpecFile,
    diags: diag.List,

    fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }

    fn expect(self: *const Parsed, line: u32, severity: diag.Severity, needle: []const u8) !void {
        for (self.diags.items) |d| {
            const found = std.mem.find(u8, d.message, needle) != null;
            if (d.line == line and d.severity == severity and found) return;
        }
        std.debug.print(
            "no {s} containing '{s}' on line {d}; got:\n",
            .{ severity.name(), needle, line },
        );
        for (self.diags.items) |d| std.debug.print(
            "  {d}:{d}: {s}: {s}\n",
            .{ d.line, d.column, d.severity.name(), d.message },
        );
        return error.TestUnexpectedResult;
    }

    fn expectClean(self: *const Parsed) !void {
        if (self.diags.items.len == 0) return;
        for (self.diags.items) |d| std.debug.print(
            "  {d}:{d}: {s}: {s}\n",
            .{ d.line, d.column, d.severity.name(), d.message },
        );
        return error.TestUnexpectedResult;
    }

    fn count(self: *const Parsed) usize {
        return self.diags.items.len;
    }
};

fn parseTest(content: []const u8) !Parsed {
    return parseFlavored(content, .default);
}

fn parseFlavored(content: []const u8, flavor: flavors.Flavor) !Parsed {
    var r: Parsed = .{ .arena = .init(testing.allocator), .file = undefined, .diags = .empty };
    r.file = try parse(r.arena.allocator(), "specs/t.spec.md", content, flavor, &r.diags);
    return r;
}

// specrail: verifies specs/format/spec-files.spec.md § 2.1 Separator
test "the first --- after a blank line, outside fences, separates context from sections" {
    var r = try parseTest(
        \\Context that explains.
        \\
        \\## Context may have headings
        \\
        \\```text
        \\
        \\---
        \\```
        \\
        \\---  
        \\
        \\# § 1 First
        \\
        \\The tool MUST work.
        \\
        \\---
        \\
        \\# § 2 Second
        \\
        \\The tool MUST work again.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    // Line 7 is in a fence, and line 10 is the first `---`, with spaces after it,
    // outside one; line 16 is a later `---`.
    try testing.expectEqualStrings("---", r.file.lines[6]);
    try testing.expectEqualStrings("---  ", r.file.lines[9]);
    try testing.expectEqual(@as(?usize, 9), r.file.separator);
    // Everything before it is context, and everything after it sections.
    try testing.expectEqual(@as(usize, 0), r.file.context.start);
    try testing.expectEqual(@as(usize, 9), r.file.context.end);
    try testing.expectEqual(@as(usize, 2), r.file.sections.len);
    try testing.expectEqual(@as(u32, 12), r.file.sections[0].line);
    // A `---` that follows no blank line is not a separator.
    var unspaced = try parseTest("Context.\n---\n\n# § 1 First\n\nThe tool MUST work.\n");
    defer unspaced.deinit();
    try testing.expectEqual(@as(?usize, null), unspaced.file.separator);
}

// specrail: verifies specs/format/spec-files.spec.md § 2.5 Later thematic breaks
test "a --- after the separator is prose of the section it is in" {
    var r = try parseTest(
        \\Context that explains.
        \\
        \\---
        \\
        \\# § 1 First
        \\
        \\The tool MUST work.
        \\
        \\---
        \\
        \\More prose for § 1, after a thematic break.
        \\
        \\# § 2 Second
        \\
        \\The tool MUST work again.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    try testing.expectEqual(@as(?usize, 2), r.file.separator);
    try testing.expectEqual(@as(usize, 2), r.file.sections.len);
    // Lines 9 and 11, the `---` and the prose after it, are § 1's own prose.
    const first = r.file.sections[0];
    try testing.expectEqualStrings("First", first.title);
    try testing.expectEqualStrings("---", r.file.lines[8]);
    try testing.expect(first.own_start <= 8);
    try testing.expectEqual(@as(u32, 12), first.own_end);
    try testing.expectEqualStrings("Second", r.file.sections[1].title);
}

// specrail: verifies specs/format/spec-files.spec.md § 2.2 Files without a separator
test "a file without a separator is all context or all sections" {
    var context_only = try parseTest("# Title\n\nJust context, with a heading.\n");
    defer context_only.deinit();
    try context_only.expectClean();
    // Its three lines are context, and no section is left over.
    try testing.expectEqual(Range{ .start = 0, .end = 3 }, context_only.file.context);
    try testing.expectEqual(@as(usize, 0), context_only.file.sections.len);

    var sections_only = try parseTest("# § 1 One\n\nIt MUST work.\n");
    defer sections_only.deinit();
    try sections_only.expectClean();
    // None of its lines is context, and its first line is its first section's.
    try testing.expectEqual(Range{ .start = 0, .end = 0 }, sections_only.file.context);
    try testing.expectEqual(@as(usize, 1), sections_only.file.sections.len);
    try testing.expectEqual(@as(u32, 1), sections_only.file.sections[0].line);
}

// specrail: verifies specs/format/spec-files.spec.md § 2.3 Content before the first section
test "content before the first section heading is an error" {
    var missing = try parseTest("Some intro.\n# § 1 One\n\nIt MUST work.\n");
    defer missing.deinit();
    try missing.expect(1, .err, "separator is missing or misplaced");

    var misplaced = try parseTest("Intro.\n\n---\n\nMore intro.\n\n# § 1 One\n\nIt MUST work.\n");
    defer misplaced.deinit();
    try misplaced.expect(5, .err, "separator is missing or misplaced");
}

// specrail: verifies specs/format/spec-files.spec.md § 2.4 Empty context
test "a separator with nothing before it is an error" {
    var r = try parseTest("\n---\n\n# § 1 One\n\nIt MUST work.\n");
    defer r.deinit();
    try r.expect(2, .err, "no context before it");
}

// specrail: verifies specs/format/spec-files.spec.md § 2.4 Empty context
test "check fails on a separator that only blank lines come before, and not on another" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    const sections = "# § 1 One\n\nIt MUST work.\n";
    const empty = "specs/a.spec.md:3:1: error: separator with no context before it; remove it " ++
        "[empty-context]\n";
    for ([_][]const u8{ "\n\n---\n\n", "  \n \t\n---\n\n" }) |start| {
        try s.write("specs/a.spec.md", try s.arena_state.allocator().print("{s}{s}", .{
            start, sections,
        }));
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 1), o.code);
        try testing.expect(std.mem.startsWith(u8, o.stdout, empty));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, o.stdout, ": error: "));
    }
    try s.write("specs/a.spec.md", "\nContext.\n\n---\n\n" ++ sections);
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), o.code);
}

// specrail: verifies specs/format/spec-files.spec.md § 2.6 Section headings in context
test "a section heading on the context side of the separator is an error" {
    var r = try parseTest(
        "# § 1 Wrong side\n\n## % 2 Also wrong\n\n## 50% of users\n\n---\n\n# § 1 Right\n\nIt " ++
            "MUST work.\n",
    );
    defer r.deinit();
    try r.expect(1, .err, "section heading in the context");
    try r.expect(3, .err, "section heading in the context");
    try testing.expectEqual(@as(usize, 2), r.count());
}

// specrail: verifies specs/format/spec-files.spec.md § 3.8 Unclosed code blocks
test "a code block that is never closed is an error, and takes the rest of the file" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\```zig
        \\# § 2 Swallowed
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(3, .err, "this code block is never closed");
    try testing.expectEqual(@as(usize, 1), r.file.sections.len);
    try testing.expectEqual(@as(?usize, 2), r.file.open_fence);
    var closed = try parseTest("# § 1 One\n\n```zig\ncode\n```\nIt MUST work.\n");
    defer closed.deinit();
    try testing.expectEqual(@as(?usize, null), closed.file.open_fence);
}

// specrail: verifies specs/format/spec-files.spec.md § 3.1 Fenced code blocks
test "headings, separators, metadata and keywords inside fences are ignored" {
    var r = try parseTest(
        \\Context.
        \\
        \\````markdown
        \\# § 9 Not a section
        \\
        \\---
        \\
        \\It MUST be ignored.
        \\```toml
        \\status = 1
        \\```
        \\````
        \\
        \\---
        \\
        \\# § 1 One
        \\
        \\~~~
        \\## § 1.1 Also not a section
        \\~~~
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    try testing.expectEqual(@as(usize, 1), r.file.sections.len);
}

// specrail: verifies specs/format/spec-files.spec.md § 3.1 Fenced code blocks
test "a fenced example right after a heading gives its section no metadata or requirement" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\````markdown
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\---
        \\
        \\# § 2 Two
        \\
        \\It MUST be an example.
        \\````
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    // The `---` and the heading of § 2 in the block are code.
    try testing.expectEqual(@as(?usize, null), r.file.separator);
    try testing.expectEqual(@as(usize, 1), r.file.sections.len);
    // So is the toml block, which would make § 1 planned.
    try testing.expectEqual(@as(?Metadata, null), r.file.sections[0].metadata);
    try testing.expectEqual(Status.done, r.file.sections[0].effective);
    // And so is the first MUST, on line 12.
    const reqs = try requirements(r.arena.allocator(), &r.file, 0);
    try testing.expectEqual(@as(usize, 1), reqs.len);
    try testing.expectEqual(@as(u32, 15), reqs[0].line);
}

// specrail: verifies specs/format/spec-files.spec.md § 3.1 Fenced code blocks
test "a fence opens and closes as in CommonMark, indented by at most three spaces" {
    // Every § 9 heading is inside a code block, and every other heading is not.
    const content = "# § 1 One\n\nIt MUST work.\n\n" ++
        // Three spaces before an opener and before a closer.
        "   ```zig\n# § 9 Hidden\n   ```\n" ++
        "# § 2 Two\n\nIt MUST work.\n\n" ++
        // Four spaces before backticks: no fence opens.
        "    ```zig\n# § 3 Three\n\nIt MUST work.\n\n" ++
        // Backticks with a backtick after them on the line open none either.
        "```a`b\n# § 4 Four\n\nIt MUST work.\n\n" ++
        // Tildes may have one; a longer closer with whitespace after it closes them.
        "~~~a`b\n# § 9 Hidden\n~~~~ \t\n" ++
        "# § 5 Five\n\nIt MUST work.\n\n" ++
        // A shorter closer, the other character, text after the closer, and
        // four spaces before it close nothing.
        "````\n# § 9 Hidden\n```\n~~~~\n```` x\n    ````\n# § 9 Hidden\n````\n" ++
        "# § 6 Six\n\nIt MUST work.\n";
    var r = try parseTest(content);
    defer r.deinit();
    try r.expectClean();
    try testing.expectEqual(@as(usize, 6), r.file.sections.len);
    try testing.expectEqualStrings("Six", r.file.sections[5].title);
}

// specrail: verifies specs/format/spec-files.spec.md § 3.2 Heading lines
test "one to six hashes and a space make a heading, outside fences" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\## § 1.1 Two
        \\
        \\### § 1.1.1 Three
        \\
        \\#### § 1.1.1.1 Four
        \\
        \\##### § 1.1.1.1.1 Five
        \\
        \\###### § 1.1.1.1.1.1 Six
        \\
        \\It MUST work.
        \\
        \\####### § 7 Seven hashes make text.
        \\#§ 8 Hashes without a space make text.
        \\
        \\```text
        \\# § 9 A heading inside a fence is text.
        \\```
        \\
    );
    defer r.deinit();
    try r.expectClean();
    // Each of the six levels is a heading, and nothing after the sixth.
    try testing.expectEqual(@as(usize, 6), r.file.sections.len);
    for (r.file.sections, 1..) |section, level| {
        try testing.expectEqual(@as(u8, @intCast(level)), section.level);
    }
    try testing.expectEqualStrings("Six", r.file.sections[5].title);
}

// specrail: verifies specs/format/spec-files.spec.md § 3.4 Section heading syntax
test "every heading among the sections must be a section heading" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\Why.
        \\
        \\## Not numbered
        \\
        \\## § 1.0 Zero component
        \\
        \\## § 1.01 Leading zero
        \\
        \\## § 1.1
        \\
        \\## § 1..1 Empty component
        \\
        \\## 1.1 No section sign
        \\
        \\####### § 1.1 Seven hashes are text, so not a heading
        \\
        \\## § 1.1 Two
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    for ([_]u32{ 5, 7, 9, 11, 13, 15 }) |line| try r.expect(line, .err, "not a section heading");
    try testing.expectEqual(@as(usize, 6), r.count());
    // The headings of the form `<hashes> § <number> <title>` are sections.
    try testing.expectEqual(@as(usize, 2), r.file.sections.len);
    try testing.expectEqualStrings("1", r.file.sections[0].number);
    try testing.expectEqualStrings("One", r.file.sections[0].title);
    try testing.expectEqualStrings("1.1", r.file.sections[1].number);
    try testing.expectEqualStrings("Two", r.file.sections[1].title);
}

// specrail: verifies specs/format/spec-files.spec.md § 3.4 Section heading syntax
test "a section's number is positive decimal integers without leading zeros, joined by ." {
    const wrong = [_][]const u8{
        "0",   "01",  "1.0", "1.02", "1.",  ".1", "1..2", "1,2",
        "1-2", "1.a", "a",   "I",    "0x1", "-1", "+1",   "\u{661}",
    };
    for (wrong) |number| {
        errdefer std.debug.print("number: {s}\n", .{number});
        const content = try testing.allocator.print("# § {s} Title\n\nIt MUST work.\n", .{number});
        defer testing.allocator.free(content);
        var r = try parseTest(content);
        defer r.deinit();
        try r.expect(1, .err, "not a section heading");
        try testing.expectEqual(@as(usize, 0), r.file.sections.len);
    }
    // Any other number makes a section, if one out of its place.
    for ([_][]const u8{ "1", "10", "1.2", "20.305.4" }) |number| {
        errdefer std.debug.print("number: {s}\n", .{number});
        const content = try testing.allocator.print("# § {s} Title\n\nIt MUST work.\n", .{number});
        defer testing.allocator.free(content);
        var r = try parseTest(content);
        defer r.deinit();
        try testing.expectEqual(@as(usize, 1), r.file.sections.len);
        try testing.expectEqualStrings(number, r.file.sections[0].number);
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 3.3 Setext headings
test "setext heading underlines are errors" {
    var r = try parseTest(
        \\Context line
        \\===
        \\
        \\- a list item
        \\---
        \\
        \\***
        \\---
        \\
        \\Another paragraph
        \\---
        \\
        \\---
        \\
        \\# § 1 One
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(2, .err, "underline");
    try r.expect(11, .err, "underline");
    try testing.expectEqual(@as(usize, 2), r.count());
}

// specrail: verifies specs/format/spec-files.spec.md § 3.3 Setext headings
test "a setext underline has any length, up to three spaces before it and blanks after it" {
    const underlines = [_][]const u8{
        "=", "-", "==========", " ==", "  --", "   ===", "=== \t ", "--  ",
    };
    for (underlines) |underline| {
        errdefer std.debug.print("underline: '{s}'\n", .{underline});
        // In the context, after a paragraph of two lines, and in a section.
        const content = try testing.allocator.print(
            "Two lines\nof text\n{s}\n\n---\n\n# § 1 One\n\nIt MUST work.\n{s}\n",
            .{ underline, underline },
        );
        defer testing.allocator.free(content);
        var r = try parseTest(content);
        defer r.deinit();
        try r.expect(3, .err, "this underline makes the line above a heading");
        try r.expect(10, .err, "this underline makes the line above a heading");
        try testing.expectEqual(@as(usize, 2), r.count());
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 3.3 Setext headings
test "a line of = or - that underlines no paragraph is no error" {
    var r = try parseTest(
        \\Four spaces before it make it text of the paragraph.
        \\    ===
        \\
        \\So do two characters, or blanks, in it.
        \\==-
        \\= =
        \\
        \\===
        \\
        \\```text
        \\In a fenced code block
        \\===
        \\```
        \\
        \\    In an indented one
        \\---
        \\
        \\## Under a heading
        \\---
        \\
    );
    defer r.deinit();
    try r.expectClean();
}

// specrail: verifies specs/format/spec-files.spec.md § 3.3 Setext headings
test "every underline that makes a heading is an error, wherever its paragraph is" {
    const headings = [_][]const u8{
        "> Quoted\n> ===",
        "- Listed\n  ===",
        "1. Numbered\n   ---",
        "> - Both\n>   ===",
        // The line above the underline is the paragraph's, though it looks
        // like the start of something else.
        "Text\n2. and no list\n===",
        "Text\n    and no code\n===",
        "<https://x.y> is no HTML block\n===",
        "<b>nor</b> this\n===",
        "| no table\n===",
        "[a]: /url\nand text after a definition\n===",
    };
    for (headings) |heading| {
        errdefer std.debug.print("{s}\n", .{heading});
        const form = "# § 1 One\n\nIt MUST work.\n\n{s}\n";
        const content = try testing.allocator.print(form, .{heading});
        defer testing.allocator.free(content);
        var r = try parseTest(content);
        defer r.deinit();
        const underline: u32 = @intCast(5 + std.mem.countScalar(u8, heading, '\n'));
        try r.expect(underline, .err, "this underline makes the line above a heading");
        try testing.expectEqual(@as(usize, 1), r.count());
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 3.3 Setext headings
test "an underline below what is no paragraph makes no heading, and is no error" {
    const others = [_][]const u8{
        "[a]: /url\n===",
        "> Quoted\n===",
        "- Listed\n===",
        "<div>\nIn an HTML block\n===\n</div>",
        "<!--\nIn a comment\n===\n-->",
    };
    for (others) |other| {
        errdefer std.debug.print("{s}\n", .{other});
        const form = "# § 1 One\n\nIt MUST work.\n\n{s}\n";
        const content = try testing.allocator.print(form, .{other});
        defer testing.allocator.free(content);
        var r = try parseTest(content);
        defer r.deinit();
        try r.expectClean();
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 3.5 Heading level equals depth
test "the heading level must equal the number of components" {
    var r = try parseTest("# § 1 One\n\nIt MUST work.\n\n## § 1.1.1 Deep\n\nIt MUST work.\n");
    defer r.deinit();
    try r.expect(5, .err, "does not match § 1.1.1");
}

// specrail: verifies specs/format/spec-files.spec.md § 3.5 Heading level equals depth
test "a number with more components than its heading's level, or fewer, is an error" {
    var r = try parseTest(
        \\# § 1 One
        \\## § 1.1 Two
        \\### § 1.1.1 Three
        \\#### § 1.1.1.1 Four
        \\##### § 1.1.1.1.1 Five
        \\###### § 1.1.1.1.1.1 Six
        \\It MUST work.
        \\###### § 1.1.1.1.1.1.1 Seven components, and there is no seventh level
        \\It MUST work.
        \\## § 2 One component
        \\It MUST work.
        \\# § 2.1 Two components
        \\It MUST work.
        \\
    );
    defer r.deinit();
    const mismatches = [_]struct { u32, []const u8 }{
        .{ 8, "heading level 6 does not match § 1.1.1.1.1.1.1, which has 7 components" },
        .{ 10, "heading level 2 does not match § 2, which has 1 components" },
        .{ 12, "heading level 1 does not match § 2.1, which has 2 components" },
    };
    for (mismatches) |m| try r.expect(m[0], .err, m[1]);
    // The six levels whose numbers match are not reported.
    var reported: usize = 0;
    for (r.diags.items) |d| {
        if (std.mem.find(u8, d.message, "does not match") != null) reported += 1;
    }
    try testing.expectEqual(mismatches.len, reported);
}

// specrail: verifies specs/format/spec-files.spec.md § 3.6 Section tree
test "the tree follows heading levels" {
    var r = try parseTest(
        \\# § 1 One
        \\## § 1.1 Child
        \\
        \\It MUST work.
        \\
        \\## § 1.2 Second child
        \\
        \\It MUST work.
        \\
        \\# § 2 Two
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    const s = r.file.sections;
    try testing.expectEqual(@as(?usize, null), s[0].parent);
    try testing.expectEqual(@as(?usize, 0), s[1].parent);
    try testing.expectEqual(@as(?usize, 0), s[2].parent);
    try testing.expect(!s[0].is_leaf and s[1].is_leaf and s[3].is_leaf);

    var bad = try parseTest(
        "## § 1 Starts deep\n\nIt MUST work.\n\n#### § 1.1.1 Skips\n\nIt MUST work.\n",
    );
    defer bad.deinit();
    try bad.expect(1, .err, "must be level 1");
    try bad.expect(5, .err, "jumps from level 2 to level 4");
}

// specrail: verifies specs/format/spec-files.spec.md § 4.1 Contiguous numbering
test "numbers must follow position" {
    var r = try parseTest(
        \\# § 1 One
        \\## § 1.1 A
        \\
        \\It MUST work.
        \\
        \\## § 1.3 B
        \\
        \\It MUST work.
        \\
        \\# § 3 Two
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(6, .err, "by its position it is § 1.2");
    try r.expect(10, .err, "by its position it is § 2");
    try testing.expectEqual(@as(usize, 2), r.count());
}

// specrail: verifies specs/format/spec-files.spec.md § 4.2 Duplicate headings
test "the same number and title twice is an error" {
    var r = try parseTest("# § 1 One\n\nIt MUST work.\n\n# § 1 One\n\nIt MUST work.\n");
    defer r.deinit();
    try r.expect(5, .err, "duplicate section § 1 One");
}

// specrail: verifies specs/format/spec-files.spec.md § 4.2 Duplicate headings
test "a heading is a duplicate only with both the number and the title of another" {
    var r = try parseTest(
        \\# § 1 One
        \\It MUST work.
        \\# § 2 One
        \\It MUST work.
        \\# § 2 Two
        \\It MUST work.
        \\# § 2 two
        \\It MUST work.
        \\# % 2 One
        \\It MUST work.
        \\
    );
    defer r.deinit();
    // Line 9 repeats line 3, two sections later and with the other sign. The
    // others share a number or a title with a section, but not both.
    try r.expect(9, .err, "duplicate section § 2 One; references cannot tell the two apart");
    var duplicates: usize = 0;
    for (r.diags.items) |d| {
        if (std.mem.find(u8, d.message, "duplicate") != null) duplicates += 1;
    }
    try testing.expectEqual(@as(usize, 1), duplicates);
}

// specrail: verifies specs/format/spec-files.spec.md § 4.2 Duplicate headings
test "check fails on a duplicate within a file, and not on one in two files" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("specs/b.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("src/a_test.zig", "// specrail: verifies specs/a.spec.md § 1 One\n\n" ++
        "// specrail: verifies specs/b.spec.md § 1 One\n");
    const apart = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), apart.code);
    try s.write("specs/b.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 1 One\n\nIt MUST work.\n");
    const together = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), together.code);
    try sandbox.expectContains(together.stdout, "specs/b.spec.md:5:1: error: duplicate section " ++
        "§ 1 One; references cannot tell the two apart [duplicate-section]\n");
}

// specrail: verifies specs/format/spec-files.spec.md § 5.1 Requirements only in leaves
test "requirement keywords in context prose are errors" {
    var r = try parseTest(
        \\The context MUST NOT demand.
        \\
        \\---
        \\
        \\# § 1 Parent
        \\
        \\Parent prose SHOULD NOT demand either.
        \\
        \\## § 1.1 Leaf
        \\
        \\The leaf MUST demand.
        \\
    );
    defer r.deinit();
    try r.expect(1, .err, "'MUST' in context");
    try r.expect(7, .err, "'SHOULD' in the prose of parent section § 1");
    try testing.expectEqual(@as(usize, 2), r.count());
}

// specrail: verifies specs/format/spec-files.spec.md § 5.2 Keyword recognition
test "keywords are uppercase whole words outside code" {
    var r = try parseTest(
        \\Lowercase must and should are plain English, as are MUSTARD,
        \\MAYBE and RECOMMENDED_X. Code like `MUST` or ``a `MAY` b`` is
        \\ignored, and so is this span that crosses `a line
        \\break SHALL`.
        \\- specrail: see specs/a.spec.md § 1 What MUST be cited
        \\
        \\```
        \\REQUIRED inside a fence
        \\```
        \\
        \\## OPTIONAL in a heading
    );
    defer r.deinit();
    try r.expectClean();

    var hit = try parseTest("Context saying OPTIONAL.\n");
    defer hit.deinit();
    try hit.expect(1, .err, "'OPTIONAL' in context");
}

// specrail: verifies specs/format/spec-files.spec.md § 5.2 Keyword recognition
test "each of the seven keywords is recognized, negated too, and no other word" {
    var r = try parseTest(
        \\It MUST, it MUST NOT,
        \\it is REQUIRED,
        \\it SHALL, it SHALL NOT,
        \\it SHOULD, it SHOULD NOT,
        \\it is RECOMMENDED, it is NOT RECOMMENDED,
        \\it MAY,
        \\it is OPTIONAL.
        \\It WILL, CAN, NEEDS, MIGHT, CANNOT, IS NOT, NEVER.
        \\
    );
    defer r.deinit();
    const want = [_]struct { u32, []const u8 }{
        .{ 1, "MUST" },        .{ 1, "MUST" },
        .{ 2, "REQUIRED" },    .{ 3, "SHALL" },
        .{ 3, "SHALL" },       .{ 4, "SHOULD" },
        .{ 4, "SHOULD" },      .{ 5, "RECOMMENDED" },
        .{ 5, "RECOMMENDED" }, .{ 6, "MAY" },
        .{ 7, "OPTIONAL" },
    };
    // Each is reported, as no keyword belongs in a file's context.
    try testing.expectEqual(want.len, r.count());
    for (want, r.diags.items) |w, d| {
        try testing.expectEqual(w[0], d.line);
        const start = try r.arena.allocator().print("requirement keyword '{s}' in context", .{
            w[1],
        });
        try testing.expect(std.mem.startsWith(u8, d.message, start));
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 5.2 Keyword recognition
test "a keyword is recognized only as an uppercase whole word of prose" {
    const unrecognized = [_][]const u8{
        // Not in uppercase, or not a whole word.
        "It must, Must, MUSt.",
        "It MUSTN, AMUST, MUST_, _MUST, MUST1, 1MUST.",
        // In a code span, a fenced code block or a heading line.
        "It `MUST`, ``MUST ` MUST``.",
        "```\nIt MUST.\n```",
        "~~~\nIt MUST.\n~~~",
        "## It MUST",
        // In a citation, or the text of a section link.
        "specrail: see specs/a.spec.md § 1 It MUST",
        "It is [§ 1 It MUST](#-1-it-must), [specs/a.spec.md § 1 It MUST].",
    };
    for (unrecognized) |context| {
        errdefer std.debug.print("context: {s}\n", .{context});
        var r = try parseTest(context);
        defer r.deinit();
        try r.expectClean();
    }
    const recognized = [_][]const u8{
        "It MUST.",                 "(MUST)",
        "\"MUST\"",                 "A MUST-have.",
        "**MUST**",                 "A `code span` that MUST end.",
        "[Any other link MUST](x)",
        "It is [§ 1 A title](#-1-a-title), and MUST be.",
    };
    for (recognized) |context| {
        errdefer std.debug.print("context: {s}\n", .{context});
        var r = try parseTest(context);
        defer r.deinit();
        try r.expect(1, .err, "requirement keyword 'MUST' in context");
        try testing.expectEqual(@as(usize, 1), r.count());
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 5.2 Keyword recognition
test "a code span hides a keyword on its second line where the flavor reads one paragraph" {
    // To GitLab, `<!a` opens an HTML block, where no code span runs from one
    // line to the next.
    const content = "# § 1 One\n\nIt MUST hold.\n<!a\nSo `a\nMUST b` too.\n";
    const wanted = [_]struct { flavors.Flavor, usize }{ .{ .github, 1 }, .{ .gitlab, 2 } };
    for (wanted) |w| {
        const flavor, const count = w;
        errdefer std.debug.print("flavor: {s}\n", .{flavor.name()});
        var r = try parseFlavored(content, flavor);
        defer r.deinit();
        const found = try requirements(r.arena.allocator(), &r.file, 0);
        try testing.expectEqual(count, found.len);
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 5.2 Keyword recognition
test "a backtick that a backslash escapes starts no code span, so it hides no keyword" {
    const Case = struct { text: []const u8, keyword: bool };
    const cases = [_]Case{
        .{ .text = "It \\`MUST\\` hold.", .keyword = true },
        .{ .text = "It \\`MUST` hold.", .keyword = true },
        .{ .text = "It \\\\\\`MUST` hold.", .keyword = true },
        // A backslash that another escapes escapes nothing itself.
        .{ .text = "It \\\\`MUST` hold.", .keyword = false },
        // Within a code span, a backslash is itself, and the span ends.
        .{ .text = "It `\\` MUST `\\` hold.", .keyword = true },
        .{ .text = "It `MUST\\` hold.", .keyword = false },
        // After the escaped one, the next backtick starts a span.
        .{ .text = "It \\``MUST` hold.", .keyword = false },
        // A span goes on over the end of a line.
        .{ .text = "It `has\nMUST` in it.", .keyword = false },
        .{ .text = "It \\`has\nMUST` in it.", .keyword = true },
    };
    for (cases) |c| {
        errdefer std.debug.print("{s}\n", .{c.text});
        const content = try testing.allocator.print("{s}\n\n---\n\n# § 1 One\n", .{c.text});
        defer testing.allocator.free(content);
        var r = try parseTest(content);
        defer r.deinit();
        const in_context = for (r.diags.items) |d| {
            const says = "requirement keyword 'MUST' in context";
            if (std.mem.find(u8, d.message, says) != null) break true;
        } else false;
        try testing.expectEqual(c.keyword, in_context);
    }
}

/// A requirement a test expects of a leaf.
const Wanted = struct { word: []const u8, line: u32, column: u32, sentence: []const u8 };

/// Fails unless the leaf at `index` of `r`'s file has exactly the
/// requirements `wanted`, in order, each with its keyword where its sentence
/// says it is.
fn expectRequirements(r: *const Parsed, index: usize, wanted: []const Wanted) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const got = try requirements(arena_state.allocator(), &r.file, index);
    errdefer for (got) |q| std.debug.print("got {s} at {d}:{d} in '{s}'\n", .{
        q.word,
        q.line,
        q.column,
        q.sentence,
    });
    try testing.expectEqual(wanted.len, got.len);
    for (wanted, got) |w, q| {
        try testing.expectEqualStrings(w.word, q.word);
        try testing.expectEqual(w.line, q.line);
        try testing.expectEqual(w.column, q.column);
        try testing.expectEqualStrings(w.sentence, q.sentence);
        try testing.expectEqualStrings(w.word, q.sentence[q.offset..][0..w.word.len]);
    }
}

// specrail: verifies specs/cli/judge.spec.md § 2.2 Requirements
test "a leaf's requirements are its MUST, REQUIRED and SHALL outside code, in order" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\It MUST work. It SHOULD be fast, and MAY cache. Code like `MUST` is
        \\quoted. It SHALL NOT crash, and logging is REQUIRED.
        \\- specrail: see specs/a.spec.md § 1 What MUST be cited
        \\
        \\```
        \\MUST inside a fence
        \\```
        \\
        \\Lowercase must, MUSTARD, OPTIONAL and RECOMMENDED are none.
        \\
    );
    defer r.deinit();
    try expectRequirements(&r, 0, &.{
        .{ .word = "MUST", .line = 3, .column = 4, .sentence = "It MUST work." },
        .{
            .word = "SHALL",
            .line = 4,
            .column = 12,
            .sentence = "It SHALL NOT crash, and logging is REQUIRED.",
        },
        .{
            .word = "REQUIRED",
            .line = 4,
            .column = 44,
            .sentence = "It SHALL NOT crash, and logging is REQUIRED.",
        },
    });
}

/// The clause of each requirement of the leaf `index` of `r`, in order.
fn clausesOf(r: *const Parsed, arena: Allocator, index: usize) ![]const []const u8 {
    const got = try requirements(arena, &r.file, index);
    const out = try arena.alloc([]const u8, got.len);
    for (got, out) |q, *c| {
        try testing.expectEqualStrings(q.word, q.clause[q.clause_offset..][0..q.word.len]);
        c.* = q.clause;
    }
    return out;
}

// specrail: verifies specs/cli/judge.spec.md § 2.5 Clauses
test "a requirement's clause runs from its group's start or the handover to it, to the next" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r = try parseTest(
        \\# § 1 One
        \\
        \\It MUST read, and it MUST NOT write. When asked, A MUST b and C SHALL d.
        \\P MUST q, but Q SHOULD r, and S MAY t, or U MUST v. Y MUST f, g or h.
        \\It MUST print `MUST`, and exit. X MUST a;
        \\Y MUST b. It MUST log ( it MUST be brief ) and go.
        \\
    );
    defer r.deinit();
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "It MUST read",
        "it MUST NOT write.",
        // From the start of the sentence, though a comma comes before the keyword.
        "When asked, A MUST b",
        "C SHALL d.",
        // SHOULD and MAY take clauses of their own, which are not requirements.
        "P MUST q",
        "U MUST v.",
        // One keyword in its sentence governs all of it.
        "Y MUST f, g or h.",
        // A keyword in a code span is no keyword.
        "It MUST print `MUST`, and exit.",
        // Without the whitespace at either end, a line break included.
        "X MUST a",
        "Y MUST b.",
        "It MUST log ( it MUST be brief ) and go.",
        "it MUST be brief",
    }), try clausesOf(&r, arena, 0));
    var one = try parseTest("# § 1 One\n\nWhen it is `none`, it MUST stop, and say so.\n");
    defer one.deinit();
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{"When it is `none`, it MUST stop, and say so."}),
        try clausesOf(&one, arena, 0),
    );
}

// specrail: verifies specs/cli/judge.spec.md § 2.6 Groups
test "a keyword's group is the innermost pair of marks around it, and counts for nothing outside" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A keyword in a group governs a clause in it, and hands over nothing
    // outside it; what a group holds hands over nothing outside it either.
    var grouped = try parseTest(
        \\# § 1 One
        \\
        \\It MUST print the message (which MUST end with a newline), and exit.
        \\It MUST accept a key (a token, or a password) MUST log it.
        \\It MUST print "done, or failed" MUST exit. It MUST print [a, or b] and MUST exit.
        \\It MUST print “it MUST stop, or it MUST wait” and exit.
        \\It MUST print {a, or b} MUST exit. It MUST print ‘a, or b’ MUST exit.
        \\It MUST print (a [b, and c] d) MUST exit. It MUST read a) b, and it MUST go.
        \\It MUST read (a, and it MUST go. It MUST read [a), and it MUST go].
        \\
    );
    defer grouped.deinit();
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "It MUST print the message (which MUST end with a newline), and exit.",
        "which MUST end with a newline",
        "It MUST accept a key (a token, or a password)",
        "MUST log it.",
        "It MUST print \"done, or failed\"",
        "MUST exit.",
        "It MUST print [a, or b]",
        "MUST exit.",
        "It MUST print \u{201c}it MUST stop, or it MUST wait\u{201d} and exit.",
        "it MUST stop",
        "it MUST wait",
        "It MUST print {a, or b}",
        "MUST exit.",
        "It MUST print \u{2018}a, or b\u{2019}",
        "MUST exit.",
        // The innermost pair: what [b, and c] holds counts for nothing in (a ... d).
        "It MUST print (a [b, and c] d)",
        "MUST exit.",
        // A closing mark that pairs with none groups nothing.
        "It MUST read a) b",
        "it MUST go.",
        // So does an opening mark that nothing closes.
        "It MUST read (a",
        "it MUST go.",
        // `)` closes no group opened by `[`, and `]` does.
        "It MUST read [a), and it MUST go].",
        "a), and it MUST go",
    }), try clausesOf(&grouped, arena, 0));
}

// specrail: verifies specs/cli/judge.spec.md § 2.6 Groups
test "marks in code spans make no group" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Were the marks in the code spans a pair, the second keyword would be
    // in a group of its own, and hand nothing over.
    for ([_][2][]const u8{
        .{ "(", ")" },
        .{ "[", "]" },
        .{ "{", "}" },
        .{ "\"", "\"" },
        .{ "“", "”" },
        .{ "‘", "’" },
    }) |marks| {
        const open, const close = marks;
        var r = try parseTest(try arena.print(
            "# § 1 One\n\nIt MUST start with `{s}`, and it MUST end with `{s}`.\n",
            .{ open, close },
        ));
        defer r.deinit();
        try testing.expectEqualDeep(@as([]const []const u8, &.{
            try arena.print("It MUST start with `{s}`", .{open}),
            try arena.print("it MUST end with `{s}`.", .{close}),
        }), try clausesOf(&r, arena, 0));
    }
}

// specrail: verifies specs/cli/judge.spec.md § 2.7 Separators
test "a keyword hands over to the next at the last separator of its group between them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r = try parseTest(
        \\# § 1 One
        \\
        \\X MUST e; Y MUST f. P MUST q, but Q MUST r or S MUST t. It MUST y, z and MUST be done.
        \\`a; b, and c` MUST u `v, or w` and MUST x. A MUST b C MUST d.
        \\It MUST accept a key (a token, or a password) MUST log it.
        \\
    );
    defer r.deinit();
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "X MUST e",
        "Y MUST f.",
        // `, but` is one separator, and belongs to neither clause.
        "P MUST q",
        "Q MUST r",
        "S MUST t.",
        // The last separator between the two keywords, not the first.
        "It MUST y, z",
        "MUST be done.",
        // Code spans and groups inside the keyword's group hold no separator of it.
        "`a; b, and c` MUST u `v, or w`",
        "MUST x.",
        // With no separator between them, at the next keyword.
        "A MUST b C",
        "MUST d.",
        "It MUST accept a key (a token, or a password)",
        "MUST log it.",
    }), try clausesOf(&r, arena, 0));
    // Dashes and colons hand over too, and a comma or colon only before a
    // space, so that a number such as 1,000 is no place to hand over.
    var marks = try parseTest(
        \\# § 1 One
        \\
        \\It MUST read the file — it MUST NOT write it. It MUST do two things: it MUST
        \\read, and it MUST write. A MUST b - c MUST d -- e MUST f. It MUST take 1,000 or 10:30
        \\MUST pass. G MUST h – i MUST j. K MUST l-m MUST n.
        \\
    );
    defer marks.deinit();
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "It MUST read the file",
        "it MUST NOT write it.",
        "It MUST do two things",
        "it MUST\nread",
        "it MUST write.",
        "A MUST b",
        "c MUST d",
        "e MUST f.",
        "It MUST take 1,000",
        "10:30\nMUST pass.",
        "G MUST h",
        "i MUST j.",
        // A `-` without whitespace on both sides is no separator.
        "K MUST l-m",
        "MUST n.",
    }), try clausesOf(&marks, arena, 0));
}

// specrail: verifies specs/cli/judge.spec.md § 2.7 Separators
test "the separators between two keywords belong to neither keyword's clause" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each separator on its own, and some with others right before them.
    const separators = [_][]const u8{
        ";",        ",",    ":",
        " —",
        " –",
        " -",       " --",  " and",
        " or",      " but", ", and",
        "; but",
        " — and",
        ", and or",
    };
    for (separators) |separator| {
        const text = try arena.print("# § 1 One\n\nIt MUST read{s} it MUST write.\n", .{separator});
        var r = try parseTest(text);
        defer r.deinit();
        try testing.expectEqualDeep(
            @as([]const []const u8, &.{ "It MUST read", "it MUST write." }),
            try clausesOf(&r, arena, 0),
        );
    }
}

// specrail: verifies specs/cli/judge.spec.md § 2.3 Sentences
test "a requirement's sentence ends at a stop before a space, or at a code block" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\It MUST print `a. b` and v1.2. Does it SHALL? It
        \\MUST wrap
        \\lines! Then it MUST print
        \\```
        \\code. MUST not count
        \\```
        \\and it MUST exit.
        \\
        \\# § 2 Two
        \\
        \\It MUST stop at the end
        \\
    );
    defer r.deinit();
    try expectRequirements(&r, 0, &.{
        .{ .word = "MUST", .line = 3, .column = 4, .sentence = "It MUST print `a. b` and v1.2." },
        .{ .word = "SHALL", .line = 3, .column = 40, .sentence = "Does it SHALL?" },
        .{ .word = "MUST", .line = 4, .column = 1, .sentence = "It\nMUST wrap\nlines!" },
        .{ .word = "MUST", .line = 5, .column = 16, .sentence = "Then it MUST print" },
        .{ .word = "MUST", .line = 9, .column = 8, .sentence = "and it MUST exit." },
    });
    try expectRequirements(&r, 1, &.{
        .{ .word = "MUST", .line = 13, .column = 4, .sentence = "It MUST stop at the end" },
    });
}

// specrail: verifies specs/cli/judge.spec.md § 2.3 Sentences
test "a requirement's sentence ends with its paragraph or list item, without citations" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\It MUST log in
        \\specrail: see specs/a.spec.md § 1 Accounts
        \\and it MUST log out.
        \\
        \\It MUST stop
        \\
        \\Then it MUST go on
        \\- It MUST accept a password
        \\  that is long
        \\- It MUST reject an empty one
        \\1. It SHALL count
        \\
    );
    defer r.deinit();
    try expectRequirements(&r, 0, &.{
        .{ .word = "MUST", .line = 3, .column = 4, .sentence = "It MUST log in" },
        .{ .word = "MUST", .line = 5, .column = 8, .sentence = "and it MUST log out." },
        .{ .word = "MUST", .line = 7, .column = 4, .sentence = "It MUST stop" },
        .{ .word = "MUST", .line = 9, .column = 9, .sentence = "Then it MUST go on" },
        .{
            .word = "MUST",
            .line = 10,
            .column = 6,
            .sentence = "It MUST accept a password\n  that is long",
        },
        .{ .word = "MUST", .line = 12, .column = 6, .sentence = "It MUST reject an empty one" },
        .{ .word = "SHALL", .line = 13, .column = 7, .sentence = "It SHALL count" },
    });
    // A code span ends with its list item, as its sentence does.
    var spans = try parseTest(
        \\# § 1 One
        \\
        \\- It MUST stay a `
        \\- `MUST` in code, but it SHALL count
        \\
    );
    defer spans.deinit();
    try expectRequirements(&spans, 0, &.{
        .{ .word = "MUST", .line = 3, .column = 6, .sentence = "It MUST stay a `" },
        .{
            .word = "SHALL",
            .line = 4,
            .column = 26,
            .sentence = "`MUST` in code, but it SHALL count",
        },
    });
}

// specrail: verifies specs/format/references.spec.md § 2.4 Citations in spec files
test "citations are found outside code blocks and heading lines, and references are not" {
    var r = try parseTest(
        \\Context.
        \\specrail: see specs/a.spec.md § 1 One
        \\## specrail: see specs/a.spec.md § 2 A heading
        \\
        \\---
        \\
        \\# § 1 One
        \\
        \\It MUST work.
        \\- specrail: see specs/a.spec.md § 2 Listed
        \\<!-- specrail: see specs/a.spec.md § 3 Hidden -->
        \\// specrail: verifies specs/a.spec.md § 4 A reference
        \\specrail: specs/a.spec.md § 5 No word
        \\
        \\```
        \\specrail: see specs/a.spec.md § 6 Fenced
        \\```
        \\
    );
    defer r.deinit();
    try r.expectClean();
    const cited = r.file.citations;
    try testing.expectEqual(@as(usize, 3), cited.len);
    try testing.expectEqual(@as(u32, 2), cited[0].line);
    try testing.expectEqualStrings("One", cited[0].ref.result.ok.title);
    try testing.expectEqual(@as(u32, 10), cited[1].line);
    try testing.expectEqual(@as(u32, 3), cited[1].ref.column);
    try testing.expectEqualStrings("Hidden", cited[2].ref.result.ok.title);
}

// specrail: verifies specs/format/spec-files.spec.md § 5.3 Leaves state requirements
test "a built leaf without a keyword is an error, saying to state one or move the text" {
    var r = try parseTest(
        \\# § 1 Done
        \\
        \\Just a description.
        \\
        \\# § 2 Unverified
        \\```toml
        \\status = "unverified"
        \\```
        \\Built, but untested.
        \\
        \\# § 3 Inherited
        \\```toml
        \\status = "unverified"
        \\```
        \\## § 3.1 Child
        \\
        \\Built under its parent.
        \\
        \\# § 4 Stated
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(1, .err, "leaf § 1 Done states no requirement; state it with a requirement " ++
        "keyword (MUST, SHOULD, MAY, ...) or move the text into context");
    try r.expect(5, .err, "leaf § 2 Unverified states no requirement");
    try r.expect(15, .err, "leaf § 3.1 Child states no requirement");
    // § 4 states its requirement, and § 3 is a parent, not a leaf.
    try testing.expectEqual(@as(usize, 3), r.count());
}

// specrail: verifies specs/format/spec-files.spec.md § 5.4 Unfinished leaves without requirements
test "a leaf not built yet without a keyword is a warning, with the same advice" {
    var r = try parseTest(
        \\# § 1 Planned
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\TBD.
        \\
        \\# § 2 In progress
        \\```toml
        \\status = "in-progress"
        \\```
        \\Being written.
        \\
        \\# § 3 Inherited
        \\```toml
        \\status = "planned"
        \\```
        \\## § 3.1 Child
        \\
        \\Planned under its parent.
        \\
        \\## § 3.2 Stated
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(1, .warning, "leaf § 1 Planned states no requirement; state it with a " ++
        "requirement keyword (MUST, SHOULD, MAY, ...) or move the text into context");
    try r.expect(8, .warning, "leaf § 2 In progress states no requirement");
    try r.expect(18, .warning, "leaf § 3.1 Child states no requirement");
    for (r.diags.items) |d| try testing.expectEqual(diag.Severity.warning, d.severity);
    try testing.expectEqual(@as(usize, 3), r.count());
}

// specrail: verifies specs/format/spec-files.spec.md § 6.1 Alternate section sign
test "percent stands in for the section sign in headings" {
    var r = try parseTest("# % 1 One\n\nIt MUST work.\n");
    defer r.deinit();
    try r.expectClean();
    try testing.expectEqualStrings("1", r.file.sections[0].number);
}

// specrail: verifies specs/format/metadata.spec.md § 1.1 Recognizing a block
test "only a toml block first after the heading is metadata" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\It MUST work.
        \\
        \\```toml
        \\status = "nonsense, but only an example"
        \\```
        \\
        \\# § 2 Two
        \\```yaml
        \\status: planned
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    try testing.expectEqual(Status.planned, r.file.sections[0].metadata.?.status.?);
    try testing.expectEqual(@as(?Metadata, null), r.file.sections[1].metadata);
}

// specrail: verifies specs/format/metadata.spec.md § 1.1 Recognizing a block
test "any other fenced code block is prose of its section" {
    const prose = [_][]const u8{
        // First after the heading, with another info string or none.
        "```toml example\nstatus = \"planned\"\n```\nIt MUST work.",
        "```TOML\nstatus = \"planned\"\n```\nIt MUST work.",
        "```yaml\nstatus: planned\n```\nIt MUST work.",
        "```\nstatus = \"planned\"\n```\nIt MUST work.",
        // A toml block, but after other content.
        "It MUST work.\n```toml\nstatus = \"planned\"\n```",
        "```text\n```\n```toml\nstatus = \"planned\"\n```\nIt MUST work.",
    };
    for (prose) |p| {
        errdefer std.debug.print("prose: {s}\n", .{p});
        const content = try testing.allocator.print("# § 1 One\n{s}\n", .{p});
        defer testing.allocator.free(content);
        var r = try parseTest(content);
        defer r.deinit();
        try r.expectClean();
        const section = r.file.sections[0];
        try testing.expectEqual(@as(?Metadata, null), section.metadata);
        const own = r.file.lines[section.own_start..section.own_end];
        try testing.expectEqualStrings(p, try std.mem.join(r.arena.allocator(), "\n", own));
    }
}

// specrail: verifies specs/format/metadata.spec.md § 1.1 Recognizing a block
test "a toml block after a section's metadata block is prose" {
    const later = "```toml\nstatus = \"planned\"\n```\nIt MUST work.";
    var r = try parseTest("# § 1 One\n```toml\nstatus = \"unverified\"\n```\n" ++ later);
    defer r.deinit();
    try r.expectClean();
    const section = r.file.sections[0];
    try testing.expectEqual(Status.unverified, section.metadata.?.status.?);
    const own = r.file.lines[section.own_start..section.own_end];
    try testing.expectEqualStrings(later, try std.mem.join(r.arena.allocator(), "\n", own));
}

// specrail: verifies specs/format/metadata.spec.md § 2.5 No comments in metadata blocks
test "comments in metadata blocks are errors" {
    var r = try parseTest(
        "# § 1 One\n```toml\n# why\nstatus = \"planned\" # because\n```\nIt MUST work.\n",
    );
    defer r.deinit();
    try r.expect(3, .err, "comments are not allowed");
    try r.expect(4, .err, "comments are not allowed");
}

// specrail: verifies specs/format/metadata.spec.md § 3.1 Known keys
test "known keys must have the right types" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\status         = "planned"
        \\due            = 2027-06-29
        \\assigned       = "agent-7"
        \\assigned-until = 2026-11-17T16:00:00Z
        \\dependencies   = ["specs/t.spec.md § 2 Two"]
        \\```
        \\It MUST work.
        \\
        \\# § 2 Two
        \\```toml
        \\status         = 1
        \\due            = "tomorrow"
        \\assigned       = true
        \\assigned-until = 2026-11-17
        \\dependencies   = "specs/t.spec.md § 1 One"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    const m = r.file.sections[0].metadata.?;
    try testing.expectEqualStrings("agent-7", m.assigned.?);
    try testing.expectEqual(@as(u8, 29), m.due.?.day);
    try testing.expectEqualStrings("2", m.dependencies[0].form.number);
    for (13..18) |line| try r.expect(@intCast(line), .err, "must be");
}

// specrail: verifies specs/format/metadata.spec.md § 3.1 Known keys
test "a metadata block takes all six known keys, and reads the value of each" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\status         = "in-progress"
        \\due            = 2027-06-29
        \\assigned       = "agent-7"
        \\assigned-until = 2026-11-17T16:00:00Z
        \\dependencies   = ["specs/t.spec.md § 2 Two", "specs/u.spec.md § 1.3 Three"]
        \\platforms      = ["ios", "desktop"]
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    const m = r.file.sections[0].metadata.?;
    try testing.expectEqual(Status.in_progress, m.status.?);
    try testing.expectEqual(date.Date{ .year = 2027, .month = 6, .day = 29 }, m.due.?);
    try testing.expectEqualStrings("agent-7", m.assigned.?);
    try testing.expectEqualStrings("2026-11-17T16:00:00Z", m.assigned_until.?.text);
    try testing.expectEqual(@as(usize, 2), m.dependencies.len);
    try testing.expectEqualStrings("specs/t.spec.md", m.dependencies[0].form.path);
    try testing.expectEqualStrings("Two", m.dependencies[0].form.title);
    try testing.expectEqualStrings("specs/u.spec.md", m.dependencies[1].form.path);
    try testing.expectEqualStrings("1.3", m.dependencies[1].form.number);
    try testing.expectEqual(@as(usize, 2), m.platforms.?.len);
    try testing.expectEqualStrings("ios", m.platforms.?[0].name);
    try testing.expectEqualStrings("desktop", m.platforms.?[1].name);
}

// specrail: verifies specs/format/metadata.spec.md § 3.2 Extension keys
test "an x- key is accepted with any value, and nothing is read from it" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\x-jira           = "ABC-1"
        \\x-n              = [1, 2]
        \\x-flag           = true
        \\x-when           = 2026-12-01
        \\x-status         = "planned"
        \\x-status_ios     = "planned"
        \\x-assigned       = "someone"
        \\x-platforms      = ["ios"]
        \\x-dependencies   = ["specs/t.spec.md § 2 Two"]
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    // Nothing is read from an x- key, even one named after a key specrail knows.
    const m = r.file.sections[0].metadata.?;
    try testing.expectEqual(@as(?Status, null), m.status);
    try testing.expectEqual(Status.done, r.file.sections[0].effective);
    try testing.expectEqual(@as(?[]const u8, null), m.assigned);
    try testing.expect(m.platforms == null);
    try testing.expectEqual(@as(usize, 0), m.platform_keys.len);
    try testing.expectEqual(@as(usize, 0), m.dependencies.len);
}

// specrail: verifies specs/format/metadata.spec.md § 3.5 Unknown keys
test "a key that no spec defines is an error, such as a misspelling" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\status   = "done"
        \\unjudged = "Checked by hand."
        \\stauts   = "planned"
        \\owner    = "auth"
        \\Status   = "planned"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(5, .err, "unknown metadata key 'stauts'");
    try r.expect(6, .err, "unknown metadata key 'owner'");
    try r.expect(7, .err, "unknown metadata key 'Status'");
    // `status` is this spec's, and `unjudged` the judge's.
    try testing.expectEqual(@as(usize, 3), r.count());
}

// specrail: verifies specs/format/metadata.spec.md § 4.1 Status values
test "a status is planned, in-progress, unverified or done, and nothing else" {
    try testing.expectEqual(@as(?Status, .planned), Status.parse("planned"));
    try testing.expectEqual(@as(?Status, .in_progress), Status.parse("in-progress"));
    try testing.expectEqual(@as(?Status, .unverified), Status.parse("unverified"));
    try testing.expectEqual(@as(?Status, .done), Status.parse("done"));
    const wrong = [_][]const u8{ "wip", "Done", "DONE", "in_progress", "inprogress", "", " done" };
    for (wrong) |value| try testing.expectEqual(@as(?Status, null), Status.parse(value));
}

// specrail: verifies specs/format/metadata.spec.md § 4.1 Status values
test "status must be planned, in-progress, unverified or done" {
    // The four statuses, then values that are none of them, near misses
    // among them.
    var r = try parseTest(
        \\# § 1 Planned
        \\```toml
        \\status = "planned"
        \\```
        \\It MUST work.
        \\# § 2 In progress
        \\```toml
        \\status = "in-progress"
        \\```
        \\It MUST work.
        \\# § 3 Unverified
        \\```toml
        \\status = "unverified"
        \\```
        \\It MUST work.
        \\# § 4 Done
        \\```toml
        \\status = "done"
        \\```
        \\It MUST work.
        \\# § 5 Wip
        \\```toml
        \\status = "wip"
        \\```
        \\It MUST work.
        \\# § 6 Capital
        \\```toml
        \\status = "Done"
        \\```
        \\It MUST work.
        \\# § 7 Underscore
        \\```toml
        \\status = "in_progress"
        \\```
        \\It MUST work.
        \\# § 8 Empty
        \\```toml
        \\status = ""
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(23, .err, "'wip' is not a status; use planned, " ++
        "in-progress, unverified or done");
    try r.expect(28, .err, "'Done' is not a status; use planned, " ++
        "in-progress, unverified or done");
    try r.expect(33, .err, "'in_progress' is not a status; use planned, " ++
        "in-progress, unverified or done");
    try r.expect(38, .err, "'' is not a status; use planned, " ++
        "in-progress, unverified or done");
    try testing.expectEqual(@as(usize, 4), r.count());
    const s = r.file.sections;
    try testing.expectEqual(@as(?Status, .planned), s[0].metadata.?.status);
    try testing.expectEqual(@as(?Status, .in_progress), s[1].metadata.?.status);
    try testing.expectEqual(@as(?Status, .unverified), s[2].metadata.?.status);
    try testing.expectEqual(@as(?Status, .done), s[3].metadata.?.status);
    for (s[4..]) |wrong| try testing.expectEqual(@as(?Status, null), wrong.metadata.?.status);
}

// specrail: verifies specs/format/metadata.spec.md § 4.2 Effective status
test "status is inherited from the nearest ancestor that sets one" {
    var built = try parseTest(
        "# § 1 Parent\n```toml\nstatus = \"unverified\"\n```\n## § 1.1 Child\n\nIt MUST work.\n",
    );
    defer built.deinit();
    try testing.expectEqual(Status.unverified, built.file.sections[1].effective);
    var r = try parseTest(
        \\# § 1 Parent
        \\```toml
        \\status = "planned"
        \\```
        \\## § 1.1 Inherits
        \\
        \\It MUST work.
        \\
        \\## § 1.2 Overrides
        \\```toml
        \\status = "done"
        \\```
        \\It MUST work.
        \\
        \\# § 2 Default
        \\
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expectClean();
    const s = r.file.sections;
    try testing.expectEqual(Status.planned, s[1].effective);
    try testing.expectEqual(Status.done, s[2].effective);
    try testing.expectEqual(Status.done, s[3].effective);
}

// specrail: verifies specs/format/metadata.spec.md § 5.1 Expiry needs an assignee
test "assigned-until without assigned is an error" {
    var r = try parseTest(
        "# § 1 One\n```toml\nassigned-until = 2026-11-17T16:00:00Z\n```\nIt MUST work.\n",
    );
    defer r.deinit();
    try r.expect(3, .err, "needs an 'assigned' key");
}

// specrail: verifies specs/format/metadata.spec.md § 5.2 Per-platform expiry needs an assignee
test "assigned-until_<platform> without assigned_<platform> is an error" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\assigned_android       = "agent-3"
        \\assigned-until_android = 2026-11-17T16:00:00Z
        \\assigned-until_ios     = 2026-11-17T16:00:00Z
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(5, .err, "'assigned-until_ios' needs an 'assigned_ios' key");
    try testing.expectEqual(@as(usize, 1), r.count());
}

// specrail: verifies specs/format/metadata.spec.md § 3.1 Known keys
test "platforms is a non-empty array of strings" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\platforms = ["mobile", "windows"]
        \\```
        \\## § 1.1 Empty
        \\```toml
        \\platforms = []
        \\```
        \\It MUST work.
        \\## § 1.2 Text
        \\```toml
        \\platforms = "ios"
        \\```
        \\It MUST work.
        \\## § 1.3 Number
        \\```toml
        \\platforms = ["ios", 1]
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    const names = r.file.sections[0].metadata.?.platforms.?;
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("windows", names[1].name);
    try testing.expectEqual(@as(u32, 3), names[1].line);
    try testing.expectEqual(@as(u32, 24), names[1].column);
    const kind = "'platforms' must be a non-empty array of the names of platforms and groups";
    try r.expect(7, .err, kind ++ ", not an empty array");
    try r.expect(12, .err, kind ++ ", not a string");
    try r.expect(17, .err, "'platforms' names platforms and groups with strings, not an integer");
    try testing.expectEqual(@as(usize, 3), r.count());
    for (r.file.sections[1..]) |sec| try testing.expect(sec.metadata.?.platforms == null);
}

// specrail: verifies specs/format/metadata.spec.md § 3.3 Per-platform keys
test "per-platform keys take the type of the key they extend" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\excluded_android       = "Android has no menu bar"
        \\status_ios             = "planned"
        \\due_ios                = 2027-03-01
        \\assigned_ios           = "agent-7"
        \\assigned-until_ios     = 2026-11-17T16:00:00Z
        \\```
        \\It MUST work.
        \\## § 1.1 Wrong
        \\```toml
        \\status_windows         = "wip"
        \\due_windows            = "soon"
        \\excluded_macos         = " \t"
        \\assigned_linux         = 7
        \\assigned-until_linux   = 2026-11-17
        \\status_linux           = 1
        \\excluded_windows       = ["No menu bar"]
        \\excluded_ios           = ""
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    const m = r.file.sections[0].metadata.?;
    try testing.expectEqual(@as(usize, 5), m.platform_keys.len);
    try testing.expectEqualStrings(
        "Android has no menu bar",
        m.platformKey(.excluded, "android").?.value.text,
    );
    try testing.expectEqual(Status.planned, m.platformKey(.status, "ios").?.value.status);
    try testing.expectEqual(@as(u32, 4), m.platformKey(.status, "ios").?.line);
    try testing.expectEqual(@as(i32, 2027), m.platformKey(.due, "ios").?.value.due.year);
    try testing.expectEqualStrings("agent-7", m.platformKey(.assigned, "ios").?.value.text);
    try testing.expect(m.platformKey(.status, "android") == null);
    try r.expect(12, .err, "'wip' is not a status");
    try r.expect(13, .err, "'due_windows' must be a local date");
    try r.expect(14, .err, "'excluded_macos' must give the reason the requirement cannot arise");
    try r.expect(15, .err, "'assigned_linux' must be a string");
    try r.expect(16, .err, "'assigned-until_linux' must be an offset date-time");
    try r.expect(17, .err, "'status_linux' must be a string, not");
    try r.expect(18, .err, "'excluded_windows' must be a string, not");
    try r.expect(19, .err, "'excluded_ios' must give the reason the requirement cannot arise");
    try testing.expectEqual(@as(usize, 0), r.file.sections[1].metadata.?.platform_keys.len);
}

// specrail: verifies specs/format/links.spec.md § 9.1 Links in reasons
test "a reason's links are those its text has once TOML's quotes and escapes are read" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\unjudged         = "as [§ 2 Say \"hi\"] and `[§ 3 Code]`, not \\[§ 4 Escaped]"
        \\excluded_android = '[specs/b.spec.md § 1 A \[x\]](x) or [specs/b.spec.md]'
        \\unjudged_ios     = "\u005b\u00a7 5 Five] too"
        \\assigned         = "[§ 6 Nobody]"
        \\x-note           = "[§ 7 Nothing]"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try testing.expectEqual(@as(usize, 0), r.count());
    // Only the keys that hold a reason have one, each on its line.
    try testing.expectEqual(@as(usize, 3), r.file.reasons.len);
    const unjudged = r.file.reasonOn(3).?;
    // Neither the code span nor the escaped bracket starts a link.
    try testing.expectEqual(@as(usize, 1), unjudged.links.len);
    const hi = unjudged.links[0].link.names.section;
    try testing.expectEqualStrings("2", hi.number);
    try testing.expectEqualStrings("Say \"hi\"", hi.title);
    // A literal string escapes nothing, so its backslashes are the link's.
    const excluded = r.file.reasonOn(4).?;
    try testing.expectEqual(@as(usize, 2), excluded.links.len);
    const b = excluded.links[0].link;
    try testing.expectEqualStrings("specs/b.spec.md", b.names.section.path);
    try testing.expectEqualStrings("A [x]", b.names.section.title);
    try testing.expectEqualStrings("x", b.target.?.of(excluded.text));
    try testing.expectEqualStrings("specs/b.spec.md", excluded.links[1].link.names.file);
    // A link that only the escapes spell out is one too, and is placed
    // where the line writes it.
    const ios = r.file.reasonOn(5).?;
    try testing.expectEqualStrings("Five", ios.links[0].link.names.section.title);
    try testing.expectEqual(@as(u32, 21), ios.columnOf(ios.links[0].link.span.start));
    const line = r.file.lines[4];
    const end = ios.columnOf(ios.links[0].link.span.end) - 1;
    try testing.expectEqualStrings(" too\"", line[end..]);
}

// specrail: verifies specs/cli/judge.spec.md § 6.1 The unjudged key
test "unjudged gives the reason a section is not judged, on every platform or on one" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\unjudged     = "the expected output lives in testdata/"
        \\unjudged_ios = "the simulator cannot run it"
        \\```
        \\It MUST work.
        \\# § 2 Wrong
        \\```toml
        \\unjudged         = " \t "
        \\unjudged_windows = 7
        \\unjudged_ios     = ""
        \\```
        \\It MUST work.
        \\# § 3 Typed
        \\```toml
        \\unjudged = true
        \\```
        \\It MUST work.
        \\# § 4 Blank
        \\```toml
        \\unjudged     = ""
        \\unjudged_ios = "\t \t"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    const m = r.file.sections[0].metadata.?;
    try testing.expectEqualStrings("the expected output lives in testdata/", m.unjudged.?);
    const ios = m.platformKey(.unjudged, "ios").?.value.text;
    try testing.expectEqualStrings("the simulator cannot run it", ios);
    // Each key is tried with a reason that is empty, and with one that is
    // only spaces and tabs.
    try r.expect(9, .err, "'unjudged' must give the reason the section is not judged");
    try r.expect(10, .err, "'unjudged_windows' must be a string");
    try r.expect(11, .err, "'unjudged_ios' must give the reason the section is not judged on ios");
    try r.expect(16, .err, "'unjudged' must be a string");
    try r.expect(21, .err, "'unjudged' must give the reason the section is not judged");
    try r.expect(22, .err, "'unjudged_ios' must give the reason the section is not judged on ios");
    try testing.expectEqual(@as(usize, 6), r.count());
    try testing.expect(r.file.sections[1].metadata.?.unjudged == null);
}

// specrail: verifies specs/format/metadata.spec.md § 3.4 Keys with an underscore
test "a key with an underscore is split there, and is unknown unless its parts fit" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\status_apple-tv2 = "planned"
        \\stat_ios         = "planned"
        \\status_iOS       = "planned"
        \\status_mac_os    = "planned"
        \\status_          = "planned"
        \\x-owner_team     = "a"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    const keys = r.file.sections[0].metadata.?.platform_keys;
    try testing.expectEqual(@as(usize, 1), keys.len);
    try testing.expectEqualStrings("apple-tv2", keys[0].platform);
    for ([_]u32{ 4, 5, 6, 7 }) |line| try r.expect(line, .err, "unknown metadata key");
    try testing.expectEqual(@as(usize, 4), r.count());
    try testing.expectEqual(PlatformKey.Base.assigned_until, splitKey("assigned-until_ios").?.base);
    try testing.expect(splitKey("x-status_ios") == null);
    try testing.expect(splitKey("status") == null);
}

// specrail: verifies specs/format/metadata.spec.md § 6.1 Entry syntax
test "dependency entries are in reference form" {
    var r = try parseTest(
        \\# § 1 One
        \\```toml
        \\dependencies = [
        \\  "specs/other.spec.md % 2.1 Two",
        \\  "specs/other.spec.md two",
        \\  3,
        \\  "specs/other.spec.md § Two",
        \\  "specs/other.spec.md § 2.1",
        \\  "§ 2.1 Two",
        \\]
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try testing.expectEqualStrings("Two", r.file.sections[0].metadata.?.dependencies[0].form.title);
    // Without the section sign, the number, the title, or the path.
    try r.expect(5, .err, "invalid dependency entry: expected '§' (or '%') and a section number");
    try r.expect(6, .err, "must be strings");
    try r.expect(7, .err, "invalid dependency entry: expected a section number");
    try r.expect(8, .err, "invalid dependency entry: expected a section title after the number");
    try r.expect(9, .err, "invalid dependency entry");
}

// specrail: verifies specs/format/metadata.spec.md § 6.1 Entry syntax
test "check reports each dependency entry that is not in reference form, at the entry" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST hold.\n");
    try s.write("src/t.zig", "// specrail: verifies specs/a.spec.md § 1 One\ntest {}\n");
    try s.write("specs/b.spec.md",
        \\# § 1 Waits
        \\```toml
        \\status       = "planned"
        \\dependencies = [
        \\  "specs/a.spec.md § 1 One",
        \\  "specs/a.spec.md",
        \\  "specs/a.spec.md § One",
        \\  "specs/a.spec.md § 1",
        \\]
        \\```
        \\It MUST wait.
        \\
    );
    const o = try s.runAtRoot(&.{ "check", "--errors-only" });
    try testing.expectEqual(@as(u8, 1), o.code);
    // The entry in reference form, on line 5, is not reported; each of the
    // three that are not is, as an error at its own line and column.
    const invalid = "error: invalid dependency entry: expected ";
    try testing.expectEqualStrings(
        "specs/b.spec.md:6:3: " ++ invalid ++ "'§' (or '%') and a section number " ++
            "[malformed-dependency]\n" ++
            "specs/b.spec.md:7:3: " ++ invalid ++ "a section number made of positive " ++
            "integers joined by '.', such as 1.2 [malformed-dependency]\n" ++
            "specs/b.spec.md:8:3: " ++ invalid ++ "a section title after the number " ++
            "[malformed-dependency]\n" ++
            "check: 3 errors, 0 warnings; 1/1 done leaves covered; 1 planned, 0 in progress, " ++
            "0 unverified\n",
        o.stdout,
    );
}

// specrail: verifies specs/format/links.spec.md § 1.1 Link text
test "links are found in context and own prose, not in code, headings or citations" {
    var r = try parseTest(
        \\Context has [a link in context].
        \\
        \\## [In a heading in context]
        \\- specrail: see specs/a.spec.md § 1 Title with [a link in a citation]
        \\
        \\---
        \\
        \\# § 1 Parent [in a section heading]
        \\
        \\A parent has [a link in a parent], and `[in a code span]`.
        \\
        \\```text
        \\[In a fenced code block]
        \\```
        \\
        \\## § 1.1 Leaf
        \\It MUST have ![an image], \[an escaped bracket] and [a link
        \\over two lines], which are none, and [a link in a leaf].
        \\
    );
    defer r.deinit();
    const want = [_]struct { u32, []const u8 }{
        .{ 1, "a link in context" },
        .{ 10, "a link in a parent" },
        .{ 18, "a link in a leaf" },
    };
    try testing.expectEqual(want.len, r.file.links.len);
    for (want, r.file.links) |w, found| {
        try testing.expectEqual(w[0], found.line);
        try testing.expectEqualStrings(w[1], found.link.text.of(r.file.lines[found.line - 1]));
    }
}

// specrail: verifies specs/format/links.spec.md § 1.3 Link target
test "a link has no target when its ( is closed on a later line" {
    var r = try parseTest("As [§ 1 One](#-1-one\n) says, and [§ 2 Two](#-2-two) too.\n");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 2), r.file.links.len);
    try testing.expectEqual(@as(?links.Span, null), r.file.links[0].link.target);
    const second = r.file.links[1].link.target.?;
    try testing.expectEqualStrings("#-2-two", second.of(r.file.lines[1]));
}

// specrail: verifies specs/format/links.spec.md § 7.1 Keywords in links
test "a requirement keyword in a section link's text is none" {
    var r = try parseTest(
        \\Context that cites [specs/b.spec.md § 1 Users MUST log in](b.spec.md#-1-users-must-log-in).
        \\
        \\---
        \\
        \\# § 1 One
        \\
        \\It MUST hold, as [§ 2 Users SHALL log in](#-2-users-shall-log-in) says.
        \\
        \\# § 2 Users SHALL log in
        \\
        \\It MUST be so.
        \\
    );
    defer r.deinit();
    for (r.diags.items) |d| {
        if (std.mem.find(u8, d.message, "keyword") != null) return error.TestUnexpectedResult;
    }
    const reqs = try requirements(r.arena.allocator(), &r.file, 0);
    try testing.expectEqual(@as(usize, 1), reqs.len);
    try testing.expectEqualStrings("MUST", reqs[0].word);
}

// specrail: verifies specs/format/links.spec.md § 7.3 Judge sentences
test "a requirement's sentence does not end inside a link" {
    var r = try parseTest(
        \\# § 1 One
        \\
        \\It MUST hold, as [§ 2 Done. Or not?](#-2-done-or-not) says. Then more.
        \\
        \\# § 2 Done. Or not?
        \\
        \\It MUST be.
        \\
    );
    defer r.deinit();
    const reqs = try requirements(r.arena.allocator(), &r.file, 0);
    try testing.expectEqualStrings(
        "It MUST hold, as [§ 2 Done. Or not?](#-2-done-or-not) says.",
        reqs[0].sentence,
    );
}

// specrail: verifies specs/cli.spec.md § 3.2.5 Spec file codes
test "check reports each problem of a spec file's structure under its code" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const leaf = "# § 1 One\n\nIt MUST work.\n";
    // Each file has one problem: text before the first section heading; a
    // separator with no context above it; a section heading in the
    // context; a heading made by underlining a line; a heading below the
    // separator that is not a section's; § 1.1 at level 1; a first heading
    // at level 2; a jump from level 1 to level 3; a code block never
    // closed; § 2 where § 1 belongs; and § 1 One twice.
    try s.write("specs/before.spec.md", "Intro.\n" ++ leaf);
    try s.write("specs/empty.spec.md", "\n---\n\n" ++ leaf);
    try s.write("specs/context.spec.md", "# § 1 One\n\n---\n\n" ++ leaf);
    try s.write("specs/setext.spec.md", leaf ++ "\nTitle\n=====\n");
    try s.write("specs/malformed.spec.md", leaf ++ "\n## Notes\n");
    try s.write("specs/mismatch.spec.md", leaf ++ "\n# § 1.1 Two\n\nIt MUST work.\n");
    try s.write("specs/first.spec.md", "#" ++ leaf);
    try s.write("specs/jump.spec.md", "# § 1 One\n\n### § 1.1.1 Deep\n\nIt MUST work.\n");
    try s.write("specs/unclosed.spec.md", leaf ++ "\n```zig\nconst a = 1;\n");
    try s.write("specs/order.spec.md", "# § 2 One\n\nIt MUST work.\n");
    try s.write("specs/duplicate.spec.md", leaf ++ "\n" ++ leaf);
    // A requirement keyword in the context, and one in a parent's prose.
    try s.write("specs/keyword.spec.md", "It MUST be.\n\n---\n\n" ++ leaf ++
        "\n## § 1.1 Two\n\nIt MUST work.\n");
    // A leaf without a requirement: built, then planned.
    try s.write("specs/none.spec.md", "# § 1 Done\n\nNo keyword.\n\n# § 2 Planned\n```toml\n" ++
        "status = \"planned\"\n```\nNo keyword.\n");
    const o = try s.runAtRoot(&.{"check"});
    const want = [_]sandbox.Coded{
        .{ .where = "specs/before.spec.md:1", .code = .content_before_first_section },
        .{ .where = "specs/empty.spec.md:2", .code = .empty_context },
        .{ .where = "specs/context.spec.md:1", .code = .section_heading_in_context },
        .{ .where = "specs/setext.spec.md:6", .code = .setext_heading },
        .{ .where = "specs/malformed.spec.md:5", .code = .malformed_section_heading },
        .{ .where = "specs/mismatch.spec.md:5", .code = .heading_level_mismatch },
        .{ .where = "specs/first.spec.md:1", .code = .first_heading_not_level_1 },
        .{ .where = "specs/jump.spec.md:3", .code = .heading_level_jump },
        .{ .where = "specs/unclosed.spec.md:5", .code = .unclosed_code_block },
        .{ .where = "specs/order.spec.md:1", .code = .section_out_of_order },
        .{ .where = "specs/duplicate.spec.md:5", .code = .duplicate_section },
        .{ .where = "specs/keyword.spec.md:1", .code = .requirement_outside_leaf },
        .{ .where = "specs/keyword.spec.md:7", .code = .requirement_outside_leaf },
        .{ .where = "specs/none.spec.md:1", .code = .leaf_without_requirement },
        .{
            .where = "specs/none.spec.md:5",
            .severity = .warning,
            .code = .leaf_without_requirement,
        },
    };
    for (want) |w| try sandbox.expectCoded(o.stdout, w);
}

// specrail: verifies specs/cli.spec.md § 3.2.6 Metadata codes
test "check reports each problem of a metadata block, or of specrail.toml's TOML, under its code" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
        \\[[platforms]]
        \\name    = "android"
        \\include = ["android/**"]
        \\
    );
    // The sections that dependency entries name: one with another title
    // than an entry gives, one planned, and one planned on iOS.
    try s.write("specs/target.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("specs/planned.spec.md", "# § 1 Later\n```toml\nstatus = \"planned\"\n```\n" ++
        "It MUST work.\n");
    try s.write("specs/ios-later.spec.md", "# § 1 Later\n```toml\nplatforms  = [\"ios\"]\n" ++
        "status_ios = \"planned\"\n```\nIt MUST work.\n");
    // Each case is the metadata block of a leaf in a file of its own, whose
    // line 3 is the block's first.
    const Case = struct { block: []const u8, line: u32 = 3, code: diag.Code };
    const cases = [_]Case{
        .{ .block = "status = ", .code = .invalid_toml },
        .{ .block = "[t]", .code = .unsupported_table },
        .{ .block = "x-a = { b = 1 }", .code = .unsupported_inline_table },
        .{ .block = "x-a.b = 1", .code = .unsupported_dotted_key },
        .{ .block = "\"status\" = \"done\"", .code = .unsupported_quoted_key },
        .{ .block = "x-a = '''b'''", .code = .unsupported_multi_line_string },
        .{ .block = "x-a = 1.5", .code = .unsupported_float },
        .{ .block = "x-a = 07:32:00", .code = .unsupported_local_time },
        .{
            .block = "assigned       = \"me\"\nassigned-until = 2026-11-17T16:00:00",
            .line = 4,
            .code = .date_time_without_offset,
        },
        .{ .block = "status = \"done\"\nstatus = \"done\"", .line = 4, .code = .duplicate_key },
        .{ .block = "# why\nstatus = \"done\"", .code = .comment_in_metadata },
        .{ .block = "status = 1", .code = .wrong_metadata_type },
        .{
            .block = "platforms        = [\"ios\", \"android\"]\nexcluded_android = \"\"",
            .line = 4,
            .code = .empty_exclusion_reason,
        },
        .{ .block = "unjudged = \" \"", .code = .empty_unjudged_reason },
        .{ .block = "owner = \"me\"", .code = .unknown_metadata_key },
        .{ .block = "status = \"finished\"", .code = .unknown_status },
        .{ .block = "assigned-until = 2026-11-17T16:00:00Z", .code = .expiry_without_assignee },
        .{ .block = "dependencies = [\"specs/target.spec.md\"]", .code = .malformed_dependency },
        .{
            .block = "dependencies = [\"specs/gone.spec.md § 1 One\"]",
            .code = .dangling_dependency,
        },
        .{
            .block = "dependencies = [\"specs/target.spec.md § 1 Uno\"]",
            .code = .stale_dependency,
        },
        .{
            .block = "dependencies = [\"specs/planned.spec.md § 1 Later\"]",
            .code = .built_depends_on_unbuilt,
        },
        .{
            .block = "platforms    = [\"ios\"]\n" ++
                "dependencies = [\"specs/ios-later.spec.md § 1 Later\"]",
            .line = 4,
            .code = .cell_depends_on_unbuilt_cell,
        },
    };
    for (cases, 0..) |c, i| {
        const path = try arena.print("specs/case-{d}.spec.md", .{i});
        try s.write(path, try arena.print("# § 1 One\n```toml\n{s}\n```\nIt MUST work.\n", .{
            c.block,
        }));
    }
    const o = try s.runAtRoot(&.{"check"});
    for (cases, 0..) |c, i| {
        const at = try arena.print("specs/case-{d}.spec.md:{d}", .{ i, c.line });
        try sandbox.expectCoded(o.stdout, .{ .where = at, .code = c.code });
    }
    // specrail.toml with a statement that is not TOML, a table, and a key
    // given twice, each of which keeps check from running.
    const in_config = [_]Case{
        .{ .block = "spec_root = \"specs\"\nclaim_branch = ", .line = 2, .code = .invalid_toml },
        .{ .block = "spec_root = \"specs\"\n[platforms]", .line = 2, .code = .unsupported_table },
        .{
            .block = "spec_root = \"specs\"\nspec_root = \"specs\"",
            .line = 2,
            .code = .duplicate_key,
        },
    };
    for (in_config) |c| {
        try s.write("specrail.toml", try arena.print("{s}\n", .{c.block}));
        const refused = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 2), refused.code);
        const at = try arena.print("specrail.toml:{d}", .{c.line});
        try sandbox.expectCoded(refused.stderr, .{ .where = at, .code = c.code });
    }
}
