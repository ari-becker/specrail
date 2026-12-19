//! `specrail rm`: removes a section with its subtree, or a spec file or a
//! directory of specs, once nothing outside what it removes names a section
//! in it, and renumbers what is left, rewriting what names a section whose
//! number changed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const claims = @import("../claims/claims.zig");
const cli = @import("../cli.zig");
const diag = @import("../diag.zig");
const edit = @import("edit.zig");
const files = @import("../files.zig");
const judge_command = @import("../judge/judge.zig");
const links = @import("../spec/links.zig");
const refs = @import("../spec/refs.zig");
const spec = @import("../spec/spec.zig");
const verdicts = @import("../judge/verdicts.zig");

const Editor = edit.Editor;
const Error = edit.Error;

/// Help text for `specrail rm --help`.
pub const usage =
    \\Usage: specrail rm <section>
    \\       specrail rm -r <section or path>
    \\
    \\Remove a section, or with -r a section and every section below it, a spec
    \\file or a directory of specs. Then renumber what is left, and rewrite every
    \\reference, citation and dependency entry that names a renumbered section.
    \\Sections are given in reference form, quoted as one argument:
    \\
    \\  specrail rm 'specs/a.spec.md § 1.2 Title'
    \\  specrail rm -r 'specs/a.spec.md § 2 Parent'
    \\  specrail rm -r specs/auth/legacy.spec.md
    \\
    \\rm removes nothing that is still named. While a reference, a citation or a
    \\dependency entry outside what it would remove names a section in it, rm
    \\lists them and changes nothing: change or remove them first. It also
    \\refuses a section that someone holds an assignment on, and the only
    \\section under a parent, which would leave the parent a leaf.
    \\
    \\A spec file goes with the directory it is the parent file of, and a
    \\directory with its parent file. rm refuses a directory that holds files
    \\other than spec files, and deletes each directory it leaves empty. It
    \\prints each file it wrote or deleted.
    \\
    \\Options:
    \\  -r, --recursive   Remove a section with those below it, or a spec file or directory
    \\  --help            Show this help
    \\
;

const spec_suffix = ".spec.md";

/// What `specrail rm` was asked to do.
const Request = struct {
    target: []const u8,
    recursive: bool = false,
};

/// Reads the arguments; null once a usage error has been reported.
fn parse(ctx: *cli.Ctx, args: []const []const u8) cli.Error!?Request {
    var target: ?[]const u8 = null;
    var recursive = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "-r") or std.mem.eql(u8, a, "--recursive")) {
            recursive = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            _ = try cli.usageError(ctx, "rm", "unknown option '{s}'", .{a});
            return null;
        } else if (target != null) {
            _ = try cli.usageError(ctx, "rm", "rm takes one section or path", .{});
            return null;
        } else target = a;
    }
    const t = target orelse {
        _ = try cli.usageError(ctx, "rm", "rm takes the section or path to remove", .{});
        return null;
    };
    return .{ .target = t, .recursive = recursive };
}

/// What rm removes from one spec file: its sections from `start` up to
/// `end`, and, when `whole`, the file itself.
const Part = struct {
    file: usize,
    start: usize,
    end: usize,
    whole: bool = false,
};

/// Whether rm removes the section at `at`.
fn removes(parts: []const Part, at: edit.Place) bool {
    for (parts) |p| {
        if (p.file == at.file and at.index >= p.start and at.index < p.end) return true;
    }
    return false;
}

/// Whether the 1-based `line` of the spec file at `file` goes with what rm
/// removes: it is in a removed section's heading, metadata or prose.
fn takes(e: *const Editor, parts: []const Part, file: usize, line: u32) bool {
    const spec_file = &e.specs[file];
    const sections = spec_file.sections;
    for (parts) |p| {
        if (p.file != file) continue;
        if (p.whole) return true;
        const first = sections[p.start].line - 1;
        const after = if (p.end < sections.len) sections[p.end].line - 1 else spec_file.lines.len;
        if (line - 1 >= first and line - 1 < after) return true;
    }
    return false;
}

/// Plans what a request asks.
fn plan(e: *Editor, r: Request) Error!void {
    const text = std.mem.trim(u8, r.target, " \t");
    if (edit.isSection(text)) return removeSection(e, try e.section(text), r.recursive);
    const path = try e.specPath(text);
    if (!r.recursive) {
        const msg = "{s} is a path; give -r to remove a spec file or a directory, " ++
            "with every section in it";
        return e.misuse(msg, .{path});
    }
    return removePath(e, path);
}

/// Plans removing a section, with its subtree when `recursive`, renumbering
/// its spec file and rewriting what names a section whose number changed.
fn removeSection(e: *Editor, form: refs.Form, recursive: bool) Error!void {
    const at = try e.find(form, "section");
    const file = &e.specs[at.file];
    const s = file.sections[at.index];
    if (!s.is_leaf and !recursive) {
        const msg = "§ {s} {s} has sections below it; give -r to remove them with it";
        return e.stop(2, msg, .{ s.number, s.title });
    }
    if (s.parent) |p| {
        if (onlyChild(file, p)) {
            const up = file.sections[p];
            const msg = "§ {s} {s} is the only section under § {s} {s}, which would be left a " ++
                "leaf with prose that was never written as a requirement; remove § {s} {s} " ++
                "with -r instead";
            return e.stop(1, msg, .{ s.number, s.title, up.number, up.title, up.number, up.title });
        }
    }
    var o = try e.outline(at.file);
    const parts = [_]Part{.{ .file = at.file, .start = at.index, .end = o.subtreeEnd(at.index) }};
    try refuseHeld(e, &parts);
    try refuseNamed(e, &parts);
    try dropVerdicts(e, &parts);
    _ = try o.take(e.ctx.arena, at.index);
    if (o.entries.items.len == 0) dropSeparator(&o, file);
    return e.finishSections(&.{&o}, &.{}, .by_position);
}

/// Whether the section at `parent` of `file` has one child.
fn onlyChild(file: *const spec.SpecFile, parent: usize) bool {
    var children: usize = 0;
    for (file.sections) |x| {
        const p = x.parent orelse continue;
        if (p == parent) children += 1;
    }
    return children == 1;
}

/// Leaves only the context of the spec file `o` outlines, now that it has
/// no section left: its separator goes, and the blank lines before it.
fn dropSeparator(o: *edit.Outline, file: *const spec.SpecFile) void {
    var keep = @min(file.separator orelse o.preamble.len, o.preamble.len);
    while (keep > 0 and edit.isBlank(o.preamble[keep - 1])) keep -= 1;
    o.preamble = o.preamble[0..keep];
    o.trailing_blank = false;
}

/// Plans removing a spec file, with the directory it is the parent file of,
/// or a directory, with its parent file.
fn removePath(e: *Editor, path: []const u8) Error!void {
    const arena = e.ctx.arena;
    const root = e.proj.config.spec_root;
    const slash = if (root.len == 0) "" else "/";
    const root_file = try std.mem.concat(arena, u8, &.{ root, slash, "root.spec.md" });
    if (std.mem.eql(u8, path, root_file)) {
        return e.stop(2, "{s} is the root of the spec tree, which rm never removes", .{path});
    }
    const is_file = std.mem.endsWith(u8, path, spec_suffix);
    const file_path = if (is_file) path else try std.mem.concat(arena, u8, &.{ path, spec_suffix });
    const dir_path = if (is_file) path[0 .. path.len - spec_suffix.len] else path;
    try refuseLink(e, file_path);
    try refuseLink(e, dir_path);
    const has_file = e.by_path.get(file_path) != null;
    const has_dir = try e.pending.isDirectory(dir_path);
    if (is_file and !has_file) return e.stop(2, "there is no spec file {s}", .{path});
    if (!is_file and !has_dir) return e.stop(2, "there is no directory {s}", .{path});
    var gone: std.ArrayList(usize) = .empty;
    defer gone.deinit(arena);
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(arena);
    if (has_file) try gone.append(arena, e.by_path.get(file_path).?);
    if (has_dir) try listDirectory(e, dir_path, &gone, &dirs);
    const parts = try arena.alloc(Part, gone.items.len);
    for (gone.items, parts) |fi, *p| {
        const f = &e.specs[fi];
        if (f.broken or f.open_fence != null) return e.refuse(fi);
        p.* = .{ .file = fi, .start = 0, .end = f.sections.len, .whole = true };
    }
    try refuseHeld(e, parts);
    try refuseNamed(e, parts);
    try dropVerdicts(e, parts);
    var doomed: std.ArrayList([]const u8) = .empty;
    defer doomed.deinit(arena);
    for (gone.items) |fi| try doomed.append(arena, e.specs[fi].path);
    std.mem.sort([]const u8, doomed.items, {}, lessThan);
    for (doomed.items) |p| try e.pending.deletes.append(arena, .{ .path = p });
    // A directory goes after everything in it, which sorts after it.
    std.mem.sort([]const u8, dirs.items, {}, greaterThan);
    for (dirs.items) |d| try e.pending.deletes.append(arena, .{ .path = d, .directory = true });
    // The directories above what goes, up to the spec root, which stays.
    var dir = Io.Dir.path.dirname(file_path) orelse "";
    // Each step drops one component, so the loop ends.
    while (dir.len > 0 and !std.mem.eql(u8, dir, root) and files.isUnder(dir, root)) {
        try e.pending.prunes.append(arena, dir);
        dir = Io.Dir.path.dirname(dir) orelse "";
    }
}

