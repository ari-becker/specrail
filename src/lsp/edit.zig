//! Editing for the language server: rename, document formatting, the
//! renumber action and file moves. Each works out new file contents with the
//! code `specrail fmt` and `specrail mv` use, so that the editor and the
//! command line never disagree, and turns them into LSP edits.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;

const edit = @import("../refactor/edit.zig");
const files = @import("../files.zig");
const fmt = @import("../refactor/fmt.zig");
const nav = @import("nav.zig");
const refs = @import("../spec/refs.zig");
const rewrite = @import("../spec/rewrite.zig");
const spec = @import("../spec/spec.zig");
const targets = @import("../refactor/targets.zig");
const text = @import("text.zig");

/// An edit to a document, as LSP has it.
pub const TextEdit = struct {
    range: nav.Range,
    insert: []const u8,

    /// Writes the edit with the names LSP gives its fields.
    pub fn jsonStringify(e: TextEdit, w: *json.Stringify) json.Stringify.Error!void {
        try w.write(.{ .range = e.range, .newText = e.insert });
    }
};

/// The edits to one document.
pub const FileEdit = struct {
    uri: []const u8,
    edits: []const TextEdit,
};

/// Edits across the workspace, as LSP's `WorkspaceEdit` with `changes`.
pub const WorkspaceEdit = struct {
    files: []const FileEdit,

    /// Writes the edits as an object of edit lists by URI.
    pub fn jsonStringify(we: WorkspaceEdit, w: *json.Stringify) json.Stringify.Error!void {
        try w.beginObject();
        try w.objectField("changes");
        try w.beginObject();
        for (we.files) |f| {
            try w.objectField(f.uri);
            try w.write(f.edits);
        }
        try w.endObject();
        try w.endObject();
    }
};

/// What an edit request comes to: the edits, or why there are none.
pub const Outcome = union(enum) {
    edit: WorkspaceEdit,
    refused: []const u8,
};

/// Where line `i` of `lines` starts; past the last line, the end of the
/// document.
fn lineStart(lines: []const []const u8, i: usize, encoding: text.Encoding) nav.Position {
    if (i < lines.len) return .{ .line = @intCast(i), .character = 0 };
    if (lines.len == 0) return .{ .line = 0, .character = 0 };
    const last = lines[lines.len - 1];
    if (rewrite.ending(last).len > 0) return .{ .line = @intCast(lines.len), .character = 0 };
    const end = text.column(last, last.len, encoding);
    return .{ .line = @intCast(lines.len - 1), .character = end };
}

/// The edits that turn `old` into `new`. When the number of lines stays, each
/// changed line is replaced; otherwise the stretch between the lines both
/// share at either end is replaced as one.
pub fn diff(
    arena: Allocator,
    old: []const u8,
    new: []const u8,
    encoding: text.Encoding,
) Allocator.Error![]const TextEdit {
    const a = try rewrite.splitLines(arena, old);
    const b = try rewrite.splitLines(arena, new);
    var out: std.ArrayList(TextEdit) = .empty;
    errdefer out.deinit(arena);
    if (a.len == b.len) {
        for (a, b, 0..) |x, y, i| {
            if (std.mem.eql(u8, x, y)) continue;
            const range: nav.Range = .{
                .start = lineStart(a, i, encoding),
                .end = lineStart(a, i + 1, encoding),
            };
            try out.append(arena, .{ .range = range, .insert = y });
        }
        return out.toOwnedSlice(arena);
    }
    var p: usize = 0;
    while (p < a.len and p < b.len and std.mem.eql(u8, a[p], b[p])) p += 1;
    var q: usize = 0;
    while (q < a.len - p and q < b.len - p) : (q += 1) {
        if (!std.mem.eql(u8, a[a.len - 1 - q], b[b.len - 1 - q])) break;
    }
    const range: nav.Range = .{
        .start = lineStart(a, p, encoding),
        .end = lineStart(a, a.len - q, encoding),
    };
    const replacement = try std.mem.concat(arena, u8, b[p .. b.len - q]);
    try out.append(arena, .{ .range = range, .insert = replacement });
    return out.toOwnedSlice(arena);
}

fn fileEdit(
    ix: *const nav.Index,
    arena: Allocator,
    path: []const u8,
    old: []const u8,
    new: []const u8,
) Allocator.Error!FileEdit {
    return .{ .uri = try ix.uri(arena, path), .edits = try diff(arena, old, new, ix.encoding) };
}

fn broken(arena: Allocator, path: []const u8) Allocator.Error!Outcome {
    const msg = "{s} has errors that keep specrail from rewriting it; check shows them";
    return .{ .refused = try arena.print(msg, .{path}) };
}

/// A heading to write anew while rewriting: which one, and its new title.
const Heading = struct {
    section: nav.SectionRef,
    title: []const u8,
};

/// Rewrites, with `rw`, the references in every source file and the
/// dependency entries in every spec file, and `heading` when given. Refuses
/// when a spec file that would change has errors, as `specrail mv` does.
fn rewriteAll(
    ix: *const nav.Index,
    arena: Allocator,
    rw: rewrite.Rewriter,
    heading: ?Heading,
) Allocator.Error!Outcome {
    var out: std.ArrayList(FileEdit) = .empty;
    errdefer out.deinit(arena);
    for (ix.source_files) |f| {
        const after = (try rewrite.rewriteReferences(arena, rw, f.content)) orelse continue;
        try out.append(arena, try fileEdit(ix, arena, f.path, f.content, after));
    }
    var all: std.ArrayList(targets.File) = .empty;
    defer all.deinit(arena);
    // Where each file is now, which its edits are made to.
    var origins: std.ArrayList([]const u8) = .empty;
    defer origins.deinit(arena);
    for (ix.analysis.specs) |*file| {
        if (!file.rewritable() and edit.namesChange(rw, file)) return broken(arena, file.path);
        const content = ix.contents.get(file.path) orelse continue;
        const lines = try rewrite.splitLines(arena, content);
        var changed = (try rewrite.rewriteSpec(arena, rw, file, lines)) != null;
        if (heading) |h| {
            if (h.section.file == file) {
                const s = file.sections[h.section.index];
                const line = &lines[s.line - 1];
                const hashes = "######"[0..s.level];
                const ending = rewrite.ending(line.*);
                const parts = .{ hashes, refs.section_sign, s.number, h.title, ending };
                line.* = try arena.print("{s} {s} {s} {s}{s}", parts);
                changed = true;
            }
        }
        if (changed and !file.rewritable()) return broken(arena, file.path);
        const final = rewrite.pathAfter(rw, file.path);
        try all.append(arena, .{
            .after = try std.mem.concat(arena, u8, lines),
            .before = content,
            .every = changed or !std.mem.eql(u8, final, file.path),
            .path = final,
        });
        try origins.append(arena, file.path);
    }
    // The targets follow what the edits change, as they do after mv.
    const written = try targets.write(arena, ix.analysis.markdown_flavor, all.items, &.{});
    for (all.items, written, origins.items) |f, w, origin| {
        const after = w orelse f.after;
        if (std.mem.eql(u8, after, f.before.?)) continue;
        try out.append(arena, try fileEdit(ix, arena, origin, f.before.?, after));
    }
    return .{ .edit = .{ .files = try out.toOwnedSlice(arena) } };
}

