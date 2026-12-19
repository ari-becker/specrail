//! `specrail diff`: how the specs changed since a git revision, section by
//! section. Each section of the revision is matched to at most one section
//! of the working tree by fixed rules, and every section whose address,
//! title, prose or status changed gets a line. What no rule matches is
//! reported as removed and added: diff never guesses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const cli = @import("../cli.zig");
const diag = @import("../diag.zig");
const files = @import("../files.zig");
const flavors = @import("../markdown/flavors.zig");
const git = @import("../git.zig");
const links = @import("../spec/links.zig");
const project = @import("../project.zig");
const refs = @import("../spec/refs.zig");
const spec = @import("../spec/spec.zig");

/// Help text for `specrail diff --help`.
pub const usage =
    \\Usage: specrail diff [--json] <revision> [<spec file or directory>...]
    \\
    \\Show how the specs changed since <revision>, as git names it, section by
    \\section: which sections were added or removed, retitled, moved or
    \\renumbered, reworded, or changed status. Sections are matched by fixed
    \\rules, and one that no rule matches is reported as removed or added.
    \\Given paths, report only on those spec files.
    \\
    \\Options:
    \\  --json   Print one JSON object instead of lines
    \\  --help   Show this help
    \\
;

/// Command-line options for `specrail diff`.
pub const Options = struct {
    json: bool = false,
    paths: []const []const u8 = &.{},
    revision: []const u8,
};

/// One section, as the comparison sees it.
pub const Node = struct {
    path: []const u8,
    number: []const u8,
    title: []const u8,
    /// The index of the parent section among the same side's nodes.
    parent: ?usize,
    /// The own prose, as written, without the blank lines and whitespace at
    /// its ends, its lines joined with `\n`.
    prose: []const u8,
    /// The section's own `status`, when it sets one.
    declared: ?spec.Status,
    effective: spec.Status,
};

/// A reported section: its index on each side it is on, and what changed.
pub const Change = struct {
    old: ?usize,
    new: ?usize,
    moved: bool = false,
    renumbered: bool = false,
    retitled: bool = false,
    reworded: bool = false,
    status: bool = false,
};

/// Which side of the comparison a file was read from.
pub const Side = enum {
    revision,
    working_tree,

    fn name(side: Side) []const u8 {
        return switch (side) {
            .revision => "the revision",
            .working_tree => "the working tree",
        };
    }
};

/// A spec file left out of both sides, because one side's copy has errors
/// that keep its sections from being read.
pub const Unreadable = struct {
    path: []const u8,
    side: Side,
};

/// What comparing two sets of spec files found.
pub const Outcome = struct {
    old: []const Node,
    new: []const Node,
    /// The reported sections, in the order they are printed.
    changes: []const Change,
    unreadable: []const Unreadable,
};

/// A section of the revision and one of the working tree, by index.
const Pair = struct {
    old: usize,
    new: usize,
};

/// Each section of one side matched to at most one of the other, by index.
const Matching = struct {
    old: []?usize,
    new: []?usize,

    fn pair(m: *Matching, p: Pair) void {
        m.old[p.old] = p.new;
        m.new[p.new] = p.old;
    }
};

/// The new sections with one path and title, in document order, and how
/// many of them are paired already.
const Queue = struct {
    items: std.ArrayList(usize) = .empty,
    next: usize = 0,
};

/// Rule 1: the same path and the same title, the occurrences of a title in
/// a file paired in document order.
fn sameFileAndTitle(
    arena: Allocator,
    m: *Matching,
    old: []const Node,
    new: []const Node,
) Allocator.Error!void {
    var queues: std.StringHashMapUnmanaged(Queue) = .empty;
    defer queues.deinit(arena);
    for (new, 0..) |n, i| {
        const key = try arena.print("{s}\x00{s}", .{ n.path, n.title });
        const gop = try queues.getOrPut(arena, key);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        try gop.value_ptr.items.append(arena, i);
    }
    for (old, 0..) |o, i| {
        const key = try arena.print("{s}\x00{s}", .{ o.path, o.title });
        const queue = queues.getPtr(key) orelse continue;
        if (queue.next >= queue.items.items.len) continue;
        m.pair(.{ .old = i, .new = queue.items.items[queue.next] });
        queue.next += 1;
    }
}

/// What rules 2 and 3 compare.
const Key = enum {
    prose,
    title,

    fn of(k: Key, n: Node) []const u8 {
        return switch (k) {
            .prose => n.prose,
            .title => n.title,
        };
    }
};

/// How many unmatched sections of one side have a key, and the last of them.
const Tally = struct {
    count: usize = 0,
    last: usize = 0,
};

fn tally(
    arena: Allocator,
    nodes: []const Node,
    matched: []const ?usize,
    key: Key,
) Allocator.Error!std.StringHashMapUnmanaged(Tally) {
    var out: std.StringHashMapUnmanaged(Tally) = .empty;
    errdefer out.deinit(arena);
    for (nodes, matched, 0..) |n, mate, i| {
        if (mate != null) continue;
        const k = key.of(n);
        // Sections without prose are alike in having none, which is no match.
        if (key == .prose and k.len == 0) continue;
        const gop = try out.getOrPut(arena, k);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.count += 1;
        gop.value_ptr.last = i;
    }
    return out;
}

/// Rules 2 and 3: a key that exactly one unmatched section on each side has.
/// Rule 3, by title, pairs only sections in different spec files.
fn uniquely(
    arena: Allocator,
    m: *Matching,
    old: []const Node,
    new: []const Node,
    key: Key,
) Allocator.Error!void {
    const olds = try tally(arena, old, m.old, key);
    const news = try tally(arena, new, m.new, key);
    var it = olds.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.count != 1) continue;
        const n = news.get(e.key_ptr.*) orelse continue;
        if (n.count != 1) continue;
        const o = e.value_ptr.last;
        if (key == .title and std.mem.eql(u8, old[o].path, new[n.last].path)) continue;
        m.pair(.{ .old = o, .new = n.last });
    }
}

fn matchAll(arena: Allocator, old: []const Node, new: []const Node) Allocator.Error!Matching {
    var m: Matching = .{
        .old = try arena.alloc(?usize, old.len),
        .new = try arena.alloc(?usize, new.len),
    };
    @memset(m.old, null);
    @memset(m.new, null);
    try sameFileAndTitle(arena, &m, old, new);
    try uniquely(arena, &m, old, new, .prose);
    try uniquely(arena, &m, old, new, .title);
    return m;
}

/// Whether the sections of `p` are not under a matched pair of parents: one
/// is top-level and the other not, both are top-level in different files,
/// or their parents are not each other's match.
fn isMoved(old: []const Node, new: []const Node, m: Matching, p: Pair) bool {
    const old_parent = old[p.old].parent;
    const new_parent = new[p.new].parent;
    if (old_parent == null and new_parent == null) {
        return !std.mem.eql(u8, old[p.old].path, new[p.new].path);
    }
    const op = old_parent orelse return true;
    const np = new_parent orelse return true;
    const mate = m.old[op] orelse return true;
    return mate != np;
}

/// What changed between the matched sections of `p`; null when nothing did.
fn compared(old: []const Node, new: []const Node, m: Matching, p: Pair) ?Change {
    const a = old[p.old];
    const b = new[p.new];
    var c: Change = .{ .old = p.old, .new = p.new };
    c.retitled = !std.mem.eql(u8, a.title, b.title);
    c.moved = isMoved(old, new, m, p);
    const address_changed = !std.mem.eql(u8, a.number, b.number) or
        !std.mem.eql(u8, a.path, b.path);
    c.renumbered = !c.moved and address_changed;
    c.reworded = !std.mem.eql(u8, a.prose, b.prose);
    const declared = a.declared != null or b.declared != null;
    c.status = declared and a.effective != b.effective;
    const any = c.retitled or c.moved or c.renumbered or c.reworded or c.status;
    return if (any) c else null;
}