/// Plans taking out of `specrail.verdicts`, in a project that uses the
/// judge, each line whose leaf names a section that rm removes. The keys
/// cannot find them: a key covers its subject's tests, which are gone by
/// now. Every other line stays as it is.
fn dropVerdicts(e: *Editor, parts: []const Part) Error!void {
    if (e.proj.config.judge == null) return;
    const arena = e.ctx.arena;
    const disk = (try judge_command.readVerdicts(e.ctx, e.proj.root)) orelse {
        // Why has been printed: the file cannot be read, or a newer release
        // wrote it.
        e.status = 2;
        return error.Stopped;
    };
    const text = disk.text orelse return;
    var drop: std.ArrayList(u32) = .empty;
    defer drop.deinit(arena);
    for (disk.verdicts.lines) |v| {
        if (namesRemoved(e, parts, v.leaf)) try drop.append(arena, v.line);
    }
    if (drop.items.len == 0) return;
    try e.pending.writes.append(arena, .{
        .origin = verdicts.file_name,
        .path = verdicts.file_name,
        .content = try withoutLines(arena, text, drop.items),
    });
}

/// Whether `leaf` names a section that rm removes, by its spec file's path,
/// its number and its title, as it is before the removal.
fn namesRemoved(e: *const Editor, parts: []const Part, leaf: refs.Form) bool {
    const fi = e.by_path.get(leaf.path) orelse return false;
    for (e.specs[fi].sections, 0..) |s, i| {
        if (!std.mem.eql(u8, s.number, leaf.number)) continue;
        return std.mem.eql(u8, s.title, leaf.title) and removes(parts, .{ .file = fi, .index = i });
    }
    return false;
}

/// `text` without its 1-based lines `drop`, and every other line as it is,
/// its line ending with it.
fn withoutLines(arena: Allocator, text: []const u8, drop: []const u32) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var start: usize = 0;
    var n: u32 = 1;
    while (start < text.len) : (n += 1) {
        const end = if (std.mem.findScalarPos(u8, text, start, '\n')) |nl| nl + 1 else text.len;
        if (std.mem.findScalar(u32, drop, n) == null) try out.appendSlice(arena, text[start..end]);
        start = end;
    }
    return out.toOwnedSlice(arena);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn greaterThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .gt;
}

/// Stops rm when any part of `path`, below the project root, is a symbolic
/// link, before rm reads what is behind it.
fn refuseLink(e: *Editor, path: []const u8) Error!void {
    const link = (try files.symlinkOn(e.ctx.arena, e.ctx.io, e.proj.root, path)) orelse return;
    return e.stop(2, "{s} is a symbolic link, and rm does not follow symbolic links", .{link});
}

/// Adds to `gone` the spec files in the directory at `dir`, at any depth,
/// and to `dirs` the directory and those in it. Stops rm when it holds
/// anything else, which git may not be able to bring back.
fn listDirectory(
    e: *Editor,
    dir: []const u8,
    gone: *std.ArrayList(usize),
    dirs: *std.ArrayList([]const u8),
) Error!void {
    const arena = e.ctx.arena;
    var others: std.ArrayList([]const u8) = .empty;
    defer others.deinit(arena);
    try dirs.append(arena, dir);
    walk(e, dir, gone, dirs, &others) catch |err| switch (err) {
        error.OutOfMemory, error.Stopped, error.WriteFailed => |x| return x,
        else => |x| {
            const msg = "cannot list the files in {s}: {s}; nothing was changed";
            return e.stop(2, msg, .{ dir, @errorName(x) });
        },
    };
    if (others.items.len == 0) return;
    std.mem.sort([]const u8, others.items, {}, lessThan);
    const msg = "specrail: {s} holds files other than spec files, which rm would delete " ++
        "for good; nothing was changed:\n";
    try e.ctx.stderr.print(msg, .{dir});
    for (others.items) |o| try e.ctx.stderr.print("  {s}\n", .{o});
    e.status = 2;
    return error.Stopped;
}

fn walk(
    e: *Editor,
    dir: []const u8,
    gone: *std.ArrayList(usize),
    dirs: *std.ArrayList([]const u8),
    others: *std.ArrayList([]const u8),
) (Error || Io.Dir.OpenError || Io.Dir.Iterator.Error)!void {
    const arena = e.ctx.arena;
    const io = e.ctx.io;
    var d = try Io.Dir.cwd().openDir(io, try e.pending.abs(dir), .{ .iterate = true });
    defer d.close(io);
    var walker = try d.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        // A project path separates with '/', and the walker with the
        // platform's separator, which on Windows is '\'.
        const path = try std.mem.concat(arena, u8, &.{ dir, "/", entry.path });
        std.mem.replaceScalar(u8, path[dir.len..], Io.Dir.path.sep, '/');
        switch (entry.kind) {
            .directory => try dirs.append(arena, path),
            .sym_link => {
                const msg = "{s} is a symbolic link, and rm does not follow symbolic links";
                return e.stop(2, msg, .{path});
            },
            // A spec file the project does not read, such as one git
            // ignores, is no spec file of its, and git cannot bring it back.
            .file => if (e.by_path.get(path)) |fi| {
                try gone.append(arena, fi);
            } else try others.append(arena, path),
            else => try others.append(arena, path),
        }
    }
}

/// Stops rm when a section it would remove has an assignment that has not
/// expired: someone may be working on it.
fn refuseHeld(e: *Editor, parts: []const Part) Error!void {
    for (parts) |p| {
        const file = &e.specs[p.file];
        sections: for (file.sections[p.start..p.end]) |s| {
            const m = s.metadata orelse continue :sections;
            if (claims.holdOf(s, null)) |h| {
                if (h.isActive(e.ctx.now)) return refuseHold(e, file, s, null, h);
            }
            keys: for (m.platform_keys) |k| {
                if (k.base != .assigned) continue :keys;
                const h = claims.holdOf(s, k.platform) orelse continue :keys;
                if (h.isActive(e.ctx.now)) return refuseHold(e, file, s, k.platform, h);
            }
        }
    }
}

fn refuseHold(
    e: *Editor,
    file: *const spec.SpecFile,
    s: spec.Section,
    platform: claims.Target,
    h: claims.Hold,
) Error {
    const who = try h.describe(e.ctx.arena);
    if (platform) |p| {
        const msg = "{s} § {s} {s} is assigned on {s} to {s}; nothing was changed";
        return e.stop(1, msg, .{ file.path, s.number, s.title, p, who });
    }
    const msg = "{s} § {s} {s} is assigned to {s}; nothing was changed";
    return e.stop(1, msg, .{ file.path, s.number, s.title, who });
}

/// Stops rm, listing them, while references, citations or dependency entries
/// outside what it would remove name a section in it.
fn refuseNamed(e: *Editor, parts: []const Part) Error!void {
    const arena = e.ctx.arena;
    var found: diag.List = .empty;
    defer found.deinit(arena);
    for (e.proj.source_files) |f| {
        for (try refs.scanText(arena, f.content)) |x| {
            try addNamed(e, parts, &found, .{ .path = f.path, .line = x.line, .ref = x.ref });
        }
    }
    for (e.specs, 0..) |*file, fi| {
        citations: for (file.citations) |c| {
            if (takes(e, parts, fi, c.line)) continue :citations;
            try addNamed(e, parts, &found, .{ .path = file.path, .line = c.line, .ref = c.ref });
        }
        link_list: for (file.links) |l| {
            if (takes(e, parts, fi, l.line)) continue :link_list;
            const named = (try linkNames(e, parts, file.path, l.link)) orelse continue :link_list;
            try found.append(arena, .{
                .path = file.path,
                .line = l.line,
                .column = @intCast(l.link.span.start + 1),
                .severity = .err,
                .code = named.code,
                .message = named.message,
            });
        }
        reasons: for (file.reasons) |r| {
            if (takes(e, parts, fi, r.line)) continue :reasons;
            link_list: for (r.links) |l| {
                const named = (try linkNames(e, parts, file.path, l.link)) orelse
                    continue :link_list;
                try found.append(arena, .{
                    .path = file.path,
                    .line = l.line,
                    .column = r.columnOf(l.link.span.start),
                    .severity = .err,
                    .code = named.code,
                    .message = named.message,
                });
            }
        }
        sections: for (file.sections, 0..) |s, si| {
            if (removes(parts, .{ .file = fi, .index = si })) continue :sections;
            const m = s.metadata orelse continue :sections;
            entries: for (m.dependencies) |dep| {
                const named = (try namedBy(e, parts, .dependency, dep.form)) orelse
                    continue :entries;
                try found.append(arena, .{
                    .path = file.path,
                    .line = dep.line,
                    .column = dep.column,
                    .severity = .err,
                    .code = named.code,
                    .message = named.message,
                });
            }
        }
    }
    if (found.items.len == 0) return;
    diag.sort(found.items);
    const intro = "specrail: nothing was changed; these name what rm would remove, so change " ++
        "or remove them first:\n";
    try e.ctx.stderr.writeAll(intro);
    for (found.items) |d| try diag.write(e.ctx.stderr, d, e.ctx.color_stderr);
    e.status = 1;
    return error.Stopped;
}

/// What to say of `link`, in the spec file at `own`, when it names a
/// section or a spec file rm removes; null when it names neither.
fn linkNames(
    e: *Editor,
    parts: []const Part,
    own: []const u8,
    link: links.Link,
) Allocator.Error!?Named {
    switch (link.names) {
        .section => |form| {
            var named = form;
            if (named.path.len == 0) named.path = own;
            return namedBy(e, parts, .link, named);
        },
        .file => |path| for (parts) |p| {
            if (!p.whole or !std.mem.eql(u8, e.specs[p.file].path, path)) continue;
            return .{
                .code = .link_to_removed_file,
                .message = try e.ctx.arena.print("link to {s}, which rm would remove", .{path}),
            };
        } else return null,
        .external, .malformed, .other => return null,
    }
}

/// A reference or citation line, and where it is.
const Line = struct {
    path: []const u8,
    line: u32,
    ref: refs.LineRef,
};