/// The section a rename starts from: the one whose heading the target is,
/// or that a reference or dependency entry names exactly.
fn sectionFor(ix: *const nav.Index, target: nav.Target) ?nav.SectionRef {
    const form = switch (target) {
        .file => return null,
        .heading => |h| return h,
        .named => |f| f,
    };
    const file = ix.analysis.file(form.path) orelse return null;
    for (file.sections, 0..) |s, i| {
        const same_number = std.mem.eql(u8, s.number, form.number);
        if (same_number and std.mem.eql(u8, s.title, form.title)) {
            return .{ .file = file, .index = i };
        }
    }
    return null;
}

/// Rewrites what names one section so that it names it by a new title.
const Retitle = struct {
    path: []const u8,
    number: []const u8,
    old_title: []const u8,
    title: []const u8,

    fn replace(context: *const anyopaque, form: refs.Form) ?rewrite.Replacement {
        const r: *const Retitle = @ptrCast(@alignCast(context));
        const same = std.mem.eql(u8, form.path, r.path) and
            std.mem.eql(u8, form.number, r.number) and std.mem.eql(u8, form.title, r.old_title);
        return if (same) .{ .title = r.title } else null;
    }

    fn rewriter(r: *const Retitle) rewrite.Rewriter {
        return .{ .context = r, .replaceFn = replace };
    }
};

/// Renames the section `target` is on or names exactly to `new_name`, and
/// rewrites everything naming it, as `specrail mv` would.
pub fn rename(
    ix: *const nav.Index,
    arena: Allocator,
    target: nav.Target,
    new_name: []const u8,
) Allocator.Error!Outcome {
    const sr = sectionFor(ix, target) orelse return .{
        .refused = "this does not match a heading exactly; check shows what it should say",
    };
    const title = std.mem.trim(u8, new_name, " \t");
    if (title.len == 0 or std.mem.findAny(u8, title, "\r\n") != null) {
        return .{ .refused = "a title is one line of text" };
    }
    if (!sr.file.rewritable()) return broken(arena, sr.file.path);
    const s = sr.file.sections[sr.index];
    // The same title changes nothing, as with `specrail mv`.
    if (std.mem.eql(u8, title, s.title)) return .{ .edit = .{ .files = &.{} } };
    if (sr.file.titleTaken(sr.index, s.number, title)) {
        return .{ .refused = "another section has this number and title already" };
    }
    const retitle: Retitle = .{
        .path = sr.file.path,
        .number = s.number,
        .old_title = s.title,
        .title = title,
    };
    return rewriteAll(ix, arena, retitle.rewriter(), .{ .section = sr, .title = title });
}

/// What the editor shows when a rename starts: the title, and where it is.
pub const Prepared = struct {
    range: nav.Range,
    placeholder: []const u8,
};

/// The title a rename at line `index` of the file at `path` would change;
/// null when there is no section to rename there.
pub fn prepare(ix: *const nav.Index, target: nav.Target, path: []const u8, index: u32) ?Prepared {
    const sr = sectionFor(ix, target) orelse return null;
    const title = sr.file.sections[sr.index].title;
    const line = text.lineAt(ix.contents.get(path) orelse return null, index);
    const at = std.mem.findLast(u8, line, title) orelse return null;
    return .{
        .range = .{
            .start = .{ .line = index, .character = text.column(line, at, ix.encoding) },
            .end = .{ .line = index, .character = text.column(line, at + title.len, ix.encoding) },
        },
        .placeholder = title,
    };
}

/// What document formatting comes to: the edits, or why there are none.
pub const Formatting = union(enum) {
    edits: []const TextEdit,
    refused: []const u8,
};

/// The edits `specrail fmt` would make to the spec file at `path`, except
/// renumbering; none for any other file.
pub fn format(ix: *const nav.Index, arena: Allocator, path: []const u8) Allocator.Error!Formatting {
    const file = ix.analysis.file(path) orelse return .{ .edits = &.{} };
    const content = ix.contents.get(path) orelse return .{ .edits = &.{} };
    const after = (try formattedText(ix, arena, file, content)) orelse {
        return .{ .refused = (try broken(arena, path)).refused };
    };
    return .{ .edits = try diff(arena, content, after, ix.encoding) };
}

/// `content`, the text of the spec file `file`, as fmt would write it but
/// for its sections' numbers, with the targets of its links; null when the
/// file has errors that keep fmt from rewriting it.
fn formattedText(
    ix: *const nav.Index,
    arena: Allocator,
    file: *const spec.SpecFile,
    content: []const u8,
) Allocator.Error!?[]const u8 {
    const path = file.path;
    const declared = ix.analysis.platforms;
    const formatted = (try fmt.formatKeepingNumbers(arena, file, content, declared)) orelse {
        return null;
    };
    // The file's link targets, which the other spec files are read for.
    var others: std.ArrayList(targets.File) = .empty;
    defer others.deinit(arena);
    for (ix.analysis.specs) |other| {
        if (std.mem.eql(u8, other.path, path)) continue;
        const c = ix.contents.get(other.path) orelse continue;
        try others.append(arena, .{ .after = c, .before = c, .every = false, .path = other.path });
    }
    const self = [_]targets.File{.{
        .after = formatted,
        .before = content,
        .every = true,
        .path = path,
    }};
    const written = try targets.write(arena, ix.analysis.markdown_flavor, &self, others.items);
    return written[0] orelse formatted;
}

/// The edits that renumber the spec file at `path` by position and rewrite
/// what names its sections, as `specrail fmt` would; null when its numbering
/// is in order, or it cannot be rewritten.
pub fn renumber(
    ix: *const nav.Index,
    arena: Allocator,
    path: []const u8,
) Allocator.Error!?WorkspaceEdit {
    const file = ix.analysis.file(path) orelse return null;
    if (file.broken or file.duplicate) return null;
    if (!try fmt.outOfOrder(arena, file)) return null;
    const outcome = try fmt.plan(
        arena,
        ix.spec_files,
        ix.source_files,
        &.{path},
        .{ .declared = ix.analysis.platforms, .flavor = ix.analysis.markdown_flavor },
    );
    var out: std.ArrayList(FileEdit) = .empty;
    errdefer out.deinit(arena);
    for (outcome.changes) |c| {
        try out.append(arena, try fileEdit(ix, arena, c.path, c.before, c.after));
    }
    return .{ .files = try out.toOwnedSlice(arena) };
}

/// A file or directory the editor is about to move, by project path.
pub const Move = struct {
    old: []const u8,
    new: []const u8,
};

/// The edits that make every reference and dependency entry naming a spec
/// file that `moves` move name its new path, as `specrail mv` would.
pub fn moveFiles(
    ix: *const nav.Index,
    arena: Allocator,
    moves: []const Move,
) Allocator.Error!Outcome {
    var paths: edit.Paths = .{};
    for (ix.analysis.specs) |file| {
        each: for (moves) |m| {
            if (!files.isUnder(file.path, m.old)) continue :each;
            const new = try std.mem.concat(arena, u8, &.{ m.new, file.path[m.old.len..] });
            try paths.moved.put(arena, file.path, new);
        }
    }
    if (paths.moved.count() == 0) return .{ .edit = .{ .files = &.{} } };
    return rewriteAll(ix, arena, paths.rewriter(), null);
}