/// A section's own prose: the lines after its heading and metadata block,
/// up to the next heading, without blank lines and whitespace at the ends,
/// and with each section link as its title and each file link as nothing,
/// as a verdict's key takes them, so that renumbering or moving what a link
/// names is no rewording.
fn proseOf(
    arena: Allocator,
    file: *const spec.SpecFile,
    s: spec.Section,
) Allocator.Error![]const u8 {
    const after_block: usize = if (s.metadata) |m| m.close_line else 0;
    const start: usize = @max(s.line, after_block);
    const end: usize = @max(start, s.own_end);
    const lines = try arena.alloc([]const u8, end - start);
    for (lines, file.lines[start..end], start + 1..) |*out, line, n| {
        out.* = try links.keyed(arena, line, file.linksOn(@intCast(n)));
    }
    const joined = try std.mem.join(arena, "\n", lines);
    return std.mem.trim(u8, joined, " \t\n");
}

/// Every section of `specs`, file by file, in document order.
fn nodesOf(arena: Allocator, specs: []const spec.SpecFile) Allocator.Error![]const Node {
    var out: std.ArrayList(Node) = .empty;
    errdefer out.deinit(arena);
    for (specs) |*file| {
        const base = out.items.len;
        for (file.sections) |s| {
            try out.append(arena, .{
                .path = file.path,
                .number = s.number,
                .title = s.title,
                .parent = if (s.parent) |p| base + p else null,
                .prose = try proseOf(arena, file, s),
                .declared = if (s.metadata) |m| m.status else null,
                .effective = s.effective,
            });
        }
    }
    return out.toOwnedSlice(arena);
}

fn parseAll(
    arena: Allocator,
    sources: []const project.SourceFile,
    flavor: flavors.Flavor,
) Allocator.Error![]spec.SpecFile {
    const out = try arena.alloc(spec.SpecFile, sources.len);
    for (sources, out) |f, *file| {
        var found: diag.List = .empty;
        defer found.deinit(arena);
        file.* = try spec.parse(arena, f.path, f.content, flavor, &found);
    }
    return out;
}

/// The paths of `specs` whose sections cannot be read, recorded as on `side`.
fn noteUnreadable(
    arena: Allocator,
    out: *std.ArrayList(Unreadable),
    specs: []const spec.SpecFile,
    side: Side,
) Allocator.Error!void {
    for (specs) |file| {
        if (file.broken) try out.append(arena, .{ .path = file.path, .side = side });
    }
}

/// `specs` without the files whose paths `unreadable` names.
fn readable(
    arena: Allocator,
    specs: []const spec.SpecFile,
    unreadable: []const Unreadable,
) Allocator.Error![]const spec.SpecFile {
    var out: std.ArrayList(spec.SpecFile) = .empty;
    errdefer out.deinit(arena);
    specs: for (specs) |file| {
        for (unreadable) |u| {
            if (std.mem.eql(u8, u.path, file.path)) continue :specs;
        }
        try out.append(arena, file);
    }
    return out.toOwnedSlice(arena);
}

/// Compares the spec files of the revision, `old_files`, with those of the
/// working tree, `new_files`, reading both in `flavor`, the Markdown flavor
/// of the project in the working tree.
pub fn compare(
    arena: Allocator,
    old_files: []const project.SourceFile,
    new_files: []const project.SourceFile,
    flavor: flavors.Flavor,
) Allocator.Error!Outcome {
    const old_specs = try parseAll(arena, old_files, flavor);
    const new_specs = try parseAll(arena, new_files, flavor);
    var unreadable: std.ArrayList(Unreadable) = .empty;
    errdefer unreadable.deinit(arena);
    try noteUnreadable(arena, &unreadable, old_specs, .revision);
    try noteUnreadable(arena, &unreadable, new_specs, .working_tree);
    const old = try nodesOf(arena, try readable(arena, old_specs, unreadable.items));
    const new = try nodesOf(arena, try readable(arena, new_specs, unreadable.items));
    const m = try matchAll(arena, old, new);
    var changes: std.ArrayList(Change) = .empty;
    errdefer changes.deinit(arena);
    for (m.old, 0..) |mate, o| {
        const n = mate orelse {
            try changes.append(arena, .{ .old = o, .new = null });
            continue;
        };
        if (compared(old, new, m, .{ .old = o, .new = n })) |c| try changes.append(arena, c);
    }
    for (m.new, 0..) |mate, n| {
        if (mate == null) try changes.append(arena, .{ .old = null, .new = n });
    }
    const sorted = try changes.toOwnedSlice(arena);
    const order: Order = .{ .old = old, .new = new };
    std.mem.sort(Change, sorted, order, Order.lessThan);
    return .{
        .old = old,
        .new = new,
        .changes = sorted,
        .unreadable = try unreadable.toOwnedSlice(arena),
    };
}