/// Adds a diagnostic to `found` when the line `l` names what rm removes.
fn addNamed(e: *Editor, parts: []const Part, found: *diag.List, l: Line) Error!void {
    const form = switch (l.ref.result) {
        .ok => |form| form,
        .err => return,
    };
    const kind: NameKind = switch (l.ref.kind) {
        .reference => .reference,
        .citation => .citation,
    };
    const named = (try namedBy(e, parts, kind, form)) orelse return;
    try found.append(e.ctx.arena, .{
        .path = l.path,
        .line = l.line,
        .column = l.ref.column,
        .severity = .err,
        .code = named.code,
        .message = named.message,
    });
}

/// What names a section or a spec file, outside what rm removes.
const NameKind = enum {
    citation,
    dependency,
    link,
    reference,

    /// The code of a name of this kind that names a section rm removes.
    fn exact(k: NameKind) diag.Code {
        return switch (k) {
            .citation => .citation_of_removed_section,
            .dependency => .dependency_on_removed_section,
            .link => .link_to_removed_section,
            .reference => .reference_to_removed_section,
        };
    }

    /// The code of a name of this kind that matches no section, but has the
    /// title of one rm removes and the path of its file.
    fn stale(k: NameKind) diag.Code {
        return switch (k) {
            .citation => .stale_citation_of_removed_section,
            .dependency => .stale_dependency_on_removed_section,
            .link => .stale_link_to_removed_section,
            .reference => .stale_reference_to_removed_section,
        };
    }
};

/// What rm says of a name of what it removes.
const Named = struct {
    code: diag.Code,
    message: []const u8,
};

/// What to say of `form` when it names a section rm removes: when it matches
/// that section exactly, or matches no section but has the title of one rm
/// removes and the path of its file, as written or with `/` for each `\`,
/// which fmt could otherwise repair to name another section of that title.
/// Null when it names nothing rm removes.
fn namedBy(
    e: *Editor,
    parts: []const Part,
    kind: NameKind,
    form: refs.Form,
) Allocator.Error!?Named {
    const arena = e.ctx.arena;
    for (parts) |p| {
        const file = &e.specs[p.file];
        const exact_path = std.mem.eql(u8, form.path, file.path);
        if (!exact_path and !refs.namesWithSlashes(form.path, file.path)) continue;
        if (exact_path) {
            sections: for (file.sections, 0..) |s, i| {
                const same = std.mem.eql(u8, s.number, form.number) and
                    std.mem.eql(u8, s.title, form.title);
                if (!same) continue :sections;
                // It names this section, and no other.
                if (i < p.start or i >= p.end) return null;
                const msg = "{s} to § {s} {s}, which rm would remove";
                return .{
                    .code = kind.exact(),
                    .message = try arena.print(msg, .{ @tagName(kind), s.number, s.title }),
                };
            }
        }
        removed: for (file.sections[p.start..p.end]) |s| {
            if (!std.mem.eql(u8, s.title, form.title)) continue :removed;
            const msg = "{s} to § {s} {s} matches no section, and has the title of § {s} {s}, " ++
                "which rm would remove";
            const args = .{ @tagName(kind), form.number, form.title, s.number, s.title };
            return .{ .code = kind.stale(), .message = try arena.print(msg, args) };
        }
    }
    return null;
}

/// Runs `specrail rm` and returns its exit status.
pub fn run(ctx: *cli.Ctx, args: []const []const u8) cli.Error!u8 {
    const request = (try parse(ctx, args)) orelse return 2;
    var e = (try Editor.open(ctx, "rm")) orelse return 2;
    return e.conclude(plan(&e, request));
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A key for the tests, of one digit 1 times over.
const key_1 = "1111111111111111111111111111111111111111111111111111111111111111";
/// A key for the tests, of one digit 2 times over.
const key_2 = "2222222222222222222222222222222222222222222222222222222222222222";
/// A key for the tests, of one digit 3 times over.
const key_3 = "3333333333333333333333333333333333333333333333333333333333333333";
/// A key for the tests, of one digit 4 times over.
const key_4 = "4444444444444444444444444444444444444444444444444444444444444444";
/// A key for the tests, of one digit 5 times over.
const key_5 = "5555555555555555555555555555555555555555555555555555555555555555";

const sandbox = @import("../testing/sandbox.zig");

const fixture = edit.fixture;
const login_path = fixture.login_path;
const authProject = fixture.authProject;
const expectChecks = fixture.expectChecks;
const expectUnchanged = fixture.expectUnchanged;

/// Runs `specrail rm` with `args` in the sandbox.
fn runRm(s: *sandbox.Sandbox, args: []const []const u8) !sandbox.Sandbox.Output {
    var argv: [4][]const u8 = .{ "rm", "", "", "" };
    for (args, 1..) |a, i| argv[i] = a;
    return s.runAtRoot(argv[0 .. args.len + 1]);
}

/// The references of `authProject`, but none to § 1.1 Password, which the
/// tests then remove.
const without_password =
    \\// specrail: verifies specs/auth/login.spec.md § 1.2 Google
    \\// specrail: verifies specs/auth/login.spec.md § 2 Logout
    \\// specrail: verifies specs/other.spec.md § 1 Waits
    \\
;

/// A parent file and its directory of planned work, which nothing names.
fn legacyProject(s: *sandbox.Sandbox) !void {
    try authProject(s);
    const planned = "```toml\nstatus = \"planned\"\n```\n";
    const legacy = "Legacy.\n\n---\n\n# § 1 Old\n" ++ planned ++ "It MUST go.\n";
    try s.write("specs/legacy.spec.md", legacy);
    try s.write("specs/legacy/old.spec.md", "# § 1 Older\n" ++ planned ++ "It MUST go too.\n");
    const oldest = "# § 1 Oldest\n" ++ planned ++ "It MUST go.\n";
    try s.write("specs/legacy/deeper/oldest.spec.md", oldest);
}

/// The `specrail.toml` of `authProject`, with the judge.
const judged_toml =
    \\spec_root      = "specs"
    \\judge_provider = "gemini"
    \\judge_model    = "gemini-decision-1"
    \\
;

/// A verdicts file with a line for each leaf of `authProject`, and two
/// that a removal of § 1.1 Password must leave alone: one names that number
/// with another title, from before a retitle, and one is not a verdict. Its
/// line endings are Windows', which every line keeps.
const recorded =
    "format 1\r\n" ++
    key_1 ++ " - judged 90 specs/auth/login.spec.md § 1.1 Password\r\n" ++
    key_2 ++ " - judged 91 specs/auth/login.spec.md § 1.2 Google\r\n" ++
    key_3 ++ " - accepted 40 specs/auth/login.spec.md § 2 Logout\r\n" ++
    key_4 ++ " - judged 92 specs/other.spec.md § 1 Waits\r\n" ++
    key_5 ++ " - judged 93 specs/auth/login.spec.md § 1.1 Passcode\r\n" ++
    "not a verdict\r\n";

// specrail: verifies specs/cli/rm.spec.md § 4.1 Removed verdicts
test "rm takes out the verdict lines that name what it removes, and leaves the rest as they were" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("specrail.toml", judged_toml);
    try s.write("src/t.zig", without_password);
    try s.write(verdicts.file_name, recorded);
    const o = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(o.stdout, "specrail.verdicts\n");
    const without = try std.mem.replaceOwned(
        u8,
        s.arena_state.allocator(),
        recorded,
        key_1 ++ " - judged 90 specs/auth/login.spec.md § 1.1 Password\r\n",
        "",
    );
    // § 1.2 Google is § 1.1 Google now, which judge writes on its next run.
    try testing.expectEqualStrings(without, try s.read(verdicts.file_name));

    // A spec file takes the lines of each of its sections with it.
    try s.write("src/t.zig", "");
    const file = try runRm(&s, &.{ "-r", "specs/other.spec.md" });
    try testing.expectEqual(@as(u8, 0), file.code);
    try testing.expect(std.mem.find(u8, try s.read(verdicts.file_name), "Waits") == null);

    // Without the judge, the file is none of rm's business.
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write(verdicts.file_name, recorded);
    const plain = try runRm(&s, &.{login_path ++ " § 2 Logout"});
    try testing.expectEqual(@as(u8, 0), plain.code);
    try testing.expectEqualStrings(recorded, try s.read(verdicts.file_name));
}

// specrail: verifies specs/cli/rm.spec.md § 4.2 Newer formats
test "rm changes nothing when a newer release wrote the verdicts file" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("specrail.toml", judged_toml);
    try s.write("src/t.zig", without_password);
    const newer = "format 3\nanything\n";
    try s.write(verdicts.file_name, newer);
    const before = try s.read(login_path);
    const o = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "a newer release of specrail wrote specrail.verdicts");
    try testing.expectEqualStrings(before, try s.read(login_path));
    try testing.expectEqualStrings(newer, try s.read(verdicts.file_name));
}

// specrail: verifies specs/cli/rm.spec.md § 1.1 Remove a leaf
test "rm removes a leaf, renumbers what follows, and rewrites what names it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write(login_path,
        \\# § 1 Login
        \\
        \\## § 1.1 Password
        \\```toml
        \\x-owner = "auth team"
        \\```
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Google
        \\
        \\It MUST accept Google.
        \\
        \\## § 1.3 Passkeys
        \\
        \\It MUST accept passkeys.
        \\
        \\# § 2 Logout
        \\
        \\It MUST log out.
        \\
    );
    try s.write("src/t.zig", without_password ++
        "// specrail: verifies specs/auth/login.spec.md § 1.3 Passkeys\n");
    const o = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 0), o.code);
    // Its heading, metadata block and prose are gone, and § 1.2 and § 1.3 move up.
    try testing.expectEqualStrings(
        \\# § 1 Login
        \\
        \\## § 1.1 Google
        \\
        \\It MUST accept Google.
        \\
        \\## § 1.2 Passkeys
        \\
        \\It MUST accept passkeys.
        \\
        \\# § 2 Logout
        \\
        \\It MUST log out.
        \\
    , try s.read(login_path));
    // What names a renumbered section follows it; the rest is as it was.
    const dependency = "dependencies = [\"specs/auth/login.spec.md § 1.1 Google\"]";
    try sandbox.expectContains(try s.read("specs/other.spec.md"), dependency);
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/auth/login.spec.md § 1.1 Google
        \\// specrail: verifies specs/auth/login.spec.md § 2 Logout
        \\// specrail: verifies specs/other.spec.md § 1 Waits
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Passkeys
        \\
    , try s.read("src/t.zig"));
}