test "a diff replaces changed lines, or the stretch between shared ends" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const same = try diff(arena, "a\nb\nc\n", "a\nB\nc\n", .utf8);
    try std.testing.expectEqual(@as(usize, 1), same.len);
    try std.testing.expectEqual(@as(u32, 1), same[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 2), same[0].range.end.line);
    try std.testing.expectEqualStrings("B\n", same[0].insert);
    const fewer = try diff(arena, "a\n\nb\nc\n", "a\nb\nc\n", .utf8);
    try std.testing.expectEqual(@as(usize, 1), fewer.len);
    try std.testing.expectEqual(@as(u32, 1), fewer[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 2), fewer[0].range.end.line);
    try std.testing.expectEqualStrings("", fewer[0].insert);
    const tail = try diff(arena, "a\nb", "a\nb\nc", .utf8);
    try std.testing.expectEqual(nav.Position{ .line = 1, .character = 0 }, tail[0].range.start);
    try std.testing.expectEqual(nav.Position{ .line = 1, .character = 1 }, tail[0].range.end);
    try std.testing.expectEqualStrings("b\nc", tail[0].insert);
}

// ---------------------------------------------------------------- fuzz tests

const testing = std.testing;

const diag = @import("../diag.zig");
const fuzzing = @import("../testing/fuzzing.zig");
const mv = @import("../refactor/mv.zig");
const project = @import("../project.zig");
const sandbox = @import("../testing/sandbox.zig");

const fuzzed = edit.fuzzed;

/// The server's index of a project held in memory.
fn indexOf(arena: Allocator, proj: project.Project, encoding: text.Encoding) !nav.Index {
    return nav.Index.build(arena, proj, encoding, 20774 * 86400);
}

/// The byte offset in `content` of the LSP position `at`.
fn offsetOf(content: []const u8, at: nav.Position, encoding: text.Encoding) usize {
    var start: usize = 0;
    var line: u32 = 0;
    // Each step passes one line.
    while (line < at.line) : (line += 1) {
        const newline = std.mem.findScalarPos(u8, content, start, '\n') orelse return content.len;
        start = newline + 1;
    }
    return start + text.byteOffset(text.lineAt(content[start..], 0), at.character, encoding);
}

fn startsBefore(_: void, a: TextEdit, b: TextEdit) bool {
    if (a.range.start.line != b.range.start.line) return a.range.start.line < b.range.start.line;
    return a.range.start.character < b.range.start.character;
}

/// `content` with `edits` made, as an editor makes them: the ranges counted
/// in `encoding` against the text before any edit, and none overlapping.
fn apply(
    arena: Allocator,
    content: []const u8,
    edits: []const TextEdit,
    encoding: text.Encoding,
) ![]const u8 {
    const order = try arena.dupe(TextEdit, edits);
    std.mem.sort(TextEdit, order, {}, startsBefore);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var at: usize = 0;
    for (order) |e| {
        const start = offsetOf(content, e.range.start, encoding);
        const end = offsetOf(content, e.range.end, encoding);
        try testing.expect(start >= at);
        try testing.expect(end >= start);
        try out.appendSlice(arena, content[at..start]);
        try out.appendSlice(arena, e.insert);
        at = end;
    }
    try out.appendSlice(arena, content[at..]);
    return out.toOwnedSlice(arena);
}

/// Where a rename starts: a file, a line counted from 0, and a byte in it.
const Spot = struct {
    path: []const u8,
    line: u32,
    byte: usize,
};

/// A spot on a heading, a reference or citation, a dependency entry, or
/// anywhere.
fn madeUpSpot(smith: *testing.Smith, arena: Allocator, ix: *const nav.Index) !?Spot {
    switch (smith.valueRangeAtMost(u8, 0, 4)) {
        0 => {
            const file = &ix.analysis.specs[smith.index(ix.analysis.specs.len)];
            if (file.sections.len == 0) return null;
            const s = file.sections[smith.index(file.sections.len)];
            const byte = smith.index(file.lines[s.line - 1].len + 1);
            return .{ .path = file.path, .line = s.line - 1, .byte = byte };
        },
        1 => {
            const f = ix.source_files[smith.index(ix.source_files.len)];
            const found = try refs.scanText(arena, f.content);
            if (found.len == 0) return null;
            const r = found[smith.index(found.len)];
            const byte = r.ref.column - 1 + smith.valueRangeAtMost(u8, 0, 40);
            return .{ .path = f.path, .line = r.line - 1, .byte = byte };
        },
        2 => {
            const file = &ix.analysis.specs[smith.index(ix.analysis.specs.len)];
            var entries: std.ArrayList(spec.Dependency) = .empty;
            for (file.sections) |s| {
                if (s.metadata) |m| try entries.appendSlice(arena, m.dependencies);
            }
            if (entries.items.len == 0) return null;
            const d = entries.items[smith.index(entries.items.len)];
            const byte = d.column - 1 + smith.valueRangeAtMost(u8, 0, 40);
            return .{ .path = file.path, .line = d.line - 1, .byte = byte };
        },
        3 => {
            const file = &ix.analysis.specs[smith.index(ix.analysis.specs.len)];
            if (file.citations.len == 0) return null;
            const c = file.citations[smith.index(file.citations.len)];
            const byte = c.ref.column - 1 + smith.valueRangeAtMost(u8, 0, 40);
            return .{ .path = file.path, .line = c.line - 1, .byte = byte };
        },
        else => {
            const path = fuzzing.pick(smith, &(fuzzing.spec_paths ++ [_][]const u8{"src/t.zig"}));
            const line = smith.valueRangeAtMost(u32, 0, 40);
            return .{ .path = path, .line = line, .byte = smith.valueRangeAtMost(u8, 0, 80) };
        },
    }
}

/// The content of the file at `path` in `proj`.
fn contentOf(proj: project.Project, path: []const u8) ?[]const u8 {
    for ([_][]const project.SourceFile{ proj.spec_files, proj.source_files }) |list| {
        for (list) |f| {
            if (std.mem.eql(u8, f.path, path)) return f.content;
        }
    }
    return null;
}

/// Expects each file of `before`, with the edits `we` makes to it, to read
/// as in `after`.
fn expectEdited(
    arena: Allocator,
    ix: *const nav.Index,
    we: WorkspaceEdit,
    after: project.Project,
) !void {
    for ([_][]const project.SourceFile{ ix.spec_files, ix.source_files }) |list| {
        for (list) |f| {
            const uri = try ix.uri(arena, f.path);
            const edits = for (we.files) |fe| {
                if (std.mem.eql(u8, fe.uri, uri)) break fe.edits;
            } else &[_]TextEdit{};
            const got = try apply(arena, f.content, edits, ix.encoding);
            const want = contentOf(after, f.path) orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(want, got);
        }
    }
}