/// Sorts reported sections by the address their lines give.
const Order = struct {
    old: []const Node,
    new: []const Node,

    fn named(o: Order, c: Change) Node {
        return if (c.new) |n| o.new[n] else o.old[c.old.?];
    }

    fn lessThan(o: Order, a: Change, b: Change) bool {
        const x = o.named(a);
        const y = o.named(b);
        switch (std.mem.order(u8, x.path, y.path)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        switch (numberOrder(x.number, y.number)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        // A removed section comes first at its address.
        return a.new == null and b.new != null;
    }
};

/// Section numbers compared component by component, each as a number.
/// Components have no leading zeros, so the shorter is the smaller.
fn numberOrder(a: []const u8, b: []const u8) std.math.Order {
    var xs = std.mem.splitScalar(u8, a, '.');
    var ys = std.mem.splitScalar(u8, b, '.');
    while (xs.next()) |x| {
        const y = ys.next() orelse return .gt;
        if (x.len != y.len) return std.math.order(x.len, y.len);
        switch (std.mem.order(u8, x, y)) {
            .eq => {},
            .gt, .lt => |other| return other,
        }
    }
    return if (ys.next() == null) .eq else .lt;
}

// ---------------------------------------------------------------- output

/// Writes one line for a reported section.
fn writeLine(w: *Writer, out: Outcome, c: Change) Writer.Error!void {
    const named = if (c.new) |n| out.new[n] else out.old[c.old.?];
    try w.print("{s} {s} {s} {s}: ", .{ named.path, refs.section_sign, named.number, named.title });
    const before = if (c.old) |o| out.old[o] else {
        return w.print("added ({s})\n", .{named.effective.name()});
    };
    if (c.new == null) return w.print("removed ({s})\n", .{named.effective.name()});
    var first = true;
    const sep = struct {
        fn next(writer: *Writer, at_start: *bool) Writer.Error!void {
            if (!at_start.*) try writer.writeAll(", ");
            at_start.* = false;
        }
    }.next;
    if (c.retitled) {
        try sep(w, &first);
        try w.print("retitled from '{s}'", .{before.title});
    }
    if (c.moved) {
        try sep(w, &first);
        try w.print("moved from {s} {s} {s}", .{ before.path, refs.section_sign, before.number });
    }
    if (c.renumbered) {
        try sep(w, &first);
        try w.writeAll("renumbered from ");
        if (!std.mem.eql(u8, before.path, named.path)) try w.print("{s} ", .{before.path});
        try w.print("{s} {s}", .{ refs.section_sign, before.number });
    }
    if (c.reworded) {
        try sep(w, &first);
        try w.writeAll("reworded");
    }
    if (c.status) {
        try sep(w, &first);
        try w.print("status {s} -> {s}", .{ before.effective.name(), named.effective.name() });
    }
    try w.writeAll("\n");
}

/// Writes one side of a reported section as a JSON object.
fn writeNode(w: *Writer, n: Node) Writer.Error!void {
    try w.writeAll("{\"path\":");
    try std.json.Stringify.encodeJsonString(n.path, .{}, w);
    try w.writeAll(",\"number\":");
    try std.json.Stringify.encodeJsonString(n.number, .{}, w);
    try w.writeAll(",\"title\":");
    try std.json.Stringify.encodeJsonString(n.title, .{}, w);
    try w.print(",\"status\":\"{s}\",\"declared\":", .{n.effective.name()});
    if (n.declared) |d| try w.print("\"{s}\"}}", .{d.name()}) else try w.writeAll("null}");
}

/// The words of what changed, in the order lines give them.
fn kinds(c: Change, out: *[7][]const u8) []const []const u8 {
    var n: usize = 0;
    const flags = [_]struct { bool, []const u8 }{
        .{ c.old == null, "added" },
        .{ c.new == null, "removed" },
        .{ c.retitled, "retitled" },
        .{ c.moved, "moved" },
        .{ c.renumbered, "renumbered" },
        .{ c.reworded, "reworded" },
        .{ c.status, "status" },
    };
    for (flags) |f| {
        if (!f[0]) continue;
        out[n] = f[1];
        n += 1;
    }
    return out[0..n];
}

/// Writes one JSON object holding every reported section.
fn writeJson(w: *Writer, out: Outcome, shown: []const Change) Writer.Error!void {
    try w.writeAll("{\"sections\":[");
    for (shown, 0..) |c, i| {
        if (i > 0) try w.writeAll(",");
        var buf: [7][]const u8 = undefined;
        try w.writeAll("{\"changes\":[");
        for (kinds(c, &buf), 0..) |k, j| {
            if (j > 0) try w.writeAll(",");
            try w.print("\"{s}\"", .{k});
        }
        try w.writeAll("]");
        if (c.old) |o| {
            try w.writeAll(",\"old\":");
            try writeNode(w, out.old[o]);
        }
        if (c.new) |n| {
            try w.writeAll(",\"new\":");
            try writeNode(w, out.new[n]);
        }
        try w.writeAll("}");
    }
    try w.writeAll("]}\n");
}

// ---------------------------------------------------------------- git

/// The commit `revision` names, or null once git's reason is printed.
fn resolve(ctx: *cli.Ctx, root: []const u8, revision: []const u8) cli.Error!?[]const u8 {
    const target = try ctx.arena.print("{s}^{{commit}}", .{revision});
    const o = try git.run(ctx, root, &.{ "rev-parse", "--verify", target }, null);
    if (o.success) return o.text();
    const msg = "specrail: cannot resolve '{s}' to a commit: {s}\n";
    try ctx.stderr.print(msg, .{ revision, o.reason() });
    return null;
}

/// A file in a commit's tree: its project path and its blob.
const Blob = struct {
    path: []const u8,
    object: []const u8,
};

/// The regular files of `commit` under the project root, by project path.
fn listCommit(ctx: *cli.Ctx, root: []const u8, commit: []const u8) cli.Error!?[]const Blob {
    const o = try git.run(ctx, root, &.{ "ls-tree", "-r", "-z", commit, "--", "." }, null);
    if (!o.success) {
        try ctx.stderr.print("specrail: git ls-tree failed: {s}\n", .{o.reason()});
        return null;
    }
    var out: std.ArrayList(Blob) = .empty;
    errdefer out.deinit(ctx.arena);
    var entries = std.mem.splitScalar(u8, o.stdout, 0);
    while (entries.next()) |entry| {
        // Each entry is `<mode> <type> <object>\t<path>`.
        const tab = std.mem.findScalar(u8, entry, '\t') orelse continue;
        var fields = std.mem.splitScalar(u8, entry[0..tab], ' ');
        const mode = fields.next() orelse continue;
        _ = fields.next();
        const object = fields.next() orelse continue;
        const regular = std.mem.eql(u8, mode, "100644") or std.mem.eql(u8, mode, "100755");
        if (regular) try out.append(ctx.arena, .{ .path = entry[tab + 1 ..], .object = object });
    }
    return try out.toOwnedSlice(ctx.arena);
}

/// The spec files of `commit`, read from git objects: the files under the
/// spec root that end in `.spec.md`, without those of nested projects.
fn readCommit(
    ctx: *cli.Ctx,
    p: project.Project,
    commit: []const u8,
) cli.Error!?[]const project.SourceFile {
    const arena = ctx.arena;
    const blobs = (try listCommit(ctx, p.root, commit)) orelse return null;
    const paths = try arena.alloc([]const u8, blobs.len);
    for (blobs, paths) |b, *path| path.* = b.path;
    const listing = try files.leaveOutNested(arena, paths);
    var out: std.ArrayList(project.SourceFile) = .empty;
    errdefer out.deinit(arena);
    kept: for (listing.paths) |path| {
        if (try files.roleOf(arena, path, p.config) != .spec) continue :kept;
        const object = for (blobs) |b| {
            if (std.mem.eql(u8, b.path, path)) break b.object;
        } else continue :kept;
        const o = try git.run(ctx, p.root, &.{ "cat-file", "blob", object }, null);
        if (!o.success) {
            try ctx.stderr.print("specrail: cannot read {s}: {s}\n", .{ path, o.reason() });
            return null;
        }
        try out.append(arena, .{ .path = path, .content = o.stdout });
    }
    return try out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------- command

/// Whether `path` is the path of one of `specs`, or of a directory that
/// holds one.
fn namesAny(specs: []const project.SourceFile, path: []const u8) bool {
    for (specs) |f| {
        if (std.mem.eql(u8, f.path, path) or files.isUnder(f.path, path)) return true;
    }
    return false;
}

/// The command-line paths as project paths, each naming a spec file, or a
/// directory of them, on either side; null once a usage error is printed.
fn selection(
    ctx: *cli.Ctx,
    p: project.Project,
    old_files: []const project.SourceFile,
    paths: []const []const u8,
) cli.Error!?[]const []const u8 {
    const out = try ctx.arena.alloc([]const u8, paths.len);
    for (paths, out) |arg, *rel| {
        rel.* = (try project.projectPath(ctx.arena, ctx.cwd, p.root, arg)) orelse {
            _ = try cli.usageError(ctx, "diff", "'{s}' is outside the project", .{arg});
            return null;
        };
        if (!namesAny(old_files, rel.*) and !namesAny(p.spec_files, rel.*)) {
            const msg = "'{s}' is not a spec file or a directory of spec files on either side";
            _ = try cli.usageError(ctx, "diff", msg, .{arg});
            return null;
        }
    }
    return out;
}

/// The reported sections whose lines give an address at or under one of
/// `selected`; all of them when it is null.
fn shownOf(
    arena: Allocator,
    out: Outcome,
    selected: ?[]const []const u8,
) Allocator.Error![]const Change {
    const sel = selected orelse return out.changes;
    var shown: std.ArrayList(Change) = .empty;
    errdefer shown.deinit(arena);
    for (out.changes) |c| {
        const path = if (c.new) |n| out.new[n].path else out.old[c.old.?].path;
        selected: for (sel) |s| {
            if (!std.mem.eql(u8, path, s) and !files.isUnder(path, s)) continue :selected;
            try shown.append(arena, c);
            break :selected;
        }
    }
    return shown.toOwnedSlice(arena);
}

/// Runs `specrail diff` and returns its exit status.
pub fn run(ctx: *cli.Ctx, opts: Options) cli.Error!u8 {
    const p = (try project.open(ctx)) orelse return 2;
    const commit = (try resolve(ctx, p.root, opts.revision)) orelse return 2;
    const old_files = (try readCommit(ctx, p, commit)) orelse return 2;
    const selected: ?[]const []const u8 = if (opts.paths.len == 0)
        null
    else
        (try selection(ctx, p, old_files, opts.paths)) orelse return 2;
    const out = try compare(ctx.arena, old_files, p.spec_files, p.config.markdown_flavor);
    for (out.unreadable) |u| {
        const msg = "specrail: {s} in {s} has errors that keep its sections from being " ++
            "read; it is left out of both sides\n";
        try ctx.stderr.print(msg, .{ u.path, u.side.name() });
    }
    const shown = try shownOf(ctx.arena, out, selected);
    if (opts.json) {
        try writeJson(ctx.stdout, out, shown);
    } else for (shown) |c| try writeLine(ctx.stdout, out, c);
    return 0;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

/// The lines diff prints for the spec files `old` and `new`.
fn linesFor(
    arena: Allocator,
    old: []const project.SourceFile,
    new: []const project.SourceFile,
) ![]const u8 {
    const out = try compare(arena, old, new, .default);
    var w: Writer.Allocating = .init(arena);
    for (out.changes) |c| try writeLine(&w.writer, out, c);
    return w.written();
}

fn specA(content: []const u8) project.SourceFile {
    return .{ .path = "specs/a.spec.md", .content = content };
}

fn specB(content: []const u8) project.SourceFile {
    return .{ .path = "specs/b.spec.md", .content = content };
}

fn specC(content: []const u8) project.SourceFile {
    return .{ .path = "specs/c.spec.md", .content = content };
}

// specrail: verifies specs/cli/diff.spec.md § 2.1 Same file and title
test "diff first pairs sections by file and title, a repeated title in document order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The titles trade places and the words stay: titles pair before prose.
    const before = "# § 1 Login\n\nIt MUST log in.\n\n# § 2 Logout\n\nIt MUST log out.\n";
    const after = "# § 1 Logout\n\nIt MUST log in.\n\n# § 2 Login\n\nIt MUST log out.\n";
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 Logout: renumbered from § 2, reworded
        \\specs/a.spec.md § 2 Login: renumbered from § 1, reworded
        \\
    , try linesFor(arena, &.{specA(before)}, &.{specA(after)}));
    // The first `Same` pairs with the first, and the extra one is left over,
    // though its prose is that of the `Same` left in the working tree.
    const twice = "# § 1 Same\n\nIt MUST one.\n\n# § 2 Same\n\nIt MUST two.\n";
    const once = "# § 1 Same\n\nIt MUST two.\n";
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1 Same: reworded\nspecs/a.spec.md § 2 Same: removed (done)\n",
        try linesFor(arena, &.{specA(twice)}, &.{specA(once)}),
    );
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1 Same: reworded\nspecs/a.spec.md § 2 Same: added (done)\n",
        try linesFor(arena, &.{specA(once)}, &.{specA(twice)}),
    );
}