// specrail: verifies specs/cli/rm.spec.md § 3.4 Nothing broken
test "when check passed before rm, it passes after, and names inside what rm removed go too" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // Nothing names § 1.1 Password, which is planned, so check passes.
    try s.write(login_path, "# § 1 Login\n\n" ++
        "## § 1.1 Password\n```toml\nstatus = \"planned\"\n```\nIt MUST accept a password.\n\n" ++
        "## § 1.2 Google\n\nIt MUST accept Google.\n\n# § 2 Logout\n\nIt MUST log out.\n");
    try s.write("src/t.zig", without_password);
    // Inside § 1 Old, § 1.1 First cites § 1.2 Second, which depends on § 1.1.1 Deep.
    try s.write("specs/plans.spec.md", plans);
    try s.write("src/plans.zig", "// specrail: verifies specs/plans.spec.md § 2 Kept\n");
    try expectChecks(&s);
    const leaf = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 0), leaf.code);
    try expectChecks(&s);
    const subtree = try runRm(&s, &.{ "-r", "specs/plans.spec.md § 1 Old" });
    try testing.expectEqual(@as(u8, 0), subtree.code);
    try expectChecks(&s);
    const kept = "# § 1 Kept\n\nIt MUST stay.\n";
    try testing.expectEqualStrings(kept, try s.read("specs/plans.spec.md"));
}

// specrail: verifies specs/cli/rm.spec.md § 3.4 Nothing broken
test "dependency entries that share a line are all kept right, though their lengths change" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // § 1 is planned, so it needs no test, and rm can remove it.
    var specs: std.ArrayList(u8) = .empty;
    try specs.appendSlice(arena, "# § 1 Part 1\n```toml\nstatus = \"planned\"\n```\nIt MUST go.\n");
    var tests: std.ArrayList(u8) = .empty;
    try tests.appendSlice(arena, "// specrail: verifies specs/b.spec.md § 1 Waits\ntest {}\n");
    for (2..12) |n| {
        try specs.print(arena, "\n# § {d} Part {d}\n\nIt MUST work.\n", .{ n, n });
        const verifies = "\n// specrail: verifies specs/a.spec.md § {d} Part {d}\ntest {{}}\n";
        try tests.print(arena, verifies, .{ n, n });
    }
    try s.write("specs/a.spec.md", specs.items);
    try s.write("src/t.zig", tests.items);
    // § 10 becomes § 9, which is shorter, so § 11's entry moves on its line.
    try s.write("specs/b.spec.md",
        \\# § 1 Waits
        \\```toml
        \\dependencies = ["specs/a.spec.md § 10 Part 10", "specs/a.spec.md § 11 Part 11"]
        \\```
        \\It MUST wait.
        \\
    );
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
    const o = try runRm(&s, &.{"specs/a.spec.md § 1 Part 1"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 Waits
        \\```toml
        \\dependencies = ["specs/a.spec.md § 9 Part 10", "specs/a.spec.md § 10 Part 11"]
        \\```
        \\It MUST wait.
        \\
    , try s.read("specs/b.spec.md"));
    // The command check found no errors before rm, and finds none after it.
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
}

// specrail: verifies specs/cli/rm.spec.md § 1.2 Section must match
test "a stale or dangling section changes nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const stale = try runRm(&s, &.{login_path ++ " § 1.1 Pasword"});
    try testing.expectEqual(@as(u8, 1), stale.code);
    try sandbox.expectContains(stale.stderr, "stale section § 1.1 Pasword");
    const dangling = try runRm(&s, &.{login_path ++ " § 9 Nope"});
    try testing.expectEqual(@as(u8, 1), dangling.code);
    try sandbox.expectContains(dangling.stderr, "dangling section");
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/rm.spec.md § 1.3 Parent sections
test "a section with sections below it takes -r" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const o = try runRm(&s, &.{login_path ++ " § 1 Login"});
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "§ 1 Login has sections below it; give -r");
    try expectUnchanged(&s);
}

/// Planned work under § 1, which names its own sections, and § 2, which a
/// test verifies.
const plans =
    \\# § 1 Old
    \\```toml
    \\status = "planned"
    \\```
    \\Why it was planned.
    \\
    \\## § 1.1 First
    \\
    \\<!-- specrail: see specs/plans.spec.md § 1.2 Second -->
    \\
    \\### § 1.1.1 Deep
    \\
    \\It MUST go.
    \\
    \\## § 1.2 Second
    \\```toml
    \\dependencies = ["specs/plans.spec.md § 1.1.1 Deep"]
    \\```
    \\It MUST go too.
    \\
    \\# § 2 Kept
    \\
    \\It MUST stay.
    \\
;

// specrail: verifies specs/cli/rm.spec.md § 1.4 Whole subtree
test "-r removes a section with every section below it, at any depth" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // § 1 Old has § 1.1 First, with § 1.1.1 Deep below it, and § 1.2 Second.
    for ([_][]const u8{ "-r", "--recursive" }) |flag| {
        try s.write("specs/plans.spec.md", plans);
        try s.write("src/plans.zig", "// specrail: verifies specs/plans.spec.md § 2 Kept\n");
        const o = try runRm(&s, &.{ flag, "specs/plans.spec.md § 1 Old" });
        try testing.expectEqual(@as(u8, 0), o.code);
        const kept = "# § 1 Kept\n\nIt MUST stay.\n";
        try testing.expectEqualStrings(kept, try s.read("specs/plans.spec.md"));
        const reference = "// specrail: verifies specs/plans.spec.md § 1 Kept\n";
        try testing.expectEqualStrings(reference, try s.read("src/plans.zig"));
    }
}

// specrail: verifies specs/cli/rm.spec.md § 1.5 Only child
test "the only section under a parent is not removed alone" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const parent = "# § 1 Parent\n\nWhy.\n\n## § 1.1 Only\n" ++
        "```toml\nstatus = \"planned\"\n```\nIt MUST be alone.\n";
    try s.write("specs/parent.spec.md", parent);
    const o = try runRm(&s, &.{"specs/parent.spec.md § 1.1 Only"});
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "§ 1.1 Only is the only section under § 1 Parent");
    try sandbox.expectContains(o.stderr, "remove § 1 Parent with -r instead");
    try testing.expectEqualStrings(parent, try s.read("specs/parent.spec.md"));
    const recursive = try runRm(&s, &.{ "-r", "specs/parent.spec.md § 1.1 Only" });
    try testing.expectEqual(@as(u8, 1), recursive.code);
}

