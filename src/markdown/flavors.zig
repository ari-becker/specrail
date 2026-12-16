//! The Markdown flavors whose anchors a project's links can follow, as
//! `specs/format/links.spec.md` § 5 and § 8 define them, and the anchors
//! they give a document's headings. A flavor is added by adding a tag to
//! `Flavor`, a module like `github.zig` for its rules, and its documents'
//! anchors to `src/markdown/anchors/`, and filling in each switch on it that the
//! compiler then points to.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const blocks = @import("blocks.zig");
const github = @import("github.zig");
const gitlab = @import("gitlab.zig");
const inline_text = @import("inline.zig");
const markdown = @import("markdown.zig");
const unicode = @import("unicode.zig");

/// The way a host renders Markdown, which decides the anchors of headings.
pub const Flavor = enum {
    github,
    gitlab,

    /// The flavor a project has when `markdown_flavor` is absent.
    pub const default: Flavor = .github;

    /// The flavor that `markdown_flavor` names `setting`, or null when it
    /// names none that specrail supports.
    pub fn named(setting: []const u8) ?Flavor {
        return std.meta.stringToEnum(Flavor, setting);
    }

    /// The name that `markdown_flavor` gives the flavor.
    pub fn name(f: Flavor) []const u8 {
        return @tagName(f);
    }

    /// How the flavor renders a heading into the text of its anchor.
    pub fn dialect(f: Flavor) markdown.Dialect {
        return switch (f) {
            .github => github.dialect,
            .gitlab => gitlab.dialect,
        };
    }

    fn lowercasing(f: Flavor) unicode.Lowercasing {
        return switch (f) {
            .github => github.lowercasing,
            .gitlab => gitlab.lowercasing,
        };
    }

    fn isWordChar(f: Flavor, cp: u21) bool {
        return switch (f) {
            .github => github.isWordChar(cp),
            .gitlab => gitlab.isWordChar(cp),
        };
    }
};

/// The names of the flavors specrail supports, as an error lists them, such
/// as `github and gitlab`.
pub const supported: []const u8 = names: {
    const all = @typeInfo(Flavor).@"enum".field_names;
    var text: []const u8 = all[0];
    for (all[1..], 1..) |n, i| text = text ++ (if (i + 1 == all.len) " and " else ", ") ++ n;
    break :names text;
};

/// A heading of a document, as a flavor renders it.
pub const Heading = struct {
    /// Its anchor: its slug, numbered when an earlier heading has it.
    anchor: []const u8,
    /// Whether its inline content holds a footnote reference.
    footnote: bool,
    /// The line it starts on, counted from 1.
    line: u32,
    /// Whether its inline content holds raw HTML.
    raw_html: bool,
    /// What its text becomes, lowercased and without what is not part of a
    /// word, its spaces turned into hyphens.
    slug: []const u8,

    /// Whether the anchor the flavor's host gives the heading can be known:
    /// not when raw HTML or a footnote reference is in it, or no word
    /// character, which check reports.
    pub fn knowable(h: Heading) bool {
        return !h.raw_html and !h.footnote and h.slug.len > 0;
    }
};

/// What a flavor makes of a document's headings.
pub const Document = struct {
    /// Its headings, in order.
    headings: []const Heading,
    /// Its HTML blocks and fenced code blocks, in order, whose lines are
    /// never headings.
    literals: []const blocks.Literal,
};

/// The headings of the Markdown document `text`, in order, with the anchors
/// that `flavor` gives them.
pub fn headings(
    arena: Allocator,
    flavor: Flavor,
    text: []const u8,
) Allocator.Error![]const Heading {
    return (try read(arena, flavor, text)).headings;
}

/// The Markdown document `text`, as `flavor` reads it.
pub fn read(arena: Allocator, flavor: Flavor, text: []const u8) Allocator.Error!Document {
    const dialect = flavor.dialect();
    const doc = try blocks.parse(arena, text, dialect.version);
    const ctx: inline_text.Context = .{
        .dialect = dialect,
        .footnotes = &doc.footnotes,
        .references = &doc.references,
    };
    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(arena);
    const out = try arena.alloc(Heading, doc.headings.len);
    errdefer arena.free(out);
    for (doc.headings, out) |h, *o| {
        const rendered = try inline_text.render(arena, h.content, ctx);
        const s = try slug(arena, flavor, rendered.text);
        const anchor = try numbered(arena, &used, s);
        o.* = .{
            .anchor = anchor,
            .footnote = rendered.footnote,
            .line = h.line,
            .raw_html = rendered.raw_html,
            .slug = s,
        };
    }
    return .{ .headings = out, .literals = doc.literals };
}

/// The slug that `flavor` makes of a heading's text.
pub fn slug(arena: Allocator, flavor: Flavor, text: []const u8) Allocator.Error![]const u8 {
    const lower = try unicode.lowercaseAlloc(arena, text, flavor.lowercasing());
    var out: std.ArrayList(u8) = try .initCapacity(arena, lower.len);
    var i: usize = 0;
    while (i < lower.len) {
        const d = unicode.decode(lower, i);
        if (d.codepoint == ' ') {
            try out.append(arena, '-');
        } else if (d.codepoint == '-' or flavor.isWordChar(d.codepoint)) {
            try out.appendSlice(arena, lower[i..][0..d.len]);
        }
        i += d.len;
    }
    return out.items;
}