/// A rename anywhere does what `specrail mv` does with the same retitle:
/// both refuse, or the server's edits, made as an editor makes them, leave
/// every file as mv leaves it.
fn renameAsMvWould(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try fuzzed.madeUp(smith, arena);
    const encoding: text.Encoding = if (smith.value(bool)) .utf16 else .utf8;
    const ix = try indexOf(arena, before, encoding);
    const spot = (try madeUpSpot(smith, arena, &ix)) orelse return;
    const target = nav.targetAt(&ix, spot.path, spot.line, spot.byte) orelse return;
    // A seed read back takes false, and with it a title no made-up section has.
    const title = if (smith.boolWeighted(1, 7)) fuzzing.title(smith) else "Renamed";
    const outcome = try rename(&ix, arena, target, title);
    const sr = sectionFor(&ix, target) orelse return testing.expect(outcome == .refused);
    const s = sr.file.sections[sr.index];
    const sign = refs.section_sign;
    const from = try arena.print("{s} {s} {s} {s}", .{ sr.file.path, sign, s.number, s.title });
    const to = try arena.print("{s} {s} {s} {s}", .{ sr.file.path, sign, s.number, title });
    var e = try edit.Editor.fromProject(try fuzzed.context(arena), "mv", before);
    const moved = if (mv.planMove(&e, from, to)) true else |err| switch (err) {
        error.Stopped => false,
        else => |other| return other,
    };
    errdefer {
        const said = switch (outcome) {
            .refused => |why| why,
            .edit => "edits",
        };
        std.debug.print("rename at {s}:{d}:{d} to '{s}': {s}; mv '{s}' '{s}': {}\n", .{
            spot.path, spot.line, spot.byte, title, said, from, to, moved,
        });
        fuzzed.show(before, before);
    }
    switch (outcome) {
        .refused => try testing.expect(!moved),
        .edit => |we| {
            try testing.expect(moved);
            try expectEdited(arena, &ix, we, try fuzzed.applied(arena, &e));
        },
    }
}

const linking_a: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
    \\# § 1 One
    \\
    \\It MUST hold, as [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) and [specs/b.spec.md](b.spec.md) say.
    \\
};
const linking_b: project.SourceFile = .{ .path = "specs/b.spec.md", .content =
    \\# § 1 Bee
    \\
    \\It MUST buzz.
    \\
};

/// The new text of the edits to the file at `uri_end` in `outcome`.
fn editedText(outcome: Outcome, uri_end: []const u8) ![]const u8 {
    for (outcome.edit.files) |f| {
        if (!std.mem.endsWith(u8, f.uri, uri_end)) continue;
        return f.edits[0].insert;
    }
    return error.TestUnexpectedResult;
}

// specrail: verifies specs/format/links.spec.md § 6.5.5 Language server
test "the language server's rename and file rename rewrite links, as mv would" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{ linking_a, linking_b }), .utf8);
    const heading = nav.targetAt(&ix, "specs/b.spec.md", 0, 0).?;
    const renamed = try rename(&ix, arena, heading, "Hive");
    const hive = "[specs/b.spec.md § 1 Hive](b.spec.md#-1-hive)";
    try sandbox.expectContains(try editedText(renamed, "/specs/a.spec.md"), hive);
    const away: Move = .{ .old = "specs/b.spec.md", .new = "specs/x/c.spec.md" };
    const moved = try moveFiles(&ix, arena, &.{away});
    const a = try editedText(moved, "/specs/a.spec.md");
    try sandbox.expectContains(a, "[specs/x/c.spec.md § 1 Bee](x/c.spec.md#-1-bee)");
    try sandbox.expectContains(a, "[specs/x/c.spec.md](x/c.spec.md)");
}