// specrail: verifies specs/cli/rm.spec.md § 1.6 Last section of a file
test "removing a file's last section leaves its context, without the separator" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const only = "Context.\n\n---\n\n# § 1 Only\n" ++
        "```toml\nstatus = \"planned\"\n```\nIt MUST go.\n";
    try s.write("specs/only.spec.md", only);
    const o = try runRm(&s, &.{"specs/only.spec.md § 1 Only"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("Context.\n", try s.read("specs/only.spec.md"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/rm.spec.md § 1.6 Last section of a file
test "removing a file's last section keeps a line with a carriage return inside it" {
    // To the parser a carriage return inside a line is content, so the line
    // is context, and only the blank line after it goes with the separator.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const only = "Context.\n\t\r\t\n\n---\n\n# § 1 Only\n" ++
        "```toml\nstatus = \"planned\"\n```\nIt MUST go.\n";
    try s.write("specs/only.spec.md", only);
    const o = try runRm(&s, &.{"specs/only.spec.md § 1 Only"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("Context.\n\t\r\t\n", try s.read("specs/only.spec.md"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/rm.spec.md § 2.1 Remove a spec file
test "a spec file goes with the directory it is the parent file of" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // specs/legacy.spec.md is the parent file of specs/legacy/, which holds
    // specs/legacy/old.spec.md and specs/legacy/deeper/oldest.spec.md.
    try legacyProject(&s);
    const o = try runRm(&s, &.{ "-r", "specs/legacy.spec.md" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expect(!s.exists("specs/legacy.spec.md"));
    try testing.expect(!s.exists("specs/legacy"));
    try testing.expect(s.exists("specs/auth.spec.md"));
    // A spec file that is the parent file of no directory goes alone.
    const alone = "# § 1 Alone\n```toml\nstatus = \"planned\"\n```\nIt MUST go.\n";
    try s.write("specs/alone.spec.md", alone);
    const single = try runRm(&s, &.{ "-r", "specs/alone.spec.md" });
    try testing.expectEqual(@as(u8, 0), single.code);
    try testing.expectEqualStrings("specs/alone.spec.md\n", single.stdout);
    try testing.expect(!s.exists("specs/alone.spec.md"));
    try testing.expect(s.exists("specs/auth/login.spec.md"));
}

// specrail: verifies specs/cli/rm.spec.md § 2.2 Remove a directory
test "a directory goes with its parent file" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // specs/legacy/ holds specs/legacy/old.spec.md and
    // specs/legacy/deeper/oldest.spec.md, and its parent file is specs/legacy.spec.md.
    try legacyProject(&s);
    const o = try runRm(&s, &.{ "--recursive", "specs/legacy/" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expect(!s.exists("specs/legacy"));
    try testing.expect(!s.exists("specs/legacy.spec.md"));
    try testing.expect(s.exists("specs/auth.spec.md"));
    // A directory without a parent file goes alone.
    const draft = "# § 1 Draft\n```toml\nstatus = \"planned\"\n```\nIt MUST go.\n";
    try s.write("specs/drafts/draft.spec.md", draft);
    const drafts = try runRm(&s, &.{ "-r", "specs/drafts" });
    try testing.expectEqual(@as(u8, 0), drafts.code);
    try testing.expectEqualStrings("specs/drafts/draft.spec.md\n", drafts.stdout);
    try testing.expect(!s.exists("specs/drafts"));
    try testing.expect(s.exists("specs/auth"));
}

// specrail: verifies specs/cli/rm.spec.md § 2.3 Paths take -r
test "a path takes -r" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try legacyProject(&s);
    for ([_][]const u8{ "specs/legacy.spec.md", "specs/legacy" }) |path| {
        const o = try runRm(&s, &.{path});
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, "give -r");
    }
    try testing.expect(s.exists("specs/legacy.spec.md"));
    try testing.expect(s.exists("specs/legacy/old.spec.md"));
}

// specrail: verifies specs/cli/rm.spec.md § 2.4 Other files
test "a directory that holds other files than spec files is not removed" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try legacyProject(&s);
    try s.write("specs/legacy/deeper/diagram.png", "png");
    try s.write("specs/legacy/notes.txt", "Notes.\n");
    const o = try runRm(&s, &.{ "-r", "specs/legacy.spec.md" });
    try testing.expectEqual(@as(u8, 2), o.code);
    try testing.expectEqualStrings("", o.stdout);
    const listed = "  specs/legacy/deeper/diagram.png\n  specs/legacy/notes.txt\n";
    try sandbox.expectContains(o.stderr, listed);
    try testing.expect(s.exists("specs/legacy.spec.md"));
    try testing.expect(s.exists("specs/legacy/old.spec.md"));
    try testing.expect(s.exists("specs/legacy/deeper/oldest.spec.md"));
}

// specrail: verifies specs/cli/rm.spec.md § 2.5 The spec root
test "rm never removes the spec root or its root file" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    for ([_][]const u8{ "specs", "specs/", "specs/root.spec.md" }) |path| {
        const o = try runRm(&s, &.{ "-r", path });
        try testing.expectEqual(@as(u8, 2), o.code);
    }
    try testing.expect(s.exists("specs/root.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/rm.spec.md § 2.6 Empty directories
test "rm deletes the directories it leaves empty, up to the spec root" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const planned = "# § 1 Deep\n```toml\nstatus = \"planned\"\n```\nIt MUST go.\n";
    try s.write("specs/deep/er/only.spec.md", planned);
    try s.write("specs/auth/extra.spec.md", planned);
    const deep = try runRm(&s, &.{ "-r", "specs/deep/er/only.spec.md" });
    try testing.expectEqual(@as(u8, 0), deep.code);
    try testing.expect(!s.exists("specs/deep"));
    const extra = try runRm(&s, &.{ "-r", "specs/auth/extra.spec.md" });
    try testing.expectEqual(@as(u8, 0), extra.code);
    try testing.expect(!s.exists("specs/auth/extra.spec.md"));
    try testing.expect(s.exists("specs/auth/login.spec.md"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/rm.spec.md § 3.1 Names outside
test "rm lists what names the section and changes nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const cited = "<!-- specrail: see specs/auth/login.spec.md § 1.2 Google -->\n";
    try s.write("specs/notes.spec.md", "Notes.\n" ++ cited);
    const o = try runRm(&s, &.{login_path ++ " § 1.2 Google"});
    try testing.expectEqual(@as(u8, 1), o.code);
    try testing.expectEqualStrings("", o.stdout);
    const removed = " to § 1.2 Google, which rm would remove";
    try sandbox.expectContains(o.stderr, "specs/notes.spec.md:2:6: error: citation" ++ removed ++
        " [citation-of-removed-section]\n");
    try sandbox.expectContains(o.stderr, "specs/other.spec.md:3:");
    try sandbox.expectContains(o.stderr, "error: dependency" ++ removed ++
        " [dependency-on-removed-section]\n");
    try sandbox.expectContains(o.stderr, "src/t.zig:2:4: error: reference" ++ removed ++
        " [reference-to-removed-section]\n");
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/rm.spec.md § 3.2 Stale names
test "a name that matches nothing but has the removed section's title counts" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("src/t.zig", without_password);
    try s.write("src/stale.zig",
        \\// specrail: verifies specs/auth/login.spec.md § 1.7 Password
        \\// specrail: see specs\auth\login.spec.md § 1.1 Password
        \\// specrail: see specs/auth/login.spec.md § 2 Password
        \\
    );
    const o = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 1), o.code);
    const matches = " matches no section, and has the title of § 1.1 Password";
    try sandbox.expectContains(o.stderr, "src/stale.zig:1:4: error: reference to § 1.7 Password" ++
        matches);
    try sandbox.expectContains(o.stderr, "src/stale.zig:2:4: error: citation to § 1.1 Password" ++
        matches);
    try sandbox.expectContains(o.stderr, "src/stale.zig:3:4: error: citation to § 2 Password" ++
        matches);
    try testing.expectEqualStrings(fixture.login, try s.read(login_path));
}

// specrail: verifies specs/cli/rm.spec.md § 3.2 Stale names
test "a section link that matches nothing but has the removed section's title counts" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    try s.write("src/t.zig", "// specrail: verifies specs/a.spec.md § 1 One\ntest {}\n");
    // In prose and in a reason, a link to § 5 Two names no section, and
    // has the title and the path of § 2 Two.
    try s.write("specs/c.spec.md",
        \\# § 1 Sea
        \\```toml
        \\unjudged = "as [specs/a.spec.md § 5 Two] says"
        \\```
        \\
        \\It MUST flow, as [specs/a.spec.md § 5 Two](a.spec.md#-5-two) says.
        \\
    );
    const before = try s.read("specs/a.spec.md");
    const o = try runRm(&s, &.{"specs/a.spec.md § 2 Two"});
    try testing.expectEqual(@as(u8, 1), o.code);
    const says = "error: link to § 5 Two matches no section, and has the title of § 2 Two, " ++
        "which rm would remove";
    try sandbox.expectContains(o.stderr, "specs/c.spec.md:3:");
    try sandbox.expectContains(o.stderr, "specs/c.spec.md:6:");
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, o.stderr, says));
    try testing.expectEqualStrings(before, try s.read("specs/a.spec.md"));
}

// specrail: verifies specs/cli/rm.spec.md § 3.2 Stale names
test "a dependency entry that matches nothing but has the removed section's title counts" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const a = "# § 1 Keep\n\nIt MUST stay.\n\n# § 2 Old\n\nIt MUST go.\n";
    try s.write("specs/a.spec.md", a);
    // The first entry has another number, and the second its path written
    // with backslashes, between quotes in which TOML escapes nothing.
    try s.write("specs/b.spec.md",
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/a.spec.md § 5 Old",
        \\  'specs\a.spec.md § 2 Old',
        \\]
        \\```
        \\It MUST wait.
        \\
    );
    const o = try runRm(&s, &.{"specs/a.spec.md § 2 Old"});
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "specs/b.spec.md:4:3: error: dependency to § 5 Old " ++
        "matches no section, and has the title of § 2 Old, which rm would remove " ++
        "[stale-dependency-on-removed-section]\n");
    try sandbox.expectContains(o.stderr, "specs/b.spec.md:5:3: error: dependency to § 2 Old " ++
        "matches no section, and has the title of § 2 Old, which rm would remove " ++
        "[stale-dependency-on-removed-section]\n");
    try testing.expectEqualStrings(a, try s.read("specs/a.spec.md"));
}

// specrail: verifies specs/cli/rm.spec.md § 3.2 Stale names
test "a name with the removed section's title does not count when it means another section" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\# § 1 Notes
        \\
        \\It MUST go.
        \\
        \\# § 2 Other
        \\
        \\## § 2.1 Notes
        \\
        \\It MUST stay.
        \\
    );
    // The first matches § 2.1, which stays, and the second is in another file.
    try s.write("src/t.zig",
        \\// specrail: verifies specs/a.spec.md § 2.1 Notes
        \\// specrail: verifies specs/b.spec.md § 1 Notes
        \\
    );
    const o = try runRm(&s, &.{"specs/a.spec.md § 1 Notes"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("", o.stderr);
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/a.spec.md § 1.1 Notes
        \\// specrail: verifies specs/b.spec.md § 1 Notes
        \\
    , try s.read("src/t.zig"));
}

// specrail: verifies specs/cli/rm.spec.md § 3.3 Claims
test "a section someone holds an assignment on is not removed" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("src/t.zig", without_password);
    const held = [_][]const u8{
        "```toml\nassigned = \"agent-7\"\n```\n",
        "```toml\nassigned       = \"agent-7\"\nassigned-until = 2999-01-01T00:00:00Z\n```\n",
    };
    for (held) |block| {
        const assigned = try std.mem.concat(testing.allocator, u8, &.{
            "# § 1 Login\n\n## § 1.1 Password\n",
            block,
            "\nIt MUST accept a password.\n\n## § 1.2 Google\n\nIt MUST accept Google.\n\n",
            "# § 2 Logout\n\nIt MUST log out.\n",
        });
        defer testing.allocator.free(assigned);
        try s.write(login_path, assigned);
        const o = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
        try testing.expectEqual(@as(u8, 1), o.code);
        try sandbox.expectContains(o.stderr, "§ 1.1 Password is assigned to agent-7");
        try testing.expectEqualStrings(assigned, try s.read(login_path));
    }
    const expired = "# § 1 Login\n\n## § 1.1 Password\n```toml\nassigned       = \"agent-7\"\n" ++
        "assigned-until = 2020-01-01T00:00:00Z\n```\n\nIt MUST accept a password.\n\n" ++
        "## § 1.2 Google\n\nIt MUST accept Google.\n\n# § 2 Logout\n\nIt MUST log out.\n";
    try s.write(login_path, expired);
    const o = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try expectChecks(&s);
}

// specrail: verifies specs/cli/rm.spec.md § 3.3 Claims
test "a section held on one platform is not removed" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    const path = fixture.clients_path;
    const clients = try s.read(path);
    const menus = "## § 1.2 Menus\n";
    const assigned = menus ++ "```toml\nassigned_ios = \"agent-9\"\n```\n";
    const held = try std.mem.replaceOwned(u8, testing.allocator, clients, menus, assigned);
    defer testing.allocator.free(held);
    try s.write(path, held);
    try s.write("ios/ClientTests.swift",
        \\// specrail: verifies specs/clients.spec.md § 1.1 Tray
        \\// specrail: verifies specs/clients.spec.md § 1.3 Touch
        \\// specrail: verifies specs/clients.spec.md § 2.1 Push
        \\
    );
    const o = try runRm(&s, &.{path ++ " § 1.2 Menus"});
    try testing.expectEqual(@as(u8, 1), o.code);
    const said = "§ 1.2 Menus is assigned on ios to agent-9, with no expiry";
    try sandbox.expectContains(o.stderr, said);
    try testing.expectEqualStrings(held, try s.read(path));
}

// specrail: verifies specs/cli/rm.spec.md § 3.3 Claims
test "an assignment holds a section until the assigned-until that matches it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\
        \\[[platforms]]
        \\name    = "android"
        \\include = ["android/**"]
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
    );
    const ios = " on ios to agent-9";
    // It is 2001-09-09T01:46:40Z when rm runs.
    const now: i64 = 1_000_000_000;
    const cases = [_]struct { keys: []const u8, held: ?[]const u8 }{
        .{
            .keys = "assigned = \"agent-7\"\nassigned-until = 2001-09-09T01:46:41Z\n",
            .held = " to agent-7",
        },
        .{
            .keys = "assigned = \"agent-7\"\nassigned-until = 2001-09-09T01:46:40Z\n",
            .held = null,
        },
        .{
            .keys = "assigned_ios = \"agent-9\"\nassigned-until_ios = 2001-09-09T01:46:41Z\n",
            .held = ios,
        },
        .{
            .keys = "assigned_ios = \"agent-9\"\nassigned-until_ios = 2001-09-09T01:46:40Z\n",
            .held = null,
        },
        // Neither of these has expired: the time is for another assignment.
        .{
            .keys = "assigned_ios = \"agent-9\"\nassigned-until = 2000-01-01T00:00:00Z\n",
            .held = ios,
        },
        .{
            .keys = "assigned_ios = \"agent-9\"\nassigned-until_android = 2000-01-01T00:00:00Z\n",
            .held = ios,
        },
    };
    const arena = s.arena_state.allocator();
    for (cases) |case| {
        errdefer std.debug.print("keys:\n{s}", .{case.keys});
        const before = try std.mem.concat(arena, u8, &.{
            "# § 1 Keep\n\nIt MUST stay.\n\n# § 2 Share\n```toml\n",
            "platforms = [\"android\", \"ios\"]\n",
            case.keys,
            "```\nIt MUST share.\n",
        });
        try s.write("specs/a.spec.md", before);
        const o = try s.runIn("", &.{ "rm", "specs/a.spec.md § 2 Share" }, .{ .now = now });
        if (case.held) |who| {
            try testing.expectEqual(@as(u8, 1), o.code);
            const says = try std.mem.concat(arena, u8, &.{ "§ 2 Share is assigned", who });
            try sandbox.expectContains(o.stderr, says);
            try testing.expectEqualStrings(before, try s.read("specs/a.spec.md"));
        } else {
            try testing.expectEqual(@as(u8, 0), o.code);
            const kept = "# § 1 Keep\n\nIt MUST stay.\n";
            try testing.expectEqualStrings(kept, try s.read("specs/a.spec.md"));
        }
    }
}

// specrail: verifies specs/cli/rm.spec.md § 3.3 Claims
test "an assignment holds the sections above it and its spec file too" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const before =
        \\# § 1 Keep
        \\
        \\It MUST stay.
        \\
        \\# § 2 Login
        \\
        \\## § 2.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 2.2 Google
        \\```toml
        \\assigned = "agent-7"
        \\```
        \\It MUST accept Google.
        \\
    ;
    try s.write("specs/a.spec.md", before);
    for ([_][]const u8{ "specs/a.spec.md § 2 Login", "specs/a.spec.md" }) |target| {
        const o = try runRm(&s, &.{ "-r", target });
        try testing.expectEqual(@as(u8, 1), o.code);
        try sandbox.expectContains(o.stderr, "§ 2.2 Google is assigned to agent-7");
        try testing.expectEqualStrings(before, try s.read("specs/a.spec.md"));
    }
}

// specrail: verifies specs/cli/rm.spec.md § 5.1 Below the spec root
test "rm refuses paths that are absolute, climb out with .., or leave the spec root" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const refused = [_][]const u8{
        "../outside.spec.md § 1 X",
        "/outside.spec.md § 1 X",
        "src/t.spec.md § 1 X",
        "../specs",
        "/specs/auth",
        "src",
    };
    for (refused) |arg| {
        const o = try runRm(&s, &.{ "-r", arg });
        try testing.expectEqual(@as(u8, 2), o.code);
        try testing.expectEqualStrings("", o.stdout);
    }
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/rm.spec.md § 5.2 Symbolic links
test "rm refuses to write or delete through a symbolic link" {
    var outside = try sandbox.Sandbox.init();
    defer outside.deinit();
    // Removing § 1.1 Password renumbers § 1.2 Google, which this names.
    const google = "// specrail: verifies specs/auth/login.spec.md § 1.2 Google\n";
    try outside.write("linked.zig", google);
    try outside.write("kept.spec.md", "# § 1 Kept\n\nIt MUST stay.\n");
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try legacyProject(&s);
    try s.write("src/t.zig", without_password);
    const linked = try std.Io.Dir.path.join(testing.allocator, &.{ outside.root, "linked.zig" });
    defer testing.allocator.free(linked);
    try s.symlink(linked, "src/linked.zig");
    const written = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 2), written.code);
    try sandbox.expectContains(written.stderr, "src/linked.zig is a symbolic link");
    try testing.expectEqualStrings(fixture.login, try s.read(login_path));
    const kept = try std.Io.Dir.path.join(testing.allocator, &.{ outside.root, "kept.spec.md" });
    defer testing.allocator.free(kept);
    try s.symlink(kept, "specs/legacy/kept.spec.md");
    const deleted = try runRm(&s, &.{ "-r", "specs/legacy" });
    try testing.expectEqual(@as(u8, 2), deleted.code);
    try sandbox.expectContains(deleted.stderr, "specs/legacy/kept.spec.md is a symbolic link");
    try testing.expect(s.exists("specs/legacy/old.spec.md"));
    try testing.expect(outside.exists("kept.spec.md"));
}