/// `s`, or when an earlier heading has it as its anchor, `s` followed by `-`
/// and the smallest positive integer that no earlier heading has it with.
fn numbered(
    arena: Allocator,
    used: *std.StringHashMapUnmanaged(void),
    s: []const u8,
) Allocator.Error![]const u8 {
    var anchor = s;
    var n: usize = 0;
    while (used.contains(anchor)) {
        n += 1;
        anchor = try arena.print("{s}-{d}", .{ s, n });
    }
    try used.put(arena, anchor, {});
    return anchor;
}

/// Checks that `flavor` gives the headings of `doc`, one by one, the
/// anchors `want`. The flavors' own tests use it.
pub fn expectAnchors(flavor: Flavor, doc: []const u8, want: []const []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try headings(arena_state.allocator(), flavor, doc);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g.anchor);
}

/// Checks that `flavor` renders the headings of `doc`, one by one, into the
/// plain texts `want`, before any is lowercased or loses a character. The
/// flavors' own tests use it.
pub fn expectTexts(flavor: Flavor, doc: []const u8, want: []const []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dialect = flavor.dialect();
    const parsed = try blocks.parse(arena, doc, dialect.version);
    const ctx: inline_text.Context = .{
        .dialect = dialect,
        .footnotes = &parsed.footnotes,
        .references = &parsed.references,
    };
    try testing.expectEqual(want.len, parsed.headings.len);
    for (want, parsed.headings) |w, h| {
        const got = try inline_text.render(arena, h.content, ctx);
        try testing.expectEqualStrings(w, got.text);
    }
}

/// Checks that `flavor` makes of each text, the first of a pair, the slug
/// that is the second. The flavors' own tests use it.
pub fn expectSlugs(flavor: Flavor, pairs: []const [2][]const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (pairs) |pair| {
        const got = try slug(arena_state.allocator(), flavor, pair[0]);
        try testing.expectEqualStrings(pair[1], got);
    }
}

/// The documents of `src/markdown/anchors/`, each with the anchors that GitHub and
/// GitLab gave its headings, recorded by `tools/anchor-corpus.sh`.
const corpus = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
    corpusFile("blns"),
    corpusFile("blocks"),
    corpusFile("dedupe"),
    corpusFile("empty"),
    corpusFile("footnotes"),
    corpusFile("inline"),
    corpusFile("unicode"),
};

fn corpusFile(comptime name: []const u8) struct { []const u8, []const u8, []const u8, []const u8 } {
    return .{
        name,
        @embedFile("anchors/" ++ name ++ ".md"),
        @embedFile("anchors/" ++ name ++ ".github.json"),
        @embedFile("anchors/" ++ name ++ ".gitlab.json"),
    };
}

/// The anchors a host gave each heading of each document of a file, or null
/// for a heading it gave none.
const Record = []const []const ?[]const u8;

/// Compares the anchors `flavor` gives the documents of `text` with
/// `record`, and prints each difference; returns how many there are.
fn compare(
    arena: Allocator,
    flavor: Flavor,
    file: []const u8,
    text: []const u8,
    record: Record,
) Allocator.Error!usize {
    var differences: usize = 0;
    var docs = std.mem.splitSequence(u8, text, "\n+++ next document +++\n");
    var d: usize = 0;
    documents: while (docs.next()) |doc| : (d += 1) {
        const got = try headings(arena, flavor, doc);
        const want = record[d];
        if (got.len != want.len) {
            std.debug.print("{s} {s} document {d}: {d} headings, but the host rendered {d}\n", .{
                file, flavor.name(), d, got.len, want.len,
            });
            differences += 1;
            continue :documents;
        }
        compared: for (got, want) |g, w| {
            if (!g.knowable()) continue :compared;
            const expected = w orelse "(none)";
            if (std.mem.eql(u8, g.anchor, expected)) continue :compared;
            std.debug.print("{s} {s} line {d}: '{s}', but the host gave '{s}'\n", .{
                file, flavor.name(), g.line, g.anchor, expected,
            });
            differences += 1;
        }
    }
    return differences;
}

// specrail: see specs/format/links.spec.md § 8 Markdown flavors
test "each flavor gives the anchors its host gave" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var differences: usize = 0;
    for (corpus) |entry| {
        const name, const text, const github_json, const gitlab_json = entry;
        const records = [_]struct { Flavor, []const u8 }{
            .{ .github, github_json },
            .{ .gitlab, gitlab_json },
        };
        for (records) |r| {
            const record = try std.json.parseFromSliceLeaky(Record, arena, r[1], .{});
            differences += try compare(arena, r[0], name, text, record);
        }
    }
    try testing.expectEqual(@as(usize, 0), differences);
}