// specrail: verifies specs/cli/diff.spec.md § 2.2 Same prose
test "diff then pairs sections by their prose, unless it is empty or another section has it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const google = "# § 1 Google\n\nIt MUST accept Google.\n";
    const renamed = "# § 1 Google sign-in\n\nIt MUST accept Google.\n";
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1 Google sign-in: retitled from 'Google'\n",
        try linesFor(arena, &.{specA(google)}, &.{specA(renamed)}),
    );
    try testing.expectEqualStrings(
        "specs/b.spec.md § 1 Google sign-in: retitled from 'Google', " ++
            "moved from specs/a.spec.md § 1\n",
        try linesFor(arena, &.{specA(google)}, &.{specB(renamed)}),
    );
    // A retitled parent has no prose of its own, so it pairs with nothing.
    const parent = "# § 1 Parent\n## § 1.1 Leaf\n\nIt MUST work.\n";
    const other = "# § 1 Other\n## § 1.1 Leaf\n\nIt MUST work.\n";
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 Parent: removed (done)
        \\specs/a.spec.md § 1 Other: added (done)
        \\specs/a.spec.md § 1.1 Leaf: moved from specs/a.spec.md § 1.1
        \\
    , try linesFor(arena, &.{specA(parent)}, &.{specA(other)}));
    // Two retitled sections with the same prose pair with nothing.
    const alike = "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST work.\n";
    const retitled = "# § 1 Uno\n\nIt MUST work.\n\n# § 2 Dos\n\nIt MUST work.\n";
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 One: removed (done)
        \\specs/a.spec.md § 1 Uno: added (done)
        \\specs/a.spec.md § 2 Two: removed (done)
        \\specs/a.spec.md § 2 Dos: added (done)
        \\
    , try linesFor(arena, &.{specA(alike)}, &.{specA(retitled)}));
}

// specrail: verifies specs/cli/diff.spec.md § 2.3 Same title elsewhere
test "diff then pairs sections of different files by a title no other unmatched section has" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Moved to another file, and reworded on the way.
    const create = "# § 1 Create\n\nIt MUST create a session.\n";
    const once = "# § 1 Create\n\nIt MUST create a session, once per login.\n";
    try testing.expectEqualStrings(
        "specs/b.spec.md § 1 Create: moved from specs/a.spec.md § 1, reworded\n",
        try linesFor(arena, &.{specA(create)}, &.{specB(once)}),
    );
    // Two sections in the working tree have the title, so neither pairs.
    const twice = "# § 1 Create\n\nIt MUST create a session, twice per login.\n";
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 Create: removed (done)
        \\specs/b.spec.md § 1 Create: added (done)
        \\specs/c.spec.md § 1 Create: added (done)
        \\
    , try linesFor(arena, &.{specA(create)}, &.{ specB(once), specC(twice) }));
}

// specrail: verifies specs/cli/diff.spec.md § 2.4 Unmatched sections
test "diff reports a section that no rule paired as removed or added, with its effective status" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const before =
        \\# § 1 Login
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Passkeys
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\It MUST accept passkeys.
        \\
        \\## § 1.3 Remember me
        \\
        \\It MUST remember the user.
        \\
    ;
    // § 2.1 Expire sets no status, and inherits § 2's.
    const after =
        \\# § 1 Login
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\# § 2 Sessions
        \\```toml
        \\status = "in-progress"
        \\```
        \\
        \\## § 2.1 Expire
        \\
        \\It MUST expire sessions.
        \\
    ;
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1.2 Passkeys: removed (planned)
        \\specs/a.spec.md § 1.3 Remember me: removed (done)
        \\specs/a.spec.md § 2 Sessions: added (in-progress)
        \\specs/a.spec.md § 2.1 Expire: added (in-progress)
        \\
    , try linesFor(arena_state.allocator(), &.{specA(before)}, &.{specA(after)}));
}

// specrail: verifies specs/cli/diff.spec.md § 3.1 Retitled
test "diff reports a pair whose titles differ as retitled, with the old title" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = "# § 1 Login\n\n## § 1.1 Google\n\nIt MUST accept Google.\n";
    const after = "# § 1 Login\n\n## § 1.1 Google sign-in\n\nIt MUST accept Google.\n";
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1.1 Google sign-in: retitled from 'Google'\n",
        try linesFor(arena, &.{specA(before)}, &.{specA(after)}),
    );
    // Back the other way, the old title is the longer one.
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1.1 Google: retitled from 'Google sign-in'\n",
        try linesFor(arena, &.{specA(after)}, &.{specA(before)}),
    );
}

// specrail: verifies specs/cli/diff.spec.md § 3.2 Moved
test "diff reports a pair as moved when its parents are not a pair, so a subtree moves at its top" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Logout's old parent, § 2 Sessions, is paired with itself, not with § 1 Login.
    const under_sessions = "# § 1 Login\n\n## § 1.1 Password\n\nIt MUST accept a password.\n\n" ++
        "# § 2 Sessions\n\n## § 2.1 Expire\n\nIt MUST expire.\n\n" ++
        "## § 2.2 Logout\n\nIt MUST log out.\n";
    const under_login = "# § 1 Login\n\n## § 1.1 Password\n\nIt MUST accept a password.\n\n" ++
        "## § 1.2 Logout\n\nIt MUST log out.\n\n" ++
        "# § 2 Sessions\n\n## § 2.1 Expire\n\nIt MUST expire.\n";
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1.2 Logout: moved from specs/a.spec.md § 2.2\n",
        try linesFor(arena, &.{specA(under_sessions)}, &.{specA(under_login)}),
    );
    // Only one of the two has a parent, either way round.
    const top = "# § 1 Login\n\nIt MUST log in.\n\n# § 2 Logout\n\nIt MUST log out.\n";
    const child = "# § 1 Login\n\nIt MUST log in.\n\n## § 1.1 Logout\n\nIt MUST log out.\n";
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1.1 Logout: moved from specs/a.spec.md § 2\n",
        try linesFor(arena, &.{specA(top)}, &.{specA(child)}),
    );
    try testing.expectEqualStrings(
        "specs/a.spec.md § 2 Logout: moved from specs/a.spec.md § 1.1\n",
        try linesFor(arena, &.{specA(child)}, &.{specA(top)}),
    );
    // Neither has a parent and the files differ; what moved with § 2 is not moved.
    const old_a = "# § 1 Login\n\nIt MUST log in.\n\n" ++
        "# § 2 Sessions\n\n## § 2.1 Expire\n\nIt MUST expire.\n";
    const new_b = "# § 1 Sessions\n\n## § 1.1 Expire\n\nIt MUST expire.\n";
    const new_a = "# § 1 Login\n\nIt MUST log in.\n";
    try testing.expectEqualStrings(
        \\specs/b.spec.md § 1 Sessions: moved from specs/a.spec.md § 2
        \\specs/b.spec.md § 1.1 Expire: renumbered from specs/a.spec.md § 2.1
        \\
    , try linesFor(arena, &.{specA(old_a)}, &.{ specA(new_a), specB(new_b) }));
}