// specrail: verifies specs/cli/rm.spec.md § 5.3 Unparseable files
test "rm refuses a spec file whose sections it cannot tell" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const broken = "## § 1 Deep\n\nIt MUST be deep.\n";
    try s.write("specs/broken.spec.md", broken);
    const section = try runRm(&s, &.{"specs/broken.spec.md § 1 Deep"});
    try testing.expectEqual(@as(u8, 1), section.code);
    try testing.expectEqualStrings(
        "specrail: specs/broken.spec.md has errors that keep rm from rewriting it:\n" ++
            "specs/broken.spec.md:1:1: error: heading level 2 does not match § 1, which has 1 " ++
            "components [heading-level-mismatch]\n" ++
            "specs/broken.spec.md:1:1: error: the first section heading is level 2; it must be " ++
            "level 1 ('#') [first-heading-not-level-1]\n",
        section.stderr,
    );
    const open = "# § 1 Open\n\n```zig\nconst a = 1;\n";
    try s.write("specs/open.spec.md", open);
    const file = try runRm(&s, &.{ "-r", "specs/open.spec.md" });
    try testing.expectEqual(@as(u8, 1), file.code);
    try sandbox.expectContains(file.stderr, "this code block is never closed");
    try testing.expectEqualStrings(broken, try s.read("specs/broken.spec.md"));
    try testing.expectEqualStrings(open, try s.read("specs/open.spec.md"));
}

// specrail: verifies specs/cli/rm.spec.md § 5.4 Failed writes
test "when a file cannot be written, rm changes nothing and cleans up" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("src/t.zig", without_password);
    // Removing § 1.1 writes the spec file it is in, then specs/other.spec.md,
    // then src/t.zig. Something already at the second temporary path makes
    // that write fail after the first is staged.
    try s.write("specs/.other.spec.md.1.specrail-tmp/blocker", "");
    const o = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "nothing was changed");
    try testing.expectEqualStrings(fixture.login, try s.read(login_path));
    try testing.expectEqualStrings(without_password, try s.read("src/t.zig"));
    try testing.expect(!s.exists("specs/auth/.login.spec.md.0.specrail-tmp"));
}