// specrail: see specs/lsp.spec.md § 1.7.1 Every request
test "a spec file renamed onto another is answered, each file's links its own" {
    // Found by fuzzing: both files were then at one path, so the lines of
    // one were rewritten by the places of the other's links.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const short: project.SourceFile = .{ .path = "specs/a.spec.md", .content = "# § 1 One\n" };
    const long: project.SourceFile = .{ .path = "specs/b.spec.md", .content =
        \\# § 1 Bee
        \\
        \\It MUST buzz.
        \\
        \\# § 2 Hum
        \\
        \\It MUST hum, as [§ 1 Bee](#-1-bee) and [specs/b.spec.md](b.spec.md) say.
        \\
    };
    const ix = try indexOf(arena, specsOnly(&.{ short, long }), .utf8);
    const onto_short: Move = .{ .old = long.path, .new = short.path };
    const moved = try editedText(try moveFiles(&ix, arena, &.{onto_short}), "/specs/b.spec.md");
    try sandbox.expectContains(moved, "as [§ 1 Bee](#-1-bee) and [specs/a.spec.md](a.spec.md) say");
    // The short file names nothing, so it has nothing to rewrite.
    const onto_long: Move = .{ .old = short.path, .new = long.path };
    const other = try moveFiles(&ix, arena, &.{onto_long});
    try testing.expectEqual(@as(usize, 0), other.edit.files.len);
}

/// The spec file at `path` once the editor has made the edits of `outcome`.
fn afterEdits(
    arena: Allocator,
    ix: *const nav.Index,
    outcome: Outcome,
    path: []const u8,
) ![]const u8 {
    const uri = try ix.uri(arena, path);
    const edits = for (outcome.edit.files) |f| {
        if (std.mem.eql(u8, f.uri, uri)) break f.edits;
    } else &[_]TextEdit{};
    return apply(arena, ix.contents.get(path).?, edits, ix.encoding);
}

// specrail: verifies specs/format/links.spec.md § 6.5.5 Language server
test "a rename leaves the section links that name the section as specrail mv leaves them" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const a = "# § 1 One\n\nIt MUST hold, as [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) and " ++
        "[specs/b.spec.md](b.spec.md) say.\n";
    const b = "# § 1 Bee\n\nIt MUST buzz.\n\n# § 2 Wasp\n\nIt MUST sting, as [§ 1 Bee](#-1-bee).\n";
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", a);
    try s.write("specs/b.spec.md", b);
    const ix = try indexOf(arena, specsOnly(&.{
        .{ .path = "specs/a.spec.md", .content = a },
        .{ .path = "specs/b.spec.md", .content = b },
    }), .utf8);
    // The heading `# § 1 Bee`.
    const heading = nav.targetAt(&ix, "specs/b.spec.md", 0, 2).?;
    const renamed = try rename(&ix, arena, heading, "Hive");
    const a_after = "# § 1 One\n\nIt MUST hold, as [specs/b.spec.md § 1 Hive](b.spec.md#-1-hive)" ++
        " and [specs/b.spec.md](b.spec.md) say.\n";
    const b_after = "# § 1 Hive\n\nIt MUST buzz.\n\n# § 2 Wasp\n\nIt MUST sting, as " ++
        "[§ 1 Hive](#-1-hive).\n";
    try testing.expectEqualStrings(a_after, try afterEdits(arena, &ix, renamed, "specs/a.spec.md"));
    try testing.expectEqualStrings(b_after, try afterEdits(arena, &ix, renamed, "specs/b.spec.md"));
    const by_mv: []const []const u8 = &.{
        "mv",
        "specs/b.spec.md § 1 Bee",
        "specs/b.spec.md § 1 Hive",
    };
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(by_mv)).code);
    try testing.expectEqualStrings(a_after, try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(b_after, try s.read("specs/b.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.5.5 Language server
test "the renumber action leaves section links and file links as specrail fmt leaves them" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const a = "# § 1 One\n\nIt MUST hold, as [specs/b.spec.md § 3 Wasp](b.spec.md#-3-wasp) says.\n";
    // § 2 is gone, and the file link has no target yet.
    const b = "# § 1 Bee\n\nIt MUST buzz, unlike [§ 3 Wasp](#-3-wasp) in [specs/b.spec.md].\n\n" ++
        "# § 3 Wasp\n\nIt MUST sting.\n";
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", a);
    try s.write("specs/b.spec.md", b);
    const ix = try indexOf(arena, specsOnly(&.{
        .{ .path = "specs/a.spec.md", .content = a },
        .{ .path = "specs/b.spec.md", .content = b },
    }), .utf8);
    const renumbered: Outcome = .{ .edit = (try renumber(&ix, arena, "specs/b.spec.md")).? };
    const a_after = "# § 1 One\n\nIt MUST hold, as [specs/b.spec.md § 2 Wasp](b.spec.md#-2-wasp)" ++
        " says.\n";
    const b_after = "# § 1 Bee\n\nIt MUST buzz, unlike [§ 2 Wasp](#-2-wasp) in " ++
        "[specs/b.spec.md](b.spec.md).\n\n# § 2 Wasp\n\nIt MUST sting.\n";
    const a_edited = try afterEdits(arena, &ix, renumbered, "specs/a.spec.md");
    try testing.expectEqualStrings(a_after, a_edited);
    const b_edited = try afterEdits(arena, &ix, renumbered, "specs/b.spec.md");
    try testing.expectEqualStrings(b_after, b_edited);
    const by_fmt = try s.runAtRoot(&.{ "fmt", "specs/b.spec.md" });
    try testing.expectEqual(@as(u8, 0), by_fmt.code);
    try testing.expectEqualStrings(a_after, try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(b_after, try s.read("specs/b.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.5.5 Language server
test "a file rename leaves section links and file links as specrail mv leaves them" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const a = "# § 1 One\n\nIt MUST hold, as [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) and " ++
        "[specs/b.spec.md](b.spec.md) say.\n";
    // The links of the file that moves keep what they name, but from elsewhere.
    const b = "# § 1 Bee\n\nIt MUST buzz, as [specs/a.spec.md § 1 One](a.spec.md#-1-one) and " ++
        "[specs/a.spec.md](a.spec.md) say.\n";
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", a);
    try s.write("specs/b.spec.md", b);
    const ix = try indexOf(arena, specsOnly(&.{
        .{ .path = "specs/a.spec.md", .content = a },
        .{ .path = "specs/b.spec.md", .content = b },
    }), .utf8);
    const away: Move = .{ .old = "specs/b.spec.md", .new = "specs/x/c.spec.md" };
    const moved = try moveFiles(&ix, arena, &.{away});
    const a_after = "# § 1 One\n\nIt MUST hold, as " ++
        "[specs/x/c.spec.md § 1 Bee](x/c.spec.md#-1-bee) and " ++
        "[specs/x/c.spec.md](x/c.spec.md) say.\n";
    const b_after = "# § 1 Bee\n\nIt MUST buzz, as " ++
        "[specs/a.spec.md § 1 One](../a.spec.md#-1-one) and [specs/a.spec.md](../a.spec.md) say.\n";
    try testing.expectEqualStrings(a_after, try afterEdits(arena, &ix, moved, "specs/a.spec.md"));
    try testing.expectEqualStrings(b_after, try afterEdits(arena, &ix, moved, "specs/b.spec.md"));
    const by_mv = try s.runAtRoot(&.{ "mv", "specs/b.spec.md", "specs/x/c.spec.md" });
    try testing.expectEqual(@as(u8, 0), by_mv.code);
    try testing.expectEqualStrings(a_after, try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(b_after, try s.read("specs/x/c.spec.md"));
}

/// The byte where `needle` starts on line `index`, counted from 0, of `content`.
fn byteOf(content: []const u8, index: u32, needle: []const u8) usize {
    return std.mem.find(u8, text.lineAt(content, index), needle).?;
}

// specrail: verifies specs/format/links.spec.md § 7.7 Go to definition on section links
test "go to definition on a section link leads to the heading it names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{ linking_a, linking_b }), .utf8);
    const at = byteOf(linking_a.content, 2, "§ 1 Bee");
    const target = nav.targetAt(&ix, "specs/a.spec.md", 2, at).?;
    const found = (try nav.definition(&ix, arena, target)).?;
    try testing.expect(std.mem.endsWith(u8, found.uri, "/specs/b.spec.md"));
    try testing.expectEqual(@as(u32, 0), found.range.start.line);
}

// specrail: verifies specs/format/links.spec.md § 7.8 Go to definition on file links
test "go to definition on a file link leads to the start of the file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{ linking_a, linking_b }), .utf8);
    const at = byteOf(linking_a.content, 2, "[specs/b.spec.md](");
    const target = nav.targetAt(&ix, "specs/a.spec.md", 2, at + 3).?;
    try testing.expectEqualStrings("specs/b.spec.md", target.file);
    const found = (try nav.definition(&ix, arena, target)).?;
    try testing.expect(std.mem.endsWith(u8, found.uri, "/specs/b.spec.md"));
    try testing.expectEqual(@as(u32, 0), found.range.start.line);
    try testing.expectEqual(@as(u32, 0), found.range.start.character);
}

// specrail: verifies specs/format/links.spec.md § 7.9 Find references
test "find references on a heading finds the section links that name it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{ linking_a, linking_b }), .utf8);
    const heading = nav.targetAt(&ix, "specs/b.spec.md", 0, 0).?;
    const found = try nav.references(&ix, arena, heading, false);
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expect(std.mem.endsWith(u8, found[0].uri, "/specs/a.spec.md"));
    try testing.expectEqual(@as(u32, 2), found[0].range.start.line);
    const at: u32 = @intCast(byteOf(linking_a.content, 2, "[specs/b.spec.md §"));
    try testing.expectEqual(at, found[0].range.start.character);
}

// specrail: verifies specs/format/links.spec.md § 7.9 Find references
test "find references on a heading finds every section link to the section and its subtree" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{
        .{ .path = "specs/a.spec.md", .content =
        \\Context of [specs/b.spec.md § 1.1 Wing](b.spec.md#-11-wing).
        \\
        \\---
        \\
        \\# § 1 One
        \\
        \\It MUST hold, as [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) and
        \\[specs/b.spec.md § 2 Wasp](b.spec.md#-2-wasp) say, and [§ 1 One](#-1-one).
        \\
        },
        .{ .path = "specs/b.spec.md", .content =
        \\# § 1 Bee
        \\
        \\## § 1.1 Wing
        \\
        \\It MUST beat, unlike [§ 2 Wasp](#-2-wasp).
        \\
        \\# § 2 Wasp
        \\
        \\It MUST sting, unlike [§ 1 Bee](#-1-bee) and [§ 1.1 Wing](#-11-wing), in
        \\[specs/b.spec.md](b.spec.md).
        \\
        },
    }), .utf8);
    // The headings of specs/b.spec.md, by their lines counted from 0.
    const Case = struct { heading: u32, links: []const u8 };
    const cases = [_]Case{
        .{ .heading = 0, .links =
        \\specs/a.spec.md line 1: [specs/b.spec.md § 1.1 Wing]
        \\specs/a.spec.md line 7: [specs/b.spec.md § 1 Bee]
        \\specs/b.spec.md line 9: [§ 1 Bee]
        \\specs/b.spec.md line 9: [§ 1.1 Wing]
        \\
        },
        .{ .heading = 2, .links =
        \\specs/a.spec.md line 1: [specs/b.spec.md § 1.1 Wing]
        \\specs/b.spec.md line 9: [§ 1.1 Wing]
        \\
        },
        .{ .heading = 6, .links =
        \\specs/a.spec.md line 8: [specs/b.spec.md § 2 Wasp]
        \\specs/b.spec.md line 5: [§ 2 Wasp]
        \\
        },
    };
    for (cases) |case| {
        const heading = nav.targetAt(&ix, "specs/b.spec.md", case.heading, 0).?;
        var found: std.ArrayList(u8) = .empty;
        for (try nav.references(&ix, arena, heading, false)) |location| {
            const path = location.uri[std.mem.find(u8, location.uri, "specs/").?..];
            const start = location.range.start;
            const line = text.lineAt(ix.contents.get(path).?, start.line)[start.character..];
            const link = line[0 .. std.mem.findScalar(u8, line, ']').? + 1];
            try found.print(arena, "{s} line {d}: {s}\n", .{ path, start.line + 1, link });
        }
        try testing.expectEqualStrings(case.links, found.items);
    }
}

// specrail: verifies specs/format/links.spec.md § 7.10 Hover
test "hovering over a section link shows the section it names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{ linking_a, linking_b }), .utf8);
    const at = byteOf(linking_a.content, 2, "§ 1 Bee");
    const target = nav.targetAt(&ix, "specs/a.spec.md", 2, at).?;
    const shown = (try nav.hover(&ix, arena, target)).?;
    try testing.expectEqualStrings("# § 1 Bee\n\nIt MUST buzz.", shown);
}

/// Two spec files whose reasons hold links, the first after an escape.
const reasoning_a: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
    \\# § 1 One
    \\```toml
    \\unjudged = "\"§\" is [specs/b.spec.md § 1 Bee], in [specs/b.spec.md]"
    \\```
    \\
    \\It MUST hold.
    \\
};
const reasoning_b: project.SourceFile = .{ .path = "specs/b.spec.md", .content =
    \\# § 7 New
    \\
    \\It MUST be new.
    \\
    \\# § 1 Bee
    \\
    \\It MUST buzz.
    \\
};

// specrail: verifies specs/format/links.spec.md § 9.8.5 Language server
test "the language server's edits rewrite the links in reasons, as mv and fmt would" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{ reasoning_a, reasoning_b }), .utf8);
    const heading = nav.targetAt(&ix, "specs/b.spec.md", 4, 0).?;
    const renamed = try editedText(try rename(&ix, arena, heading, "Hive"), "/specs/a.spec.md");
    try sandbox.expectContains(renamed, "is [specs/b.spec.md § 1 Hive], in [specs/b.spec.md]\"");
    const numbered = (try renumber(&ix, arena, "specs/b.spec.md")).?;
    const counted = try editedText(.{ .edit = numbered }, "/specs/a.spec.md");
    try sandbox.expectContains(counted, "is [specs/b.spec.md § 2 Bee], in [specs/b.spec.md]\"");
    const away: Move = .{ .old = "specs/b.spec.md", .new = "specs/x/c.spec.md" };
    const moved = try editedText(try moveFiles(&ix, arena, &.{away}), "/specs/a.spec.md");
    try sandbox.expectContains(moved, "is [specs/x/c.spec.md § 1 Bee], in [specs/x/c.spec.md]\"");
}