/// The spec files before and after `§ 2 Sessions` moves, with its subtree,
/// from specs/a.spec.md to specs/b.spec.md, where it keeps its number.
const sessions_moved = struct {
    const old_a =
        \\# § 1 Login
        \\
        \\It MUST log in.
        \\
        \\# § 2 Sessions
        \\
        \\## § 2.1 Create
        \\
        \\It MUST create a session.
        \\
        \\## § 2.2 Expire
        \\
        \\It MUST expire a session.
        \\
    ;
    const new_b =
        \\# § 1 Audit
        \\
        \\It MUST audit.
        \\
        \\# § 2 Sessions
        \\
        \\## § 2.1 Create
        \\
        \\It MUST create a session, once per login.
        \\
        \\## § 2.2 Expire
        \\
        \\It MUST expire a session.
        \\
    ;
    const audit = "# § 1 Audit\n\nIt MUST audit.\n";
    const old = [_]project.SourceFile{ specA(old_a), specB(audit) };
    const new = [_]project.SourceFile{ specA("# § 1 Login\n\nIt MUST log in.\n"), specB(new_b) };
};

// specrail: verifies specs/cli/diff.spec.md § 3.3 Renumbered
test "diff reports a pair that did not move but changed number or file as renumbered" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A section inserted first renumbers what follows it, and the children of that.
    const before = "# § 1 Login\n\n## § 1.1 Password\n\nIt MUST accept a password.\n\n" ++
        "# § 2 Logout\n\nIt MUST log out.\n";
    const after = "# § 1 Signup\n\nIt MUST sign up.\n\n# § 2 Login\n\n" ++
        "## § 2.1 Password\n\nIt MUST accept a password.\n\n# § 3 Logout\n\nIt MUST log out.\n";
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 Signup: added (done)
        \\specs/a.spec.md § 2 Login: renumbered from § 1
        \\specs/a.spec.md § 2.1 Password: renumbered from § 1.1
        \\specs/a.spec.md § 3 Logout: renumbered from § 2
        \\
    , try linesFor(arena, &.{specA(before)}, &.{specA(after)}));
    // § 2 Sessions moves to specs/b.spec.md and keeps its number; its children
    // change file only, and are renumbered from their old path.
    try testing.expectEqualStrings(
        \\specs/b.spec.md § 2 Sessions: moved from specs/a.spec.md § 2
        \\specs/b.spec.md § 2.1 Create: renumbered from specs/a.spec.md § 2.1, reworded
        \\specs/b.spec.md § 2.2 Expire: renumbered from specs/a.spec.md § 2.2
        \\
    , try linesFor(arena, &sessions_moved.old, &sessions_moved.new));
}

// specrail: verifies specs/cli/diff.spec.md § 3.4 Reworded
test "diff reports a pair whose own prose differs as reworded, a rewritten citation included" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const short = "# § 1 Password\n\nIt MUST accept a password.\n";
    const long = "# § 1 Password\n\nIt MUST accept a password of eight characters or more.\n";
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1 Password: reworded\n",
        try linesFor(arena, &.{specA(short)}, &.{specA(long)}),
    );
    // A section inserted before Keep renumbers it, and fmt rewrites its citation.
    const cite = "# § 1 Cites\n\nIt MUST cite.\n- specrail: see specs/a.spec.md § {d} Keep\n";
    const keep = "# § 1 Keep\n\nIt MUST keep.\n";
    const inserted = "# § 1 New\n\nIt MUST be new.\n\n# § 2 Keep\n\nIt MUST keep.\n";
    const old = [_]project.SourceFile{ specA(keep), specB(try arena.print(cite, .{1})) };
    const new = [_]project.SourceFile{ specA(inserted), specB(try arena.print(cite, .{2})) };
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 New: added (done)
        \\specs/a.spec.md § 2 Keep: renumbered from § 1
        \\specs/b.spec.md § 1 Cites: reworded
        \\
    , try linesFor(arena, &old, &new));
}

// specrail: verifies specs/cli/diff.spec.md § 3.6 Several changes
test "diff reports all the changes of a pair on its one line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // § 2 Old is retitled, renumbered and planned; § 3 Keep moves to
    // specs/b.spec.md, reworded and planned.
    const old_a = "# § 1 Intro\n\nIt MUST start.\n\n# § 2 Old\n\nIt MUST work.\n\n" ++
        "# § 3 Keep\n\nIt MUST keep sessions.\n";
    const new_a = "# § 1 New\n```toml\nstatus = \"planned\"\n```\n\nIt MUST work.\n";
    const new_b = "# § 1 Keep\n```toml\nstatus = \"planned\"\n```\n\n" ++
        "It MUST keep sessions for a day.\n";
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 Intro: removed (done)
        \\specs/a.spec.md § 1 New: retitled from 'Old', renumbered from § 2, status done -> planned
        \\specs/b.spec.md § 1 Keep: moved from specs/a.spec.md § 3, reworded, status done -> planned
        \\
    , try linesFor(arena, &.{specA(old_a)}, &.{ specA(new_a), specB(new_b) }));
    // § 2.1 Create is renumbered and reworded.
    try testing.expectEqualStrings(
        \\specs/b.spec.md § 2 Sessions: moved from specs/a.spec.md § 2
        \\specs/b.spec.md § 2.1 Create: renumbered from specs/a.spec.md § 2.1, reworded
        \\specs/b.spec.md § 2.2 Expire: renumbered from specs/a.spec.md § 2.2
        \\
    , try linesFor(arena, &sessions_moved.old, &sessions_moved.new));
}

// specrail: verifies specs/cli/diff.spec.md § 4.2 Order
test "diff sorts its lines by path, then by number a component at a time, a removal first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var before: std.ArrayList(u8) = .empty;
    var after: std.ArrayList(u8) = .empty;
    try after.appendSlice(arena, "# § 1 New\n\nIt MUST be new.\n\n");
    for (1..11) |n| {
        try before.print(arena, "# § {d} S{d}\n\nIt MUST do {d}.\n\n", .{ n, n, n });
        try after.print(arena, "# § {d} S{d}\n\nIt MUST do {d}.\n\n", .{ n + 1, n, n });
    }
    const cite = "# § 1 Cites\n\nIt MUST cite.\n- specrail: see specs/a.spec.md § {d} S3\n";
    const old = [_]project.SourceFile{ specA(before.items), specB(try arena.print(cite, .{3})) };
    const new = [_]project.SourceFile{ specA(after.items), specB(try arena.print(cite, .{4})) };
    // Lines go by path, and then by number, so § 10 and § 11 come after § 9.
    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(arena, "specs/a.spec.md § 1 New: added (done)\n");
    for (1..11) |n| {
        const line = "specs/a.spec.md § {d} S{d}: renumbered from § {d}\n";
        try want.print(arena, line, .{ n + 1, n, n });
    }
    try want.appendSlice(arena, "specs/b.spec.md § 1 Cites: reworded\n");
    try testing.expectEqualStrings(want.items, try linesFor(arena, &old, &new));
    // The removed § 2 Two comes before § 2 One, which now has its address.
    const one_two = "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST work.\n";
    const zero_one = "# § 1 Zero\n\nIt MUST be first.\n\n# § 2 One\n\nIt MUST work.\n";
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 Zero: added (done)
        \\specs/a.spec.md § 2 Two: removed (done)
        \\specs/a.spec.md § 2 One: renumbered from § 1
        \\
    , try linesFor(arena, &.{specA(one_two)}, &.{specA(zero_one)}));
}

// specrail: verifies specs/cli/diff.spec.md § 3.4 Reworded
test "a change to a metadata block alone is not a rewording" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const before =
        \\# § 1 Login
        \\
        \\It MUST log in.
        \\
        \\# § 2 Logout
        \\```toml
        \\x-owner = "auth"
        \\```
        \\
        \\It MUST log out.
        \\
    ;
    // The same prose: § 1 gains a metadata block, and § 2's block changes.
    const after =
        \\# § 1 Login
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\It MUST log in.
        \\
        \\# § 2 Logout
        \\```toml
        \\x-owner = "sessions"
        \\```
        \\
        \\It MUST log out.
        \\
    ;
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1 Login: status done -> planned\n",
        try linesFor(arena_state.allocator(), &.{specA(before)}, &.{specA(after)}),
    );
}