// specrail: verifies specs/cli/rm.spec.md § 5.5 Report
test "rm prints the files it wrote or deleted to stdout, and each of its errors to stderr" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try legacyProject(&s);
    const Case = struct { section: []const u8, code: u8, says: []const u8 };
    const cases = [_]Case{
        .{ .section = " § 1.1 Pasword", .code = 1, .says = "stale section § 1.1 Pasword" },
        .{ .section = " § 9 Nope", .code = 1, .says = "dangling section" },
        .{ .section = " § 1 Login", .code = 2, .says = "has sections below it; give -r" },
        .{ .section = " § 1.2 Google", .code = 1, .says = "which rm would remove" },
    };
    for (cases) |c| {
        const o = try runRm(&s, &.{try s.arena_state.allocator().print("{s}{s}", .{
            login_path,
            c.section,
        })});
        try testing.expectEqual(c.code, o.code);
        try sandbox.expectContains(o.stderr, c.says);
        try testing.expectEqualStrings("", o.stdout);
    }
    // A removal that succeeds prints its files to stdout, and nothing to
    // stderr.
    try s.write("src/t.zig", without_password);
    const ok = try runRm(&s, &.{login_path ++ " § 1.1 Password"});
    try testing.expectEqual(@as(u8, 0), ok.code);
    try testing.expectEqualStrings(
        \\specs/auth/login.spec.md
        \\specs/other.spec.md
        \\src/t.zig
        \\
    , ok.stdout);
    try testing.expectEqualStrings("", ok.stderr);
    // So does one that deletes a parent file and the spec files of its directory.
    const deleted = try runRm(&s, &.{ "-r", "specs/legacy.spec.md" });
    try testing.expectEqual(@as(u8, 0), deleted.code);
    try testing.expectEqualStrings(
        \\specs/legacy.spec.md
        \\specs/legacy/deeper/oldest.spec.md
        \\specs/legacy/old.spec.md
        \\
    , deleted.stdout);
    try testing.expectEqualStrings("", deleted.stderr);
}

// specrail: verifies specs/cli/rm.spec.md § 5.4 Failed writes
test "rm writes every file before it deletes any, so a failed write deletes nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // In a project that uses the judge, removing specs/other.spec.md also
    // takes its line out of specrail.verdicts: one write and one delete.
    try s.write("specrail.toml", judged_toml);
    const waits = "format 1\n" ++ key_4 ++ " - judged 92 specs/other.spec.md § 1 Waits\n";
    try s.write(verdicts.file_name, waits);
    try s.write("src/t.zig", "");
    const other = try s.read("specs/other.spec.md");
    // Something already at the temporary path for specrail.verdicts makes
    // that write fail.
    const blocker = ".specrail.verdicts.0.specrail-tmp";
    try s.write(blocker ++ "/blocker", "");
    const o = try runRm(&s, &.{ "-r", "specs/other.spec.md" });
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "cannot write specrail.verdicts");
    try sandbox.expectContains(o.stderr, "nothing was changed");
    try testing.expectEqualStrings("", o.stdout);
    try testing.expectEqualStrings(other, try s.read("specs/other.spec.md"));
    try testing.expectEqualStrings(waits, try s.read(verdicts.file_name));
    // With nothing in the way, the same removal writes the one and deletes
    // the other.
    try s.tmp.dir.deleteTree(testing.io, blocker);
    const done = try runRm(&s, &.{ "-r", "specs/other.spec.md" });
    try testing.expectEqual(@as(u8, 0), done.code);
    try testing.expectEqualStrings("specrail.verdicts\nspecs/other.spec.md\n", done.stdout);
    try testing.expectEqualStrings("format 1\n", try s.read(verdicts.file_name));
    try testing.expect(!s.exists("specs/other.spec.md"));
}

// specrail: verifies specs/cli.spec.md § 1.2 Usage errors
test "rm takes one section or path, and -r or --recursive" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const cases = [_][]const []const u8{
        &.{"rm"},
        &.{ "rm", "-f", "specs/other.spec.md § 1 Waits" },
        &.{ "rm", "specs/other.spec.md § 1 Waits", "specs/other.spec.md" },
    };
    for (cases) |args| {
        const o = try s.runAtRoot(args);
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, "specrail rm --help");
    }
    try expectUnchanged(&s);
}

// ---------------------------------------------------------------- fuzz tests

const check = @import("../commands/check.zig");
const fuzzing = @import("../testing/fuzzing.zig");
const project = @import("../project.zig");
const fuzzed = edit.fuzzed;