// specrail: verifies specs/format/links.spec.md § 9.11 Navigating from reasons
test "go to definition and hover on a link in a reason follow it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{ reasoning_a, reasoning_b }), .utf8);
    const a = "specs/a.spec.md";
    const start = byteOf(reasoning_a.content, 2, "[specs/b.spec.md §");
    const last = byteOf(reasoning_a.content, 2, "], in");
    // From its first byte to its last, and not around it.
    for ([_]usize{ start, last }) |at| {
        const bee = nav.targetAt(&ix, a, 2, at).?;
        const found = (try nav.definition(&ix, arena, bee)).?;
        try testing.expect(std.mem.endsWith(u8, found.uri, "/specs/b.spec.md"));
        try testing.expectEqual(@as(u32, 4), found.range.start.line);
        const shown = (try nav.hover(&ix, arena, bee)).?;
        try testing.expectEqualStrings("# § 1 Bee\n\nIt MUST buzz.", shown);
    }
    for ([_]usize{ start - 1, last + 1 }) |at| {
        try testing.expect(nav.targetAt(&ix, a, 2, at) == null);
    }
    // A file link leads to the start of the file, and shows nothing.
    const file = nav.targetAt(&ix, a, 2, byteOf(reasoning_a.content, 2, "[specs/b.spec.md]")).?;
    const top = (try nav.definition(&ix, arena, file)).?;
    try testing.expect(std.mem.endsWith(u8, top.uri, "/specs/b.spec.md"));
    try testing.expectEqual(@as(u32, 0), top.range.start.line);
    try testing.expect((try nav.hover(&ix, arena, file)) == null);
}

// specrail: verifies specs/format/links.spec.md § 9.11 Navigating from reasons
test "a link in a reason has the same definition and hover as the same link in prose" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each link is in the reason on line 2, counted from 0, and the prose on
    // line 5: to a section here, one elsewhere with metadata, and a file.
    const a: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
        \\# § 1 One
        \\```toml
        \\unjudged = "as [§ 2 Two], [specs/b.spec.md § 1 Bee] and [specs/b.spec.md] say"
        \\```
        \\
        \\It MUST hold, as [§ 2 Two], [specs/b.spec.md § 1 Bee] and [specs/b.spec.md] say.
        \\
        \\# § 2 Two
        \\
        \\It MUST be two.
        \\
    };
    const b: project.SourceFile = .{ .path = "specs/b.spec.md", .content =
        \\Of bees.
        \\
        \\---
        \\
        \\# § 1 Bee
        \\```toml
        \\status = "planned"
        \\```
        \\It MUST buzz.
        \\
    };
    const ix = try indexOf(arena, specsOnly(&.{ a, b }), .utf8);
    const Answer = struct { link: []const u8, uri: []const u8, line: u32, hover: ?[]const u8 };
    const answers = [_]Answer{
        .{
            .link = "[§ 2 Two]",
            .uri = "/specs/a.spec.md",
            .line = 7,
            .hover = "# § 2 Two\n\nIt MUST be two.",
        },
        .{
            .link = "[specs/b.spec.md § 1 Bee]",
            .uri = "/specs/b.spec.md",
            .line = 4,
            .hover = "# § 1 Bee\n```toml\nstatus = \"planned\"\n```\nIt MUST buzz.",
        },
        .{ .link = "[specs/b.spec.md]", .uri = "/specs/b.spec.md", .line = 0, .hover = null },
    };
    for (answers) |want| {
        errdefer std.debug.print("link: {s}\n", .{want.link});
        for ([_]u32{ 2, 5 }) |line| {
            const at = byteOf(a.content, line, want.link);
            const target = nav.targetAt(&ix, a.path, line, at).?;
            const found = (try nav.definition(&ix, arena, target)).?;
            try testing.expect(std.mem.endsWith(u8, found.uri, want.uri));
            try testing.expectEqual(want.line, found.range.start.line);
            try testing.expectEqualDeep(want.hover, try nav.hover(&ix, arena, target));
        }
    }
}

