//! The targets of the links in spec files, written as
//! `specs/format/links.spec.md` § 4 gives them. A command that changes spec
//! files works out their new content first, and this then writes the
//! targets from that content, since a target follows the anchor that the
//! heading it points at has after every change: fmt, mv, swap and rm all
//! end with it, so that none leaves a target behind.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const diag = @import("../diag.zig");
const flavors = @import("../markdown/flavors.zig");
const links = @import("../spec/links.zig");
const rewrite = @import("../spec/rewrite.zig");
const spec = @import("../spec/spec.zig");

/// A spec file, before and after a command's other changes.
pub const File = struct {
    /// Its content after them.
    after: []const u8,
    /// Its content before them; null for a file the command creates.
    before: ?[]const u8,
    /// Whether every target in it is written, as in a file fmt formats or
    /// one the command changes anyway; otherwise only those that were right
    /// before.
    every: bool,
    path: []const u8,
};

/// The anchors of a spec file's section headings, by the heading's line.
const Anchors = std.AutoHashMapUnmanaged(u32, []const u8);

/// The spec files of a project at one time, parsed, and the anchors of
/// their section headings, worked out as they are asked for.
const State = struct {
    anchors: []?Anchors,
    arena: Allocator,
    by_path: std.StringHashMapUnmanaged(usize) = .empty,
    files: []spec.SpecFile,
    flavor: flavors.Flavor,

    fn init(
        arena: Allocator,
        flavor: flavors.Flavor,
        paths: []const []const u8,
        contents: []const []const u8,
    ) Allocator.Error!State {
        var st: State = .{
            .anchors = try arena.alloc(?Anchors, paths.len),
            .arena = arena,
            .files = try arena.alloc(spec.SpecFile, paths.len),
            .flavor = flavor,
        };
        @memset(st.anchors, null);
        for (paths, contents, 0..) |p, c, i| {
            var found: diag.List = .empty;
            defer found.deinit(arena);
            st.files[i] = try spec.parse(arena, p, c, flavor, &found);
            try st.by_path.put(arena, p, i);
        }
        return st;
    }

    fn anchorsOf(st: *State, i: usize) Allocator.Error!*const Anchors {
        if (st.anchors[i] == null) {
            st.anchors[i] = try links.anchors(st.arena, st.flavor, st.files[i].lines);
        }
        return &st.anchors[i].?;
    }

    /// The target that `link`, in the spec file `from`, should have, or null
    /// when it names nothing that has one.
    fn target(st: *State, from: []const u8, link: links.Link) Allocator.Error!?[]const u8 {
        switch (link.names) {
            .file => |path| {
                if (!st.by_path.contains(path)) return null;
                return try links.fileTarget(st.arena, from, path);
            },
            .section => |form| {
                const path = if (form.path.len == 0) from else form.path;
                const i = st.by_path.get(path) orelse return null;
                const s = for (st.files[i].sections) |s| {
                    const same = std.mem.eql(u8, s.number, form.number) and
                        std.mem.eql(u8, s.title, form.title);
                    if (same) break s;
                } else return null;
                const anchor = (try st.anchorsOf(i)).get(s.line) orelse return null;
                return try links.sectionTarget(st.arena, from, path, anchor);
            },
            .external, .malformed, .other => return null,
        }
    }
};

/// The content of each of `files` with the targets of its links written,
/// as `File.every` says; null for a file this leaves as it was. `others`
/// are the project's spec files that the command does not change, which
/// links may point at.
pub fn write(
    arena: Allocator,
    flavor: flavors.Flavor,
    files: []const File,
    others: []const File,
) Allocator.Error![]?[]const u8 {
    const total = files.len + others.len;
    const paths = try arena.alloc([]const u8, total);
    const after = try arena.alloc([]const u8, total);
    const before_paths = try arena.alloc([]const u8, total);
    const before = try arena.alloc([]const u8, total);
    // Where each of `files` was, among the files that were there before.
    const was = try arena.alloc(?usize, files.len);
    var kept: usize = 0;
    for (files, was, 0..) |f, *w, i| {
        paths[i] = f.path;
        after[i] = f.after;
        w.* = if (f.before == null) null else kept;
        if (f.before) |b| {
            before_paths[kept] = f.path;
            before[kept] = b;
            kept += 1;
        }
    }
    for (others, files.len..) |f, i| {
        paths[i] = f.path;
        after[i] = f.after;
        before_paths[kept] = f.path;
        before[kept] = f.before orelse f.after;
        kept += 1;
    }
    var now = try State.init(arena, flavor, paths, after);
    var then = try State.init(arena, flavor, before_paths[0..kept], before[0..kept]);
    const out = try arena.alloc(?[]const u8, files.len);
    // By their places and not their paths, since a client can rename a file
    // onto another, and both are then at one path.
    for (files, now.files[0..files.len], was, out) |f, *file, w, *o| {
        const old = if (w) |j| &then.files[j] else null;
        o.* = try writeFile(arena, &now, &then, .{ .file = f, .now = file, .then = old });
    }
    return out;
}