// specrail: verifies specs/cli/diff.spec.md § 3.5 Status changed
test "a status set on a parent is reported for it alone, not for the sections that inherit it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\# § 1 Login
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Google
        \\
        \\It MUST accept Google.
        \\
    ;
    // Only § 1 sets a status; § 1.1 and § 1.2 set none, and inherit it.
    const after =
        \\# § 1 Login
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Google
        \\
        \\It MUST accept Google.
        \\
    ;
    const out = try compare(arena, &.{specA(before)}, &.{specA(after)}, .default);
    for (out.old[1..], out.new[1..]) |was, now| {
        try testing.expectEqual(spec.Status.done, was.effective);
        try testing.expectEqual(spec.Status.planned, now.effective);
    }
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1 Login: status done -> planned\n",
        try linesFor(arena, &.{specA(before)}, &.{specA(after)}),
    );
    // Dropping the status that § 1 set is a change too, though only the old side sets it.
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1 Login: status planned -> done\n",
        try linesFor(arena, &.{specA(after)}, &.{specA(before)}),
    );
}

// specrail: verifies specs/cli/diff.spec.md § 4.1 Change lines
test "each change is written in its own form, and a line gives its changes in a fixed order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const old_a =
        \\# § 1 Intro
        \\
        \\It MUST start.
        \\
        \\# § 2 Old
        \\
        \\It MUST work.
        \\
        \\# § 3 Keep
        \\
        \\It MUST keep sessions.
        \\
        \\## § 3.1 Expire
        \\
        \\It MUST expire sessions.
        \\
        \\# § 4 Logout
        \\
        \\It MUST log out.
        \\
    ;
    const new_a = "# § 1 New\n```toml\nstatus = \"planned\"\n```\n\nIt MUST work.\n";
    const new_b =
        \\# § 1 Keep
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\It MUST keep sessions for a day.
        \\
        \\## § 1.1 Expire
        \\
        \\It MUST expire sessions at midnight.
        \\
        \\# § 2 Off
        \\
        \\It MUST log out.
        \\
        \\# § 3 Audit
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\It MUST audit.
        \\
    ;
    const old = [_]project.SourceFile{specA(old_a)};
    const new = [_]project.SourceFile{ specA(new_a), specB(new_b) };
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 Intro: removed (done)
        \\specs/a.spec.md § 1 New: retitled from 'Old', renumbered from § 2, status done -> planned
        \\specs/b.spec.md § 1 Keep: moved from specs/a.spec.md § 3, reworded, status done -> planned
        \\specs/b.spec.md § 1.1 Expire: renumbered from specs/a.spec.md § 3.1, reworded
        \\specs/b.spec.md § 2 Off: retitled from 'Logout', moved from specs/a.spec.md § 4
        \\specs/b.spec.md § 3 Audit: added (planned)
        \\
    , try linesFor(arena_state.allocator(), &old, &new));
}

// specrail: verifies specs/cli/diff.spec.md § 4.1 Change lines
test "diff prints a line to stdout for each section it reports, by its address now or before" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 Login\n\nIt MUST log in.\n\n" ++
        "# § 2 Logout\n\nIt MUST log out.\n\n# § 3 Expire\n\nIt MUST expire.\n\n" ++
        "# § 4 Same\n\nIt MUST stay.\n");
    try s.commitAll("specs");
    // § 1 Login is gone, § 2 Logout is § 1 Sign out, § 2 Audit is new, and
    // § 3 Expire says more.
    try s.write("specs/a.spec.md", "# § 1 Sign out\n\nIt MUST log out.\n\n" ++
        "# § 2 Audit\n\nIt MUST audit.\n\n# § 3 Expire\n\nIt MUST expire at midnight.\n\n" ++
        "# § 4 Same\n\nIt MUST stay.\n");
    const o = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 Login: removed (done)
        \\specs/a.spec.md § 1 Sign out: retitled from 'Logout', renumbered from § 2
        \\specs/a.spec.md § 2 Audit: added (done)
        \\specs/a.spec.md § 3 Expire: reworded
        \\
    , o.stdout);
    try testing.expectEqualStrings("", o.stderr);
}

// specrail: verifies specs/cli/diff.spec.md § 1.4 Unparseable files
test "a spec file whose sections cannot be read on either side is left out of both" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = "## § 1 Deep\n\nIt MUST work.\n";
    const fine = "# § 1 Fine\n\nIt MUST work.\n";
    const old = [_]project.SourceFile{ specA(fine), specB(fine) };
    const new = [_]project.SourceFile{ specA(deep), specB("# § 1 Changed\n") };
    const out = try compare(arena, &old, &new, .default);
    try testing.expectEqual(@as(usize, 1), out.unreadable.len);
    try testing.expectEqualStrings("specs/a.spec.md", out.unreadable[0].path);
    try testing.expectEqual(Side.working_tree, out.unreadable[0].side);
    for (out.changes) |c| {
        const path = if (c.new) |n| out.new[n].path else out.old[c.old.?].path;
        try testing.expectEqualStrings("specs/b.spec.md", path);
    }
}

/// A committed project: a spec file with sections, one with a planned
/// section, and a nested project whose specs are not this project's.
fn committedProject(s: *sandbox.Sandbox) !void {
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST work.\n");
    const later = "# § 1 Later\n```toml\nstatus = \"planned\"\n```\n\nIt MUST wait.\n";
    try s.write("specs/b.spec.md", later);
    try s.write("specs/vendor/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/vendor/specs/v.spec.md", "# § 1 Vendored\n\nIt MUST work.\n");
    try s.commitAll("specs");
}

// specrail: verifies specs/cli/diff.spec.md § 1.1 Revision
test "diff compares the commit a revision resolves to with the working tree" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try committedProject(&s);
    try s.git(&.{ "git", "tag", "first" });
    try s.write("specs/a.spec.md", "# § 1 First\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST work.\n");
    try s.commitAll("retitle");
    // Not committed: the working tree's side has no specs/b.spec.md.
    try s.tmp.dir.deleteFile(testing.io, "specs/b.spec.md");
    const head = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqual(@as(u8, 0), head.code);
    try testing.expectEqualStrings("specs/b.spec.md § 1 Later: removed (planned)\n", head.stdout);
    const parent = try s.runAtRoot(&.{ "diff", "HEAD~1" });
    try testing.expectEqual(@as(u8, 0), parent.code);
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 First: retitled from 'One'
        \\specs/b.spec.md § 1 Later: removed (planned)
        \\
    , parent.stdout);
    const tag = try s.runAtRoot(&.{ "diff", "first" });
    try testing.expectEqual(@as(u8, 0), tag.code);
    try testing.expectEqualStrings(parent.stdout, tag.stdout);
    // Git cannot resolve these to a commit, and diff passes on git's reason.
    const Case = struct { revision: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{ .revision = "no-such-branch", .says = "cannot resolve 'no-such-branch' to a commit: " },
        .{ .revision = "HEAD^{tree}", .says = "cannot resolve 'HEAD^{tree}' to a commit: " },
    };
    for (cases) |c| {
        const o = try s.runAtRoot(&.{ "diff", c.revision });
        try testing.expectEqual(@as(u8, 2), o.code);
        try testing.expectEqualStrings("", o.stdout);
        try sandbox.expectContains(o.stderr, c.says);
        try sandbox.expectContains(o.stderr, "fatal: Needed a single revision");
    }
}

// specrail: verifies specs/cli/diff.spec.md § 1.3 The revision's spec files
test "diff reads the commit's spec files under the spec root from git, without nested projects" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // specs/vendor/ is a nested project, with a specrail.toml of its own.
    try committedProject(&s);
    try s.write("docs/outside.spec.md", "# § 1 Outside\n\nIt MUST work.\n");
    try s.write("specs/notes.md", "# § 1 Notes\n\nIt MUST work.\n");
    try s.commitAll("not specs");
    try s.tmp.dir.deleteFile(testing.io, "specs/b.spec.md");
    const ignored = [_][]const u8{
        "specs/vendor/specs/v.spec.md",
        "docs/outside.spec.md",
        "specs/notes.md",
    };
    for (ignored) |path| try s.write(path, "# § 1 Changed\n\nIt MUST change.\n");
    const status = try s.gitOutput(&.{ "git", "status", "--porcelain" });
    const o = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("specs/b.spec.md § 1 Later: removed (planned)\n", o.stdout);
    // Nothing was checked out: the working tree and the index are as they were.
    try testing.expectEqualStrings(status, try s.gitOutput(&.{ "git", "status", "--porcelain" }));
    try testing.expect(!s.exists("specs/b.spec.md"));
    // The working tree's specrail.toml names the spec root on both sides,
    // though the commit's still names specs/.
    try s.write("specrail.toml", "spec_root = \"docs\"\n");
    const docs = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqual(@as(u8, 0), docs.code);
    try testing.expectEqualStrings(
        \\docs/outside.spec.md § 1 Outside: removed (done)
        \\docs/outside.spec.md § 1 Changed: added (done)
        \\
    , docs.stdout);
}