// specrail: verifies specs/format/links.spec.md § 9.12 Finding reasons
test "find references on a heading finds the links in reasons that name it or what is in it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nest: project.SourceFile = .{ .path = "specs/b.spec.md", .content =
        \\# § 1 Nest
        \\
        \\## § 1.1 Bee
        \\
        \\It MUST buzz.
        \\
    };
    const a: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
        \\# § 1 One
        \\```toml
        \\unjudged = "\"as\" [specs/b.spec.md § 1.1 Bee] and [§ 1 One] say"
        \\```
        \\
        \\It MUST hold.
        \\
    };
    const ix = try indexOf(arena, specsOnly(&.{ a, nest }), .utf8);
    for ([_]u32{ 0, 2 }) |line| {
        const heading = nav.targetAt(&ix, "specs/b.spec.md", line, 0).?;
        const found = try nav.references(&ix, arena, heading, false);
        try testing.expectEqual(@as(usize, 1), found.len);
        try testing.expect(std.mem.endsWith(u8, found[0].uri, "/specs/a.spec.md"));
        try testing.expectEqual(@as(u32, 2), found[0].range.start.line);
        const at: u32 = @intCast(byteOf(a.content, 2, "[specs/b.spec.md"));
        try testing.expectEqual(at, found[0].range.start.character);
    }
}

// specrail: verifies specs/format/links.spec.md § 9.12 Finding reasons
test "find references on a heading finds every link to it and its subtree in every kind of reason" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
        \\# § 1 One
        \\```toml
        \\excluded_android = "[specs/b.spec.md § 1 Nest] and [specs/b.spec.md § 1.1 Bee]"
        \\unjudged_ios = "[specs/b.spec.md § 2 Ant], then [specs/b.spec.md § 1 Nest]"
        \\```
        \\It MUST hold.
        \\
    };
    const b: project.SourceFile = .{ .path = "specs/b.spec.md", .content =
        \\# § 1 Nest
        \\
        \\## § 1.1 Bee
        \\
        \\It MUST buzz.
        \\
        \\# § 2 Ant
        \\```toml
        \\unjudged = "[§ 1.1 Bee], not [specs/b.spec.md]"
        \\```
        \\It MUST dig.
        \\
    };
    const ix = try indexOf(arena, specsOnly(&.{ a, b }), .utf8);
    // Each place is a file, a line counted from 0, and the byte of the `[`.
    const nest = "a:2:20 a:2:52 a:3:49 b:8:12";
    const bee = "a:2:52 b:8:12";
    const ant = "a:3:16";
    const Found = struct { line: u32, found: []const u8 };
    for ([_]Found{
        .{ .line = 0, .found = nest },
        .{ .line = 2, .found = bee },
        .{ .line = 6, .found = ant },
    }) |h| {
        const heading = nav.targetAt(&ix, b.path, h.line, 0).?;
        var places: std.ArrayList([]const u8) = .empty;
        for (try nav.references(&ix, arena, heading, false)) |r| {
            const file = if (std.mem.endsWith(u8, r.uri, "/specs/a.spec.md")) "a" else "b";
            const start = r.range.start;
            const place = try arena.print("{s}:{d}:{d}", .{ file, start.line, start.character });
            try places.append(arena, place);
        }
        try testing.expectEqualStrings(h.found, try std.mem.join(arena, " ", places.items));
    }
}

// specrail: verifies specs/format/links.spec.md § 7.10 Hover
test "hovering over a section link shows the heading, the metadata block and the own prose" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = "# § 1 One\n\nIt MUST hold, as [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) says.\n";
    const bee = "# § 1 Bee\n```toml\nx-owner = \"hive\"\n```\n\nOf bees.\n\nAnd their hives.";
    const wing = "## § 1.1 Wing\n```toml\nstatus = \"planned\"\n```\nIt MUST beat, as [§ 1 Bee].";
    const ix = try indexOf(arena, specsOnly(&.{
        .{ .path = "specs/a.spec.md", .content = a },
        .{ .path = "specs/b.spec.md", .content = bee ++ "\n\n" ++ wing ++ "\n" },
    }), .utf8);
    // Anywhere on the link, from its `[` to the `)` of its target, shows
    // § 1 Bee, without the section below it.
    const line = text.lineAt(a, 2);
    const start = std.mem.findScalar(u8, line, '[').?;
    const end = std.mem.findScalar(u8, line, ')').?;
    for (start..end + 1) |at| {
        const over = nav.targetAt(&ix, "specs/a.spec.md", 2, at).?;
        try testing.expectEqualStrings(bee, (try nav.hover(&ix, arena, over)).?);
    }
    // The link in § 1.1 names a section of its own file.
    const in_wing = std.mem.find(u8, text.lineAt(ix.contents.get("specs/b.spec.md").?, 13), "§").?;
    const over = nav.targetAt(&ix, "specs/b.spec.md", 13, in_wing).?;
    try testing.expectEqualStrings(bee, (try nav.hover(&ix, arena, over)).?);
}

// specrail: verifies specs/lsp.spec.md § 3.2 Rename
test "a rename to the title a section has already changes nothing" {
    // Found by fuzzing: the heading was rewritten anyway, its % as §.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a: project.SourceFile = .{
        .path = "specs/a.spec.md",
        .content = "# % 1 One\n\nIt MUST work.\n",
    };
    const t: project.SourceFile = .{
        .path = "src/t.zig",
        .content = "// specrail: verifies specs/a.spec.md % 1 One\n",
    };
    const proj: project.Project = .{
        .root = "/nonexistent/specrail-test",
        .config = .{ .spec_root = "specs" },
        .spec_files = &.{a},
        .source_files = &.{t},
    };
    const ix = try indexOf(arena, proj, .utf16);
    const target = nav.targetAt(&ix, "specs/a.spec.md", 0, 3).?;
    const same = try rename(&ix, arena, target, "One");
    try testing.expectEqual(@as(usize, 0), same.edit.files.len);
    const other = try rename(&ix, arena, target, "First");
    try testing.expectEqual(@as(usize, 2), other.edit.files.len);
}

/// A project of the spec files `specs` and no source files.
fn specsOnly(specs: []const project.SourceFile) project.Project {
    return .{
        .root = "/nonexistent/specrail-test",
        .config = .{ .spec_root = "specs" },
        .spec_files = specs,
        .source_files = &.{},
    };
}