// specrail: verifies specs/format/links.spec.md § 6.5.4 rm
test "rm rewrites the section links that name a section it renumbers, and nothing else" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\# § 1 One
        \\
        \\A Bee MUST  buzz, as [specs/b.spec.md § 3 Bee](b.spec.md#-3-bee) says.
        \\An Ant MUST not: [specs/b.spec.md § 1 Ant](b.spec.md#-1-ant).
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Ant
        \\
        \\It MUST dig, unlike a Bee, [§ 3 Bee](#-3-bee).
        \\
        \\# § 2 Wasp
        \\
        \\It MUST sting.
        \\
        \\# § 3 Bee
        \\
        \\A Bee MUST buzz.
        \\
    );
    const o = try runRm(&s, &.{"specs/b.spec.md § 2 Wasp"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 One
        \\
        \\A Bee MUST  buzz, as [specs/b.spec.md § 2 Bee](b.spec.md#-2-bee) says.
        \\An Ant MUST not: [specs/b.spec.md § 1 Ant](b.spec.md#-1-ant).
        \\
    , try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        \\# § 1 Ant
        \\
        \\It MUST dig, unlike a Bee, [§ 2 Bee](#-2-bee).
        \\
        \\# § 2 Bee
        \\
        \\A Bee MUST buzz.
        \\
    , try s.read("specs/b.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.8 Targets kept
test "a target that was right before rm removes a section with the same anchor is right after" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // § 1.1 Notes and § 11 Notes make the same anchor, so the second gets a
    // suffix, until the first is gone.
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.writeAll("# § 1 One\n\n## § 1.1 Notes\n\nIt MUST note.\n\n" ++
        "## § 1.2 Other\n\nIt MUST work.\n");
    for (2..11) |n| try text.writer.print("\n# § {d} Part\n\nIt MUST work.\n", .{n});
    try text.writer.writeAll("\n# § 11 Notes\n\nIt MUST end.\n");
    try s.write("specs/b.spec.md", text.written());
    try s.write("specs/c.spec.md",
        \\# § 1 See
        \\
        \\It MUST see [specs/b.spec.md § 11 Notes](b.spec.md#-11-notes-1).
        \\It MUST read [specs/b.spec.md](b.spec.md).
        \\
    );
    const o = try runRm(&s, &.{"specs/b.spec.md § 1.1 Notes"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 See
        \\
        \\It MUST see [specs/b.spec.md § 11 Notes](b.spec.md#-11-notes).
        \\It MUST read [specs/b.spec.md](b.spec.md).
        \\
    , try s.read("specs/c.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.9 Section links block rm
test "rm refuses while a section link outside what it removes names a section in it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    try s.write("src/t.zig", "// specrail: verifies specs/a.spec.md § 1 One\ntest {}\n");
    const before = try s.read("specs/a.spec.md");
    const o = try runRm(&s, &.{"specs/a.spec.md § 2 Two"});
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "specs/a.spec.md:7:");
    try sandbox.expectContains(o.stderr, "link to § 2 Two, which rm would remove");
    try sandbox.expectContains(o.stderr, "specs/b.spec.md:7:");
    try testing.expectEqualStrings(before, try s.read("specs/a.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.10 File links block rm
test "rm refuses while a file link outside what it removes names a spec file it removes" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    const linked = "Context, see [specs/b.spec.md](b.spec.md).\n\n---\n\n" ++
        "# § 1 One\n\nIt MUST hold.\n";
    try s.write("specs/a.spec.md", linked);
    try s.write("specs/b.spec.md", "# § 1 Bee\n\nIt MUST buzz.\n");
    try s.write("src/t.zig", "// specrail: verifies specs/a.spec.md § 1 One\ntest {}\n");
    const o = try runRm(&s, &.{ "-r", "specs/b.spec.md" });
    try testing.expectEqual(@as(u8, 1), o.code);
    const says = "specs/a.spec.md:1:14: error: link to specs/b.spec.md, which rm would remove";
    try sandbox.expectContains(o.stderr, says);
    try testing.expect(s.exists("specs/b.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 9.8.4 rm
test "rm rewrites the links in reasons that name a section it renumbers" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.reasoning();
    const t = try s.read("src/t.zig");
    const wasp = "// specrail: verifies specs/b.spec.md § 1 Wasp\ntest {}\n";
    const at = std.mem.find(u8, t, wasp).?;
    const arena = s.arena_state.allocator();
    try s.write("src/t.zig", try std.mem.concat(arena, u8, &.{ t[0..at], t[at + wasp.len ..] }));
    const o = try runRm(&s, &.{"specs/b.spec.md § 1 Wasp"});
    try testing.expectEqual(@as(u8, 0), o.code);
    const bee = "\"[§ 2 Two] and [specs/b.spec.md § 1 Bee] cover it, as [specs/b.spec.md] says\"";
    try sandbox.expectContains(try s.read("specs/a.spec.md"), bee);
}

// specrail: verifies specs/format/links.spec.md § 9.10 Reasons block rm
test "rm refuses while a link in a reason outside what it removes names it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.reasoning();
    try s.write("src/t.zig", "");
    const a = try s.read("specs/a.spec.md");
    const b = try s.read("specs/b.spec.md");
    // Two is named by a reason in its own file, and by one in another.
    const section = try runRm(&s, &.{"specs/a.spec.md § 2 Two"});
    try testing.expectEqual(@as(u8, 1), section.code);
    const two = "error: link to § 2 Two, which rm would remove";
    try sandbox.expectContains(section.stderr, "specs/a.spec.md:3:13: " ++ two);
    try sandbox.expectContains(section.stderr, "specs/b.spec.md:7:19: " ++ two);
    // Its own reason, which goes with it, is no obstacle.
    try testing.expect(std.mem.find(u8, section.stderr, "specs/a.spec.md:10:") == null);
    // The whole file is named by a section link and by a file link.
    const file = try runRm(&s, &.{ "-r", "specs/b.spec.md" });
    try testing.expectEqual(@as(u8, 1), file.code);
    try sandbox.expectContains(file.stderr, "link to § 2 Bee, which rm would remove");
    try sandbox.expectContains(file.stderr, "link to specs/b.spec.md, which rm would remove");
    try testing.expectEqualStrings(a, try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(b, try s.read("specs/b.spec.md"));
}

// specrail: see specs/cli/rm.spec.md § 3.4 Nothing broken
test "check reports the headings an HTML block hides, before rm removes the block" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    // Nothing in § 2's heading can be checked while § 1's script hides it,
    // so a project where it does is no clean one that rm would break.
    try s.write("specs/a.spec.md", "# § 1 One\n```toml\nstatus = \"planned\"\n```\n\n" ++
        "It MUST hold.\n\n<script>\n\n# § 2 Use <b>bold</b>\n\nIt MUST too.\n");
    try s.write("specs/b.spec.md", "# § 1 Bee\n\nIt MUST buzz.\n");
    try s.write("src/t.zig", "// specrail: verifies specs/a.spec.md § 2 Use <b>bold</b>\n" ++
        "test {}\n// specrail: verifies specs/b.spec.md § 1 Bee\ntest {}\n");
    const before = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), before.code);
    try sandbox.expectContains(before.stdout, "specs/a.spec.md:10:1: error: this heading is " ++
        "inside the HTML block that starts on line 8");
    const o = try runRm(&s, &.{"specs/a.spec.md § 1 One"});
    try testing.expectEqual(@as(u8, 0), o.code);
    const after = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), after.code);
    try sandbox.expectContains(after.stdout, "specs/a.spec.md:1:1: error: this heading holds " ++
        "raw HTML");
}

// specrail: see specs/cli/rm.spec.md § 3.4 Nothing broken
test "check reports a setext heading that only GitLab hides, before rm removes what hides it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    // GitHub, the default, reads `<!a` as text, so it shows the heading in
    // § 2 whether § 1 is there or not.
    try s.write("specs/a.spec.md", "# § 1 One\n```toml\nstatus = \"planned\"\n```\n\n" ++
        "It MUST hold.\n<!a\n\n# § 2 Two\n\nIt MUST too.\n\nText\n---\n");
    try s.write("specs/b.spec.md", "# § 1 Bee\n\nIt MUST buzz.\n");
    try s.write("src/t.zig", "// specrail: verifies specs/a.spec.md § 2 Two\n" ++
        "test {}\n// specrail: verifies specs/b.spec.md § 1 Bee\ntest {}\n");
    const before = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), before.code);
    const says = "error: this underline makes the line above a heading";
    try sandbox.expectContains(before.stdout, "specs/a.spec.md:14:1: " ++ says);
    const o = try runRm(&s, &.{"specs/a.spec.md § 1 One"});
    try testing.expectEqual(@as(u8, 0), o.code);
    const after = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), after.code);
    try sandbox.expectContains(after.stdout, "specs/a.spec.md:6:1: " ++ says);
}

/// What check finds in `proj`.
fn analysisOf(arena: Allocator, proj: project.Project, now: i64) Allocator.Error!check.Analysis {
    return check.analyze(arena, .{
        .spec_files = proj.spec_files,
        .source_files = proj.source_files,
        .platforms = proj.config.platforms,
    }, now);
}

/// How many errors are among what check found.
fn errorCount(analysis: check.Analysis) usize {
    var count: usize = 0;
    for (analysis.diagnostics.items) |d| count += @intFromBool(d.severity == .err);
    return count;
}

/// Whether a spec file that had sections before has none after.
fn emptied(before: check.Analysis, after: check.Analysis) bool {
    for (after.specs) |f| {
        const i = before.by_path.get(f.path) orelse continue;
        if (before.specs[i].sections.len > 0 and f.sections.len == 0) return true;
    }
    return false;
}

/// Whether an HTML block or a code block hides a section heading from the
/// host, which check then reports.
fn hides(analysis: check.Analysis) bool {
    for (analysis.diagnostics.items) |d| {
        if (std.mem.startsWith(u8, d.message, "this heading is inside the ")) return true;
    }
    return false;
}

/// Removing any section, or the spec file it is in, leaves a project that
/// check passes passing, keeps every reference that named a leaf that
/// stays, and removes what rm was asked to.
fn removeAny(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try fuzzed.madeUp(smith, arena);
    const ctx = try fuzzed.context(arena);
    var e = try Editor.fromProject(ctx, "rm", before);
    const picked = (try fuzzed.pickSection(smith, arena, &e)) orelse return;
    const whole_file = smith.value(u8) < 32;
    const target = if (whole_file) picked[0..std.mem.findScalar(u8, picked, ' ').?] else picked;
    const recursive = whole_file or smith.value(bool);
    plan(&e, .{ .target = target, .recursive = recursive }) catch |err| switch (err) {
        // A refusal changes nothing; it only has to say so.
        error.Stopped => return testing.expect(e.status != 0),
        else => |other| return other,
    };
    const after = try fuzzed.applied(arena, &e);
    errdefer {
        std.debug.print("rm {s}'{s}'\n", .{ if (recursive) "-r " else "", target });
        fuzzed.show(before, after);
    }
    const was = try analysisOf(arena, before, ctx.now);
    const is = try analysisOf(arena, after, ctx.now);
    if (errorCount(was) == 0) try testing.expectEqual(@as(usize, 0), errorCount(is));
    // Nor does rm add an error to a project that has some, with two
    // exceptions. One is when it leaves a spec file with no section: text
    // before its first section, which check reports once when there is no
    // separator, then reads as context, where check can find more in it. The
    // other is when a block that opens in one section hides the headings of
    // others: without the section that opens it, check reads those headings,
    // and without the one that closes it, the block hides more of them.
    if (!emptied(was, is) and !hides(was)) {
        try testing.expect(errorCount(is) <= errorCount(was));
    }
    // Every reference that named a leaf rm kept still does; one that was
    // stale may name it now, once the leaves after the removed one move up.
    try testing.expect(is.references.len >= was.references.len);
    const titles_before = try fuzzed.titles(arena, before);
    try testing.expect((try fuzzed.titles(arena, after)).len < titles_before.len);
}

// specrail: see specs/cli/rm.spec.md § 1.1 Remove a leaf
// specrail: see specs/cli/rm.spec.md § 1.4 Whole subtree
// specrail: see specs/cli/rm.spec.md § 3.1 Names outside
// specrail: see specs/cli/rm.spec.md § 3.4 Nothing broken
test "fuzz: a section or spec file removed anywhere leaves check no worse" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, removeAny, .{ .corpus = corpus });
}

// specrail: verifies specs/cli.spec.md § 3.2.11 Command codes
test "fmt --check and rm report each problem they find under its code" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 Kept\n\nIt MUST stay.\n\n# § 2 Old\n\nIt MUST go.\n");
    // A reference, a citation, a dependency entry and a section link to
    // § 2 Old, which rm removes; each again with § 5 for § 2, which names
    // no section, but has § 2's title and file; and a link to the file.
    try s.write("src/t.zig",
        \\// specrail: verifies specs/a.spec.md § 1 Kept
        \\
        \\// specrail: verifies specs/a.spec.md § 2 Old
        \\
        \\// specrail: see specs/a.spec.md § 2 Old
        \\
        \\// specrail: verifies specs/a.spec.md § 5 Old
        \\
        \\// specrail: see specs/a.spec.md § 5 Old
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/a.spec.md § 2 Old",
        \\  "specs/a.spec.md § 5 Old",
        \\]
        \\```
        \\It MUST wait, as [specs/a.spec.md § 2 Old](a.spec.md#-2-old) says,
        \\as [specs/a.spec.md § 5 Old](a.spec.md#-5-old) says,
        \\and as [specs/a.spec.md](a.spec.md) says.
        \\
    );
    // A spec file that fmt would renumber.
    try s.write("specs/c.spec.md", "# § 2 One\n\nIt MUST work.\n");
    const checked = try s.runAtRoot(&.{ "fmt", "--check" });
    try sandbox.expectCoded(
        checked.stdout,
        .{ .where = "specs/c.spec.md:1", .code = .unformatted_file },
    );
    const section = try runRm(&s, &.{"specs/a.spec.md § 2 Old"});
    try testing.expectEqual(@as(u8, 1), section.code);
    const want = [_]sandbox.Coded{
        .{ .where = "src/t.zig:3", .code = .reference_to_removed_section },
        .{ .where = "src/t.zig:5", .code = .citation_of_removed_section },
        .{ .where = "specs/b.spec.md:4", .code = .dependency_on_removed_section },
        .{ .where = "specs/b.spec.md:8", .code = .link_to_removed_section },
        .{ .where = "src/t.zig:7", .code = .stale_reference_to_removed_section },
        .{ .where = "src/t.zig:9", .code = .stale_citation_of_removed_section },
        .{ .where = "specs/b.spec.md:5", .code = .stale_dependency_on_removed_section },
        .{ .where = "specs/b.spec.md:9", .code = .stale_link_to_removed_section },
    };
    for (want) |w| try sandbox.expectCoded(section.stderr, w);
    const file = try runRm(&s, &.{ "-r", "specs/a.spec.md" });
    try testing.expectEqual(@as(u8, 1), file.code);
    try sandbox.expectCoded(
        file.stderr,
        .{ .where = "specs/b.spec.md:10", .code = .link_to_removed_file },
    );
}