// specrail: verifies specs/cli/diff.spec.md § 4.4 Exit status
test "diff exits 0 when it compared the two sides, whether or not anything changed" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try committedProject(&s);
    // Nothing changed since the commit: diff still compared the two sides.
    const same = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqual(@as(u8, 0), same.code);
    try testing.expectEqualStrings("", same.stdout);
    try testing.expectEqualStrings("", same.stderr);
    // A section removed since the commit: the comparison finds a change.
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    const changed = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqual(@as(u8, 0), changed.code);
    try testing.expectEqualStrings("specs/a.spec.md § 2 Two: removed (done)\n", changed.stdout);
    try testing.expectEqualStrings("", changed.stderr);
}

// specrail: verifies specs/cli/diff.spec.md § 4.4 Exit status
test "diff prints each of its errors to stderr, and nothing to stdout" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try committedProject(&s);
    const Case = struct { args: []const []const u8, says: []const u8 };
    const cases = [_]Case{
        .{
            .args = &.{ "diff", "no-such-branch" },
            .says = "cannot resolve 'no-such-branch' to a commit",
        },
        .{
            .args = &.{ "diff", "HEAD", "specs/none.spec.md" },
            .says = "not a spec file or a directory of spec files",
        },
    };
    for (cases) |c| {
        const o = try s.runAtRoot(c.args);
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, c.says);
        try testing.expectEqualStrings("", o.stdout);
    }
}

// specrail: verifies specs/cli/diff.spec.md § 1.2 Selected specs
test "given paths, diff reports only the sections at or under them, by the address on each line" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try committedProject(&s);
    // specs/b.spec.md is gone, and § 2 Two moves from specs/a.spec.md to specs/c/.
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.tmp.dir.deleteFile(testing.io, "specs/b.spec.md");
    try s.write("specs/c/two.spec.md", "# § 1 Two\n\nIt MUST work.\n");
    const all = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqualStrings(
        \\specs/b.spec.md § 1 Later: removed (planned)
        \\specs/c/two.spec.md § 1 Two: moved from specs/a.spec.md § 2
        \\
    , all.stdout);
    const Case = struct { paths: []const []const u8, says: []const u8 };
    const cases = [_]Case{
        // The line of a moved section gives its address in the working tree.
        .{ .paths = &.{"specs/a.spec.md"}, .says = "" },
        .{
            .paths = &.{"specs/c"},
            .says = "specs/c/two.spec.md § 1 Two: moved from specs/a.spec.md § 2\n",
        },
        // specs/b.spec.md is a spec file in the commit only.
        .{
            .paths = &.{"specs/b.spec.md"},
            .says = "specs/b.spec.md § 1 Later: removed (planned)\n",
        },
        .{ .paths = &.{ "specs/b.spec.md", "specs/c/" }, .says = all.stdout },
    };
    for (cases) |c| {
        const command: []const []const u8 = &.{ "diff", "HEAD" };
        const argv = try std.mem.concat(testing.allocator, []const u8, &.{ command, c.paths });
        defer testing.allocator.free(argv);
        const o = try s.runAtRoot(argv);
        try testing.expectEqual(@as(u8, 0), o.code);
        try testing.expectEqualStrings(c.says, o.stdout);
    }
    const whole = try s.runIn("specs", &.{ "diff", "HEAD", "." }, .{});
    try testing.expectEqualStrings(all.stdout, whole.stdout);
    const nothing = try s.runAtRoot(&.{ "diff", "HEAD", "specs/none.spec.md" });
    try testing.expectEqual(@as(u8, 2), nothing.code);
    try sandbox.expectContains(nothing.stderr, "not a spec file or a directory of spec files");
}

// specrail: verifies specs/cli/diff.spec.md § 4.3 JSON output
test "with --json, diff prints one JSON object of the sections, in the order of its lines" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try committedProject(&s);
    // § 2 Two sets a status of its own, and § 1.1 Wait inherits that of § 1 Soon.
    try s.write("specs/a.spec.md", "# § 1 First\n\nIt MUST work.\n\n" ++
        "# § 2 Two\n```toml\nstatus = \"planned\"\n```\n\nIt MUST work soon.\n");
    try s.tmp.dir.deleteFile(testing.io, "specs/b.spec.md");
    try s.write("specs/c.spec.md", "# § 1 Soon\n```toml\nstatus = \"planned\"\n```\n" ++
        "## § 1.1 Wait\n\nIt MUST arrive later.\n");
    const lines = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 First: retitled from 'One'
        \\specs/a.spec.md § 2 Two: reworded, status done -> planned
        \\specs/b.spec.md § 1 Later: removed (planned)
        \\specs/c.spec.md § 1 Soon: added (planned)
        \\specs/c.spec.md § 1.1 Wait: added (planned)
        \\
    , lines.stdout);
    const json = try s.runAtRoot(&.{ "diff", "--json", "HEAD" });
    try testing.expectEqual(@as(u8, 0), json.code);
    // The object is printed on one line; here, each section is on a line of its own.
    const want =
        \\{"sections":[
        \\{"changes":["retitled"],"old":{"path":"specs/a.spec.md","number":"1","title":"One","status":"done","declared":null},"new":{"path":"specs/a.spec.md","number":"1","title":"First","status":"done","declared":null}},
        \\{"changes":["reworded","status"],"old":{"path":"specs/a.spec.md","number":"2","title":"Two","status":"done","declared":null},"new":{"path":"specs/a.spec.md","number":"2","title":"Two","status":"planned","declared":"planned"}},
        \\{"changes":["removed"],"old":{"path":"specs/b.spec.md","number":"1","title":"Later","status":"planned","declared":"planned"}},
        \\{"changes":["added"],"new":{"path":"specs/c.spec.md","number":"1","title":"Soon","status":"planned","declared":"planned"}},
        \\{"changes":["added"],"new":{"path":"specs/c.spec.md","number":"1.1","title":"Wait","status":"planned","declared":null}}
        \\]}
        \\
    ;
    const one_line = try std.mem.replaceOwned(u8, testing.allocator, want, "\n", "");
    defer testing.allocator.free(one_line);
    try testing.expectEqualStrings(one_line, std.mem.trimEnd(u8, json.stdout, "\n"));
    try testing.expect(std.mem.endsWith(u8, json.stdout, "]}\n"));
}

// specrail: verifies specs/cli/diff.spec.md § 1.4 Unparseable files
test "diff says which file it left out, and on which side" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try committedProject(&s);
    try s.write("specs/a.spec.md", "## § 1 Deep\n\nIt MUST work.\n");
    const o = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("", o.stdout);
    try sandbox.expectContains(o.stderr, "specs/a.spec.md in the working tree has errors");
}