/// A file to write, as it parses after a command's other changes, and
/// before them, when it was there.
const Parsed = struct {
    file: File,
    now: *const spec.SpecFile,
    then: ?*const spec.SpecFile,
};

/// One file's content with its targets written; null when none changes.
fn writeFile(arena: Allocator, now: *State, then: *State, p: Parsed) Allocator.Error!?[]const u8 {
    const f = p.file;
    const file = p.now;
    const raw = try rewrite.splitLines(arena, f.after);
    var changed = false;
    // Right to left, so that the offsets of the links left on a line hold.
    var k = file.links.len;
    while (k > 0) {
        k -= 1;
        const found = file.links[k];
        const want = (try now.target(f.path, found.link)) orelse continue;
        const line_body = rewrite.body(raw[found.line - 1]);
        const current: ?[]const u8 = if (found.link.target) |t| t.of(line_body) else null;
        if (current) |c| {
            if (std.mem.eql(u8, c, want)) continue;
        }
        if (!f.every and !(try wasRight(then, p.then, found, current))) continue;
        const at = if (found.link.target) |t| t.start else found.link.text.end + 1;
        const end = if (found.link.target) |t| t.end else at;
        const open: []const u8 = if (found.link.target == null) "(" else "";
        const close: []const u8 = if (found.link.target == null) ")" else "";
        raw[found.line - 1] = try std.mem.concat(arena, u8, &.{
            line_body[0..at],
            open,
            want,
            close,
            line_body[end..],
            rewrite.ending(raw[found.line - 1]),
        });
        changed = true;
    }
    return if (changed) try std.mem.concat(arena, u8, raw) else null;
}

/// Whether the link `found`, in a file whose lines the command left where
/// they were, had the target it should have before the command changed the
/// project: then it is kept right.
fn wasRight(
    then: *State,
    old: ?*const spec.SpecFile,
    found: links.Found,
    current: ?[]const u8,
) Allocator.Error!bool {
    const file = old orelse return false;
    const c = current orelse return false;
    for (file.links) |l| {
        if (l.line != found.line or l.link.span.start != found.link.span.start) continue;
        const had = (try then.target(file.path, l.link)) orelse return false;
        return std.mem.eql(u8, had, c);
    }
    return false;
}

fn expectWritten(files: []const File, others: []const File, want: []const ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try write(arena_state.allocator(), .github, files, others);
    for (want, got) |w, g| {
        if (w) |text| try testing.expectEqualStrings(text, g.?) else try testing.expectEqual(w, g);
    }
}

test "targets are written from the headings as they are after a command's changes" {
    const a = "# § 1 One\n\n## § 1.1 Two\n\nSee [§ 1 One] and [specs/b.spec.md § 1 Bee](x).\n";
    const b = "# § 1 Bee\n\nBack to [specs/a.spec.md].\n";
    try expectWritten(&.{
        .{ .after = a, .before = a, .every = true, .path = "specs/a.spec.md" },
    }, &.{
        .{ .after = b, .before = b, .every = false, .path = "specs/b.spec.md" },
    }, &.{
        "# § 1 One\n\n## § 1.1 Two\n\nSee [§ 1 One](#-1-one) and " ++
            "[specs/b.spec.md § 1 Bee](b.spec.md#-1-bee).\n",
    });
}

test "a target is kept right in a file the command does not change, and left wrong" {
    const before_b = "# § 1 Bee\n\n# § 2 Cee\n";
    const after_b = "# § 1 Cee\n\n# § 2 Bee\n";
    const a = "See [specs/b.spec.md § 2 Bee](b.spec.md#-2-bee) and " ++
        "[specs/b.spec.md § 1 Cee](nope).\n";
    try expectWritten(&.{
        .{ .after = a, .before = a, .every = false, .path = "specs/a.spec.md" },
    }, &.{
        .{ .after = after_b, .before = before_b, .every = false, .path = "specs/b.spec.md" },
    }, &.{null});
    // The first target is still right where its section went. The second
    // is wrong, and was wrong before, so the file is left as it was.
}