// specrail: verifies specs/lsp.spec.md § 3.2 Rename
test "a rename refuses what mv refuses: an open block, an entry it cannot rewrite, a duplicate" {
    // Found by fuzzing: mv refused both, and the rename went ahead.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const open: project.SourceFile = .{
        .path = "specs/a.spec.md",
        .content = "# § 1 One\n\nIt MUST work.\n\n```zig\nconst a = 1;\n",
    };
    const in_open = try indexOf(arena, specsOnly(&.{open}), .utf8);
    const at_one = nav.targetAt(&in_open, "specs/a.spec.md", 0, 2).?;
    try testing.expect((try rename(&in_open, arena, at_one, "First")) == .refused);
    const fine: project.SourceFile = .{
        .path = "specs/a.spec.md",
        .content = "# § 1 One\n\nIt MUST work.\n",
    };
    const stale: project.SourceFile = .{
        .path = "specs/b.spec.md",
        .content = "# § 1 Waits\n```toml\ndependencies = [\"specs/a.spec.md § 1 One\"]\n",
    };
    const in_stale = try indexOf(arena, specsOnly(&.{ fine, stale }), .utf8);
    const at_fine = nav.targetAt(&in_stale, "specs/a.spec.md", 0, 2).?;
    try testing.expect((try rename(&in_stale, arena, at_fine, "First")) == .refused);
    const twice: project.SourceFile = .{
        .path = "specs/a.spec.md",
        .content = "# § 1 Two\n\nIt MUST work.\n\n# § 1 One\n\nIt MUST work.\n",
    };
    const in_twice = try indexOf(arena, specsOnly(&.{twice}), .utf8);
    const at_two = nav.targetAt(&in_twice, "specs/a.spec.md", 0, 2).?;
    try testing.expect((try rename(&in_twice, arena, at_two, "One")) == .refused);
}

/// A spec file whose § 2.1 Existing destination was deleted by hand, and
/// whose § 1.1 shares its title.
const hand_deleted: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
    \\# § 1 Files
    \\## § 1.1 Existing destination
    \\
    \\It MUST refuse.
    \\
    \\# § 2 Sections
    \\## § 2.2 Valid destination
    \\
    \\It MUST check.
    \\
};

// specrail: verifies specs/lsp.spec.md § 2.1 Reference to section
test "go to definition on a stale form leads to a section of its title only under the same parent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{hand_deleted}), .utf8);
    // § 2.1 Existing destination is gone, and § 1.1 of its title is under
    // another parent, so it leads nowhere.
    const form: refs.Form = .{
        .path = "specs/a.spec.md",
        .sign = "§",
        .number = "2.1",
        .title = "Existing destination",
        .alt_sign = false,
    };
    const elsewhere: nav.Target = .{ .named = form };
    try testing.expect((try nav.definition(&ix, arena, elsewhere)) == null);
    // § 2.7 Valid destination has drifted to § 2.2, under the same parent.
    var drifted_form = form;
    drifted_form.number = "2.7";
    drifted_form.title = "Valid destination";
    const drifted: nav.Target = .{ .named = drifted_form };
    const found = (try nav.definition(&ix, arena, drifted)).?;
    try testing.expect(std.mem.endsWith(u8, found.uri, "/specs/a.spec.md"));
    try testing.expectEqual(@as(u32, 6), found.range.start.line);
}

// specrail: verifies specs/lsp.spec.md § 2.3 Hover
test "hover on a stale form shows a section of its title only under the same parent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ix = try indexOf(arena, specsOnly(&.{hand_deleted}), .utf8);
    // § 2.1 Existing destination is gone, and § 1.1 of its title is under
    // another parent, so nothing is shown.
    const form: refs.Form = .{
        .path = "specs/a.spec.md",
        .sign = "§",
        .number = "2.1",
        .title = "Existing destination",
        .alt_sign = false,
    };
    const elsewhere: nav.Target = .{ .named = form };
    try testing.expect((try nav.hover(&ix, arena, elsewhere)) == null);
    // § 2.7 Valid destination has drifted to § 2.2, under the same parent.
    var drifted_form = form;
    drifted_form.number = "2.7";
    drifted_form.title = "Valid destination";
    const drifted: nav.Target = .{ .named = drifted_form };
    const shown = (try nav.hover(&ix, arena, drifted)).?;
    try testing.expectEqualStrings("## § 2.2 Valid destination\n\nIt MUST check.", shown);
}

// specrail: see specs/lsp.spec.md § 1.4 Position encoding
// specrail: see specs/lsp.spec.md § 3.2 Rename
test "fuzz: a rename anywhere does what mv does" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, renameAsMvWould, .{ .corpus = corpus });
}

/// The section numbers of `content`, the spec file at `path`, in order.
fn numbersOf(arena: Allocator, path: []const u8, content: []const u8) ![]const []const u8 {
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try spec.parse(arena, path, content, .default, &found);
    const out = try arena.alloc([]const u8, file.sections.len);
    for (file.sections, out) |s, *n| n.* = s.number;
    return out;
}

/// `specs` with extra spaces in headings and around `=`, which fmt takes out.
fn loosened(arena: Allocator, specs: []const project.SourceFile) ![]const project.SourceFile {
    const out = try arena.alloc(project.SourceFile, specs.len);
    for (specs, out) |f, *g| {
        const headings = try std.mem.replaceOwned(u8, arena, f.content, "§ ", "§  ");
        const keys = try std.mem.replaceOwned(u8, arena, headings, " = ", "=");
        g.* = .{ .path = f.path, .content = keys };
    }
    return out;
}

/// Formatting a spec file makes, as an editor makes them, the edits fmt
/// would make to it except renumbering, and changes nothing the second time.
fn formatAsFmtWould(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var before = try fuzzed.madeUp(smith, arena);
    // Half the time, and always for a seed read back, the files are made
    // loose first, so that even tidy ones have something to format.
    if (!smith.value(bool)) before.spec_files = try loosened(arena, before.spec_files);
    const encoding: text.Encoding = if (smith.value(bool)) .utf16 else .utf8;
    const ix = try indexOf(arena, before, encoding);
    const path = fuzzing.pick(smith, &fuzzing.spec_paths);
    const file = ix.analysis.file(path).?;
    const content = ix.contents.get(path).?;
    const edits = switch (try format(&ix, arena, path)) {
        .edits => |x| x,
        .refused => return testing.expect(file.broken or file.duplicate),
    };
    const formatted = try apply(arena, content, edits, encoding);
    errdefer std.debug.print("--- {s}\n{s}\n--- formatted\n{s}\n", .{ path, content, formatted });
    const by_fmt = (try formattedText(&ix, arena, file, content)).?;
    try testing.expectEqualStrings(by_fmt, formatted);
    const numbers = try numbersOf(arena, path, formatted);
    try testing.expectEqual(file.sections.len, numbers.len);
    for (file.sections, numbers) |s, n| try testing.expectEqualStrings(s.number, n);
    if (!try fmt.outOfOrder(arena, file)) {
        const planned = try fmt.plan(
            arena,
            before.spec_files,
            before.source_files,
            &.{path},
            .{ .declared = ix.analysis.platforms, .flavor = ix.analysis.markdown_flavor },
        );
        const want = for (planned.changes) |c| {
            if (std.mem.eql(u8, c.path, path)) break c.after;
        } else content;
        try testing.expectEqualStrings(want, formatted);
    }
    const again_specs = try arena.dupe(project.SourceFile, before.spec_files);
    for (again_specs) |*f| {
        if (std.mem.eql(u8, f.path, path)) f.content = formatted;
    }
    var again = before;
    again.spec_files = again_specs;
    const again_ix = try indexOf(arena, again, encoding);
    switch (try format(&again_ix, arena, path)) {
        .edits => |x| try testing.expectEqual(@as(usize, 0), x.len),
        .refused => return error.TestUnexpectedResult,
    }
}

// specrail: see specs/lsp.spec.md § 1.4 Position encoding
// specrail: see specs/lsp.spec.md § 3.3 Formatting
test "fuzz: formatting makes fmt's edits, once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, formatAsFmtWould, .{ .corpus = corpus });
}