// specrail: verifies specs/cli/diff.spec.md § 1.4 Unparseable files
test "a file that diff cannot read on one side gets a line on stderr, and the rest is compared" {
    const unreadable = [_][]const u8{
        // Without a level 1 heading above it, the section fits in no tree.
        "## § 1 Deep\n\nIt MUST work.\n",
        // The metadata block is not TOML.
        "# § 1 Deep\n```toml\nstatus = \n```\n\nIt MUST work.\n",
    };
    const fine = "# § 1 Fine\n\nIt MUST work.\n";
    const left_out = " has errors that keep its sections from being read; it is left out of " ++
        "both sides\n";
    for (unreadable) |broken| {
        var s = try sandbox.Sandbox.init();
        defer s.deinit();
        try s.write("specrail.toml", "spec_root = \"specs\"\n");
        try s.write("specs/a.spec.md", fine);
        try s.write("specs/b.spec.md", "# § 1 Bee\n\nIt MUST buzz.\n");
        try s.commitAll("a.spec.md is fine");
        try s.write("specs/a.spec.md", broken);
        try s.write("specs/b.spec.md", "# § 1 Wasp\n\nIt MUST buzz.\n");
        const now = try s.runAtRoot(&.{ "diff", "HEAD" });
        try testing.expectEqual(@as(u8, 0), now.code);
        try testing.expectEqualStrings(
            "specrail: specs/a.spec.md in the working tree" ++ left_out,
            now.stderr,
        );
        // Not a word of § 1 Fine, which the revision has.
        try testing.expectEqualStrings(
            "specs/b.spec.md § 1 Wasp: retitled from 'Bee'\n",
            now.stdout,
        );
        // The other way around, the revision has the file that cannot be read.
        try s.commitAll("a.spec.md is broken");
        try s.write("specs/a.spec.md", fine);
        try s.write("specs/b.spec.md", "# § 1 Bee\n\nIt MUST buzz.\n");
        const then = try s.runAtRoot(&.{ "diff", "HEAD" });
        try testing.expectEqual(@as(u8, 0), then.code);
        try testing.expectEqualStrings(
            "specrail: specs/a.spec.md in the revision" ++ left_out,
            then.stderr,
        );
        try testing.expectEqualStrings(
            "specs/b.spec.md § 1 Bee: retitled from 'Wasp'\n",
            then.stdout,
        );
    }
}

// specrail: verifies specs/cli/diff.spec.md § 1.4 Unparseable files
test "diff does not report errors that leave the revision's sections readable" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // A leaf that states no requirement is an error, but its section reads.
    try s.write("specs/a.spec.md", "# § 1 Vague\n\nIt works.\n");
    try s.commitAll("specs");
    try s.write("specs/a.spec.md", "# § 1 Vague\n\nIt MUST work.\n");
    const o = try s.runAtRoot(&.{ "diff", "HEAD" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("specs/a.spec.md § 1 Vague: reworded\n", o.stdout);
    try testing.expectEqualStrings("", o.stderr);
}

// ---------------------------------------------------------------- fuzz tests

const fmt = @import("../refactor/fmt.zig");
const fuzzing = @import("../testing/fuzzing.zig");

/// `prose` without the lines that are citations.
fn withoutCitations(arena: Allocator, prose: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var lines = std.mem.splitScalar(u8, prose, '\n');
    while (lines.next()) |l| {
        const found = refs.scanLine(l);
        if (found != null and found.?.kind == .citation) continue;
        try out.appendSlice(arena, l);
        try out.append(arena, '\n');
    }
    return out.items;
}

/// A project compared with itself shows nothing, and compared with what fmt
/// makes of it, nothing but renumbering, and rewording where fmt rewrote a
/// citation.
fn formattedOnlyRenumbers(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = [_]project.SourceFile{
        .{ .path = fuzzing.spec_paths[0], .content = try fuzzing.specText(smith, arena) },
        .{ .path = fuzzing.spec_paths[1], .content = try fuzzing.specText(smith, arena) },
    };
    const same = try compare(arena, &before, &before, .default);
    try testing.expectEqual(@as(usize, 0), same.changes.len);
    const planned = try fmt.plan(arena, &before, &.{}, null, .{
        .declared = &fuzzing.platforms,
        .flavor = .github,
    });
    const after = try arena.dupe(project.SourceFile, &before);
    for (after) |*f| {
        for (planned.changes) |c| {
            if (std.mem.eql(u8, c.path, f.path)) f.content = c.after;
        }
    }
    const out = try compare(arena, &before, after, .default);
    errdefer for (planned.changes) |c| {
        std.debug.print("--- {s}\n{s}\n--- formatted\n{s}\n", .{ c.path, c.before, c.after });
    };
    for (out.changes) |c| {
        const o = c.old orelse return error.TestUnexpectedResult;
        const n = c.new orelse return error.TestUnexpectedResult;
        try testing.expect(!c.retitled and !c.moved and !c.status);
        if (!c.reworded) continue;
        const was = try withoutCitations(arena, out.old[o].prose);
        try testing.expectEqualStrings(was, try withoutCitations(arena, out.new[n].prose));
    }
}

// specrail: see specs/cli/diff.spec.md § 2.1 Same file and title
// specrail: see specs/cli/diff.spec.md § 3.3 Renumbered
test "fuzz: diff shows fmt's work as renumbering and rewritten citations, and nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, formattedOnlyRenumbers, .{ .corpus = corpus });
}

// specrail: verifies specs/format/links.spec.md § 7.6 diff
test "diff reads a section link as its title, so renumbering what it names is no rewording" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cite = "# § 1 Cites\n\nIt MUST cite [specs/a.spec.md § {d} Keep](a.spec.md#-{d}-keep).\n";
    const keep = "# § 1 Keep\n\nIt MUST keep.\n";
    const inserted = "# § 1 New\n\nIt MUST be new.\n\n# § 2 Keep\n\nIt MUST keep.\n";
    const old = [_]project.SourceFile{ specA(keep), specB(try arena.print(cite, .{ 1, 1 })) };
    const new = [_]project.SourceFile{ specA(inserted), specB(try arena.print(cite, .{ 2, 2 })) };
    try testing.expectEqualStrings(
        \\specs/a.spec.md § 1 New: added (done)
        \\specs/a.spec.md § 2 Keep: renumbered from § 1
        \\
    , try linesFor(arena, &old, &new));
}

// specrail: verifies specs/format/links.spec.md § 7.6 diff
test "diff matches a retitled section by its prose, though the numbers and paths in links changed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // Were the links compared as written, the prose would match nothing, and
    // diff would report § 1 Cites as removed and § 1 Quotes as added.
    const before = "# § 1 Cites\n\nAs [specs/b.spec.md § 1 Keep](b.spec.md#-1-keep) and " ++
        "[specs/b.spec.md](b.spec.md) say, it MUST cite.\n";
    const after = "# § 1 Quotes\n\nAs [specs/c.spec.md § 2 Keep](c.spec.md#-2-keep) and " ++
        "[specs/c.spec.md](c.spec.md) say, it MUST cite.\n";
    try testing.expectEqualStrings(
        "specs/a.spec.md § 1 Quotes: retitled from 'Cites'\n",
        try linesFor(arena_state.allocator(), &.{specA(before)}, &.{specA(after)}),
    );
}

// specrail: verifies specs/format/links.spec.md § 7.6 diff
test "diff finds no rewording in a link that names another file, or a section of the same title" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reworded = "specs/a.spec.md § 1 Cites: reworded\n";
    const Case = struct { after: []const u8, before: []const u8, says: []const u8 };
    const cases = [_]Case{
        // Another file link, or none, is the same prose, and so is a section
        // link to a section of the same title, or that title itself.
        .{
            .before = "It MUST follow [specs/b.spec.md](b.spec.md).",
            .after = "It MUST follow [specs/x/c.spec.md](x/c.spec.md).",
            .says = "",
        },
        .{
            .before = "It MUST follow [specs/b.spec.md](b.spec.md).",
            .after = "It MUST follow .",
            .says = "",
        },
        .{
            .before = "It MUST follow [§ 2 Keep](#-2-keep).",
            .after = "It MUST follow [specs/b.spec.md § 7.1 Keep](b.spec.md#-71-keep).",
            .says = "",
        },
        .{
            .before = "It MUST follow [§ 2 Keep](#-2-keep).",
            .after = "It MUST follow Keep.",
            .says = "",
        },
        // Another title is a rewording, and so is another link of any other kind.
        .{
            .before = "It MUST follow [§ 2 Keep](#-2-keep).",
            .after = "It MUST follow [§ 2 Drop](#-2-drop).",
            .says = reworded,
        },
        .{
            .before = "It MUST follow [the RFC](https://x.y/1).",
            .after = "It MUST follow [the RFC](https://x.y/2).",
            .says = reworded,
        },
    };
    for (cases) |case| {
        const old = try std.mem.concat(arena, u8, &.{ "# § 1 Cites\n\n", case.before, "\n" });
        const new = try std.mem.concat(arena, u8, &.{ "# § 1 Cites\n\n", case.after, "\n" });
        errdefer std.debug.print("{s}\n{s}\n", .{ case.before, case.after });
        try testing.expectEqualStrings(
            case.says,
            try linesFor(arena, &.{specA(old)}, &.{specA(new)}),
        );
    }
}
