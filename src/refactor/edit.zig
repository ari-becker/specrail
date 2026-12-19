//! The engine behind `specrail mv`, `specrail swap` and `specrail rm`. Spec
//! files become outlines whose sections can be taken out and put back
//! elsewhere, or left out, and every reference and dependency entry that
//! names a section or spec file that changed is rewritten to match. The
//! result is written through `changes.zig`, safely.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const blocks = @import("../spec/blocks.zig");
const changes = @import("changes.zig");
const cli = @import("../cli.zig");
const config = @import("../config.zig");
const diag = @import("../diag.zig");
const files = @import("../files.zig");
const links = @import("../spec/links.zig");
const platforms = @import("../spec/platforms.zig");
const project = @import("../project.zig");
const refs = @import("../spec/refs.zig");
const rewrite = @import("../spec/rewrite.zig");
const spec = @import("../spec/spec.zig");
const targets = @import("targets.zig");

/// `error.Stopped` means the command reported why it stopped, and
/// `Editor.status` holds its exit status.
pub const Error = cli.Error || error{Stopped};

const Write = changes.Write;

/// What a reference names: a spec file, and a section in it.
pub const Name = struct {
    path: []const u8,
    number: []const u8,
    title: []const u8,

    /// The name a reference form gives.
    pub fn of(form: refs.Form) Name {
        return .{ .path = form.path, .number = form.number, .title = form.title };
    }

    /// Whether two names are the same, byte for byte.
    pub fn eql(a: Name, b: Name) bool {
        const same_path = std.mem.eql(u8, a.path, b.path);
        return same_path and std.mem.eql(u8, a.number, b.number) and
            std.mem.eql(u8, a.title, b.title);
    }
};

/// A section whose name changes.
const Rename = struct {
    old: Name,
    new: Name,
};

/// Rewrites what names a renamed section so it names the section as it is now.
const Renames = struct {
    items: []const Rename,

    fn replace(context: *const anyopaque, form: refs.Form) ?rewrite.Replacement {
        const r: *const Renames = @ptrCast(@alignCast(context));
        for (r.items) |rn| {
            if (!rn.old.eql(Name.of(form))) continue;
            return .{ .path = rn.new.path, .number = rn.new.number, .title = rn.new.title };
        }
        return null;
    }

    fn rewriter(r: *const Renames) rewrite.Rewriter {
        return .{ .context = r, .replaceFn = replace };
    }
};

/// Rewrites what names a moved spec file so it names the file's new path.
pub const Paths = struct {
    /// The new path of each moved spec file, by old path.
    moved: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn replace(context: *const anyopaque, form: refs.Form) ?rewrite.Replacement {
        const ps: *const Paths = @ptrCast(@alignCast(context));
        return .{ .path = ps.moved.get(form.path) orelse return null };
    }

    /// The rewriter that applies these moves.
    pub fn rewriter(ps: *const Paths) rewrite.Rewriter {
        return .{ .context = ps, .replaceFn = replace };
    }
};

/// Which block of moving sections an entry is in. Each block is set off from
/// what is around it by blank lines.
pub const Group = enum { first, none, second };

/// What changed in a moved section's cells: the index of its entry, and
/// what to say of it after its address.
const Note = struct {
    index: usize,
    text: []const u8,
};

/// Adds `n` to `notes`, unless it is there already.
fn addNote(arena: Allocator, notes: *std.ArrayList(Note), n: Note) Allocator.Error!void {
    for (notes.items) |x| {
        if (x.index == n.index and std.mem.eql(u8, x.text, n.text)) return;
    }
    try notes.append(arena, n);
}

/// What a section hands down to the sections below it after an edit: its
/// scope, and its status for each platform alone, by the index of each
/// declared entry.
const Inherited = struct {
    scope: ?platforms.Set,
    chain: []const spec.Status,
};

/// One entry whose cells are being kept: where it is, and what its new
/// parent hands down.
const Keeping = struct {
    outline: *Outline,
    index: usize,
    parent: Inherited,
};

/// An entry whose cells are being kept, and what it had before the edit.
const Was = struct {
    keeping: Keeping,
    origin: Place,
    /// Its scope; null for a section without one.
    was: ?platforms.Set,
    meta: ?spec.Metadata,
};

/// The scope an entry gets, and the metadata it keeps.
const Kept = struct {
    scope: ?platforms.Set,
    meta: ?spec.Metadata,
};

/// The scope an entry is to keep, and what its new parent allows.
const Wanted = struct {
    scope: platforms.Set,
    allowed: platforms.Set,
};

/// An entry's scope before its own exclusions: at its new place, and, when
/// it is to lose only what the edit makes wrong, at its old one.
const Before = struct {
    now: platforms.Set,
    was: ?platforms.Set = null,
};

/// Keys to write onto an entry, and keys to take out.
const Edits = struct {
    set: std.ArrayList(blocks.Line) = .empty,
    remove: std.ArrayList([]const u8) = .empty,
};

/// The names of the nearest `platforms` on the section at `i` of `file` or
/// above it.
fn nearestPlatforms(file: *const spec.SpecFile, i: usize) []const spec.Name {
    var at: ?usize = i;
    // Each step moves to a parent, which comes earlier in the file.
    while (at) |x| {
        if (file.sections[x].metadata) |m| {
            if (m.platforms) |names| return names;
        }
        at = file.sections[x].parent;
    }
    return &.{};
}

/// `names` as the value of a `platforms` key: an array on one line.
fn listValue(arena: Allocator, names: []const spec.Name) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try out.append(arena, '[');
    for (names, 0..) |n, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, try rewrite.basicString(arena, n.name));
    }
    try out.append(arena, ']');
    return out.toOwnedSlice(arena);
}

/// One section in an outline: its heading and its own lines.
pub const Entry = struct {
    /// What the section's heading said before the change.
    old: Name,
    old_level: u8,
    level: u8,
    title: []const u8,
    /// The heading line as written.
    heading: []const u8,
    /// The lines after the heading up to the next heading: the section's
    /// metadata block and its own prose.
    body: []const []const u8,
    group: Group = .none,
    /// The section's own `status`, when it has a valid one.
    status: ?spec.Status = null,
    /// The section's effective status before the change.
    effective: spec.Status = .done,
    /// Where the section's metadata block is in `body`, when it has one.
    block: ?Block = null,
    /// Where the section was before the change: the index of its spec file,
    /// and its index there.
    origin: ?Place = null,
};

/// A metadata block among the lines of an entry's body.
pub const Block = struct {
    /// The index of the opening fence in the body.
    open: usize,
    /// The index of the closing fence in the body.
    close: usize,
    /// The lines between the fences as the parser reads them.
    inner: []const []const u8,
};

/// Where a section is: the index of its spec file, and its index there.
pub const Place = struct {
    file: usize,
    index: usize,
};

/// Writes `status` into the metadata block of `x` as its own, adding a block
/// right after the heading when it has none, in fmt's canonical form, with
/// lines ending in `newline`. False, writing nothing, when the block cannot
/// be read, or already has a `status` key, as one whose value is not a status
/// does: that is an error check reports, and the author's to fix.
fn setStatus(
    arena: Allocator,
    x: *Entry,
    status: spec.Status,
    newline: []const u8,
) Allocator.Error!bool {
    if (x.block) |b| {
        const read = (try blocks.entries(arena, b.inner, newline)) orelse return false;
        for (read) |e| {
            if (std.mem.eql(u8, e.key, "status")) return false;
        }
    }
    const value = try arena.print("\"{s}\"", .{status.name()});
    const set = [_]blocks.Line{.{ .key = "status", .value = value }};
    if (!try setKeys(arena, x, .{ .set = &set }, newline)) return false;
    x.status = status;
    return true;
}

/// A change to the keys of a metadata block: keys to set, each to its value
/// as written, and keys to take out.
const KeyChange = struct {
    set: []const blocks.Line = &.{},
    remove: []const []const u8 = &.{},

    fn isEmpty(c: KeyChange) bool {
        return c.set.len == 0 and c.remove.len == 0;
    }
};

/// Changes the keys of the metadata block of `x` as `change` says, adding a
/// block right after the heading when it has none, in fmt's canonical form,
/// with lines ending in `newline`. A block left with no keys stays, empty, for
/// fmt to remove where it can. False, writing nothing, when the block cannot
/// be read.
fn setKeys(
    arena: Allocator,
    x: *Entry,
    change: KeyChange,
    newline: []const u8,
) Allocator.Error!bool {
    var lines: std.ArrayList(blocks.Line) = .empty;
    defer lines.deinit(arena);
    try lines.appendSlice(arena, change.set);
    var start: usize = 0;
    var end: usize = 0;
    var last_ending = newline;
    if (x.block) |b| {
        const read = (try blocks.entries(arena, b.inner, newline)) orelse return false;
        kept: for (read) |e| {
            for (change.set) |l| if (std.mem.eql(u8, l.key, e.key)) continue :kept;
            for (change.remove) |k| if (std.mem.eql(u8, k, e.key)) continue :kept;
            try lines.append(arena, .{ .key = e.key, .value = e.text });
        }
        start = b.open;
        end = b.close + 1;
        const closing = rewrite.ending(x.body[b.close]);
        if (closing.len > 0) last_ending = closing;
    } else if (lines.items.len == 0) return true;
    const text = if (lines.items.len == 0)
        try std.mem.concat(arena, u8, &.{ "```toml", newline, "```", last_ending })
    else
        try blocks.render(arena, lines.items, newline, last_ending);
    const written = try rewrite.splitLines(arena, text);
    const parts = [_][]const []const u8{ x.body[0..start], written, x.body[end..] };
    x.body = try std.mem.concat(arena, []const u8, &parts);
    const inner = try arena.alloc([]const u8, written.len - 2);
    for (written[1 .. written.len - 1], inner) |l, *t| t.* = rewrite.body(l);
    x.block = .{ .open = start, .close = start + written.len - 1, .inner = inner };
    return true;
}

/// Whether `line`, with its line ending or without, is blank as the parser
/// judges it: the parser takes carriage returns off only the end of a line,
/// so one left inside it, as in `\t\r\t`, is content.
pub fn isBlank(line: []const u8) bool {
    return spec.isBlank(std.mem.trimEnd(u8, line, "\r\n"));
}

fn allBlank(lines: []const []const u8) bool {
    for (lines) |l| {
        if (!isBlank(l)) return false;
    }
    return true;
}

/// Whether any dependency entry of `file` names something `rw` changes.
/// The rewriting skips a metadata block that is never closed or does not
/// parse, though check still reads its entries, so a command refuses a file
/// it cannot rewrite when this is so, rather than leave an entry stale.
pub fn namesChange(rw: rewrite.Rewriter, file: *const spec.SpecFile) bool {
    for (file.sections) |s| {
        const m = s.metadata orelse continue;
        for (m.dependencies) |d| {
            if (rw.replaceFn(rw.context, d.form) != null) return true;
        }
    }
    return false;
}

/// Whether `number` lies inside the subtree of the section numbered `top`.
pub fn isBelow(number: []const u8, top: []const u8) bool {
    const prefixed = number.len > top.len and std.mem.startsWith(u8, number, top);
    return prefixed and number[top.len] == '.';
}

/// Whether an argument names a section rather than a path. Reference form
/// always has a space between the path and the section sign.
pub fn isSection(arg: []const u8) bool {
    return std.mem.findAny(u8, arg, " \t") != null;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// How an edit numbers the sections of the spec files it changes.
pub const Numbers = enum {
    /// Each section keeps the number written in its heading, as after a
    /// retitle.
    as_written,
    /// Each section takes the number its position gives it, as after a move.
    by_position,
};

/// A spec file being edited: the lines before its first section, then its
/// sections in order.
pub const Outline = struct {
    path: []const u8,
    /// The lines before the first section: the context and the separator.
    preamble: []const []const u8,
    entries: std.ArrayList(Entry) = .empty,
    /// The line ending of the lines written anew.
    newline: []const u8,
    /// The preamble is context without a separator, so sections placed after
    /// it need one.
    needs_separator: bool = false,
    /// The file ended with a blank line.
    trailing_blank: bool = false,
    /// The number of each entry, set by `renumber`.
    numbers: []const []const u8 = &.{},

    fn init(
        arena: Allocator,
        file: *const spec.SpecFile,
        file_index: usize,
        content: []const u8,
    ) Allocator.Error!Outline {
        const raw = try rewrite.splitLines(arena, content);
        const sections = file.sections;
        const first = if (sections.len > 0) sections[0].line - 1 else raw.len;
        var o: Outline = .{
            .path = file.path,
            .preamble = raw[0..first],
            .newline = rewrite.fileEnding(raw),
            .needs_separator = sections.len == 0 and file.separator == null and !allBlank(raw),
            .trailing_blank = raw.len > 0 and isBlank(raw[raw.len - 1]),
        };
        for (sections, 0..) |s, i| {
            try o.entries.append(arena, .{
                .origin = .{ .file = file_index, .index = i },
                .old = .{ .path = file.path, .number = s.number, .title = s.title },
                .old_level = s.level,
                .level = s.level,
                .title = s.title,
                .heading = raw[s.line - 1],
                .body = raw[s.line..s.own_end],
                .status = if (s.metadata) |m| m.status else null,
                .effective = s.effective,
                .block = blockOf(file, s),
            });
        }
        return o;
    }

    /// Where the metadata block of `s`, a section of `file`, is among the
    /// lines of its body; null when it has none, or one never closed.
    fn blockOf(file: *const spec.SpecFile, s: spec.Section) ?Block {
        const m = s.metadata orelse return null;
        if (m.close_line == 0) return null;
        // The body starts on the line after the heading, the file's line
        // `s.line + 1`, and fences are numbered by line from 1.
        return .{
            .open = m.line - 1 - s.line,
            .close = m.close_line - 1 - s.line,
            .inner = file.lines[m.line .. m.close_line - 1],
        };
    }

    /// Gives each section whose effective status the edit would change its
    /// effective status from before the edit as its own `status`, so that a
    /// move never changes what a section means. A section inherits from the
    /// nearest section before it one level higher, which comes first, so its
    /// status is already worked out.
    fn keepStatuses(o: *Outline, arena: Allocator) Allocator.Error!void {
        // The effective status of the last section seen at each level, after
        // the edit; the top level inherits `done`.
        var above: [7]spec.Status = @splat(.done);
        for (o.entries.items) |*x| {
            var now = x.status orelse above[x.level - 1];
            if (x.status == null and now != x.effective) {
                if (try setStatus(arena, x, x.effective, o.newline)) now = x.effective;
            }
            above[x.level] = now;
        }
    }

    /// The outline of a spec file being created.
    pub fn empty(path: []const u8, newline: []const u8) Outline {
        return .{ .path = path, .preamble = &.{}, .newline = newline };
    }

    /// The index after the subtree of the entry at `i`.
    pub fn subtreeEnd(o: *const Outline, i: usize) usize {
        const level = o.entries.items[i].level;
        for (o.entries.items[i + 1 ..], i + 1..) |e, k| {
            if (e.level <= level) return k;
        }
        return o.entries.items.len;
    }

    /// Removes the entry at `i` and its subtree, and returns them.
    pub fn take(o: *Outline, arena: Allocator, i: usize) Allocator.Error![]Entry {
        const end = o.subtreeEnd(i);
        const taken = try arena.dupe(Entry, o.entries.items[i..end]);
        try o.entries.replaceRange(arena, i, end - i, &.{});
        return taken;
    }

    /// The number of each entry by its position.
    pub fn positions(o: *const Outline, arena: Allocator) Allocator.Error![]const []const u8 {
        const out = try arena.alloc([]const u8, o.entries.items.len);
        errdefer arena.free(out);
        var numbering: spec.Numbering = .{};
        for (o.entries.items, out) |e, *n| n.* = try numbering.next(arena, e.level);
        return out;
    }

    /// Numbers the entries as `numbers` says, and records each one whose
    /// name changes.
    fn renumber(
        o: *Outline,
        arena: Allocator,
        renames: *std.ArrayList(Rename),
        numbers: Numbers,
    ) Allocator.Error!void {
        o.numbers = switch (numbers) {
            .by_position => try o.positions(arena),
            .as_written => written: {
                const out = try arena.alloc([]const u8, o.entries.items.len);
                for (o.entries.items, out) |e, *n| n.* = e.old.number;
                break :written out;
            },
        };
        for (o.entries.items, o.numbers) |e, n| {
            const new: Name = .{ .path = o.path, .number = n, .title = e.title };
            if (!e.old.eql(new)) try renames.append(arena, .{ .old = e.old, .new = new });
        }
    }

    /// The file's new content. Lines that are not rewritten keep their bytes,
    /// except that lines moved in from another file take this file's line
    /// ending. Each block of moved sections is set off by blank lines.
    fn render(o: *const Outline, arena: Allocator) Allocator.Error![]const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(arena);
        try lines.appendSlice(arena, o.preamble);
        if (o.needs_separator and o.entries.items.len > 0) {
            try o.blankLine(arena, &lines);
            try o.push(arena, &lines, try std.mem.concat(arena, u8, &.{ "---", o.newline }));
        }
        var group: Group = .none;
        for (o.entries.items, o.numbers) |e, n| {
            if (e.group != group) try o.blankLine(arena, &lines);
            group = e.group;
            try o.push(arena, &lines, try o.heading(arena, e, n));
            const foreign = !std.mem.eql(u8, e.old.path, o.path);
            for (e.body) |l| try o.push(arena, &lines, if (foreign) try o.adopt(arena, l) else l);
        }
        if (!o.trailing_blank) {
            while (lines.items.len > 1 and isBlank(lines.items[lines.items.len - 1])) {
                _ = lines.pop();
            }
        }
        return std.mem.concat(arena, u8, lines.items);
    }

    /// The heading line of `e` once numbered `number`; as written when
    /// nothing in it changes.
    fn heading(
        o: *const Outline,
        arena: Allocator,
        e: Entry,
        number: []const u8,
    ) Allocator.Error![]const u8 {
        const new: Name = .{ .path = o.path, .number = number, .title = e.title };
        if (e.old.eql(new) and e.level == e.old_level) return e.heading;
        const hashes = "######"[0..e.level];
        // A heading keeps its own line ending, as fmt's do; one moved in
        // from another file takes this file's, as the lines after it do.
        const foreign = !std.mem.eql(u8, e.old.path, o.path);
        const ending = if (foreign) o.newline else rewrite.ending(e.heading);
        const parts = .{ hashes, refs.section_sign, number, e.title, ending };
        return arena.print("{s} {s} {s} {s}{s}", parts);
    }

    /// `line` with this file's line ending in place of its own.
    fn adopt(o: *const Outline, arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
        const end = rewrite.ending(line);
        if (end.len == 0 or std.mem.eql(u8, end, o.newline)) return line;
        return std.mem.concat(arena, u8, &.{ rewrite.body(line), o.newline });
    }

    /// Appends `line`, first ending the line before it if that has no ending.
    fn push(
        o: *const Outline,
        arena: Allocator,
        lines: *std.ArrayList([]const u8),
        line: []const u8,
    ) Allocator.Error!void {
        if (lines.items.len > 0) {
            const last = &lines.items[lines.items.len - 1];
            if (rewrite.ending(last.*).len == 0) {
                last.* = try std.mem.concat(arena, u8, &.{ last.*, o.newline });
            }
        }
        try lines.append(arena, line);
    }

    /// Appends a blank line, unless there are no lines or the last is blank.
    fn blankLine(
        o: *const Outline,
        arena: Allocator,
        lines: *std.ArrayList([]const u8),
    ) Allocator.Error!void {
        if (lines.items.len == 0 or isBlank(lines.items[lines.items.len - 1])) return;
        try o.push(arena, lines, o.newline);
    }

    /// The address, in reference form, of the entry whose heading was `name`.
    fn addressOf(o: *const Outline, arena: Allocator, name: Name) Allocator.Error!?[]const u8 {
        for (o.entries.items, o.numbers) |e, n| {
            if (!e.old.eql(name)) continue;
            const parts = .{ o.path, refs.section_sign, n, e.title };
            return try arena.print("{s} {s} {s} {s}", parts);
        }
        return null;
    }
};

/// The spec file sections leave, and the one they land in.
pub const Journey = struct {
    destination: []const u8,
    source: []const u8,
};

/// `line`, whose section links are `found`, with each written for the file
/// `j.destination` from the file `j.source`.
fn rebaseLine(
    arena: Allocator,
    line: []const u8,
    found: []const links.Found,
    j: Journey,
) Allocator.Error![]const u8 {
    var out = line;
    var k = found.len;
    while (k > 0) {
        k -= 1;
        const form = switch (found[k].link.names) {
            .section => |form| form,
            else => continue,
        };
        const path = if (form.path.len == 0) j.source else form.path;
        const own = form.path.len == 0;
        if (own == std.mem.eql(u8, path, j.destination)) continue;
        const text = try rewrite.linkText(arena, j.destination, path, form.number, form.title);
        const span = found[k].link.text;
        out = try std.mem.concat(arena, u8, &.{ out[0..span.start], text, out[span.end..] });
    }
    return out;
}

/// The reason that `key`, a key of the spec file `file`, gives, with its
/// section links written for the spec file `path`, where a section takes it.
fn reasonIn(
    arena: Allocator,
    file: *const spec.SpecFile,
    key: spec.PlatformKey,
    path: []const u8,
) Allocator.Error![]const u8 {
    const reason = file.reasonOn(key.line) orelse return key.value.text;
    if (std.mem.eql(u8, file.path, path)) return reason.text;
    return rebaseLine(arena, reason.text, reason.links, .{
        .destination = path,
        .source = file.path,
    });
}

/// One run of a command that edits the project: what it read, and what it
/// will change.
pub const Editor = struct {
    ctx: *cli.Ctx,
    /// The command's name, for usage errors.
    command: []const u8,
    proj: project.Project,
    /// Each spec file parsed, in the order of `proj.spec_files`.
    specs: []spec.SpecFile,
    /// The diagnostics from parsing each spec file.
    found: []diag.List,
    /// The index of each spec file, by path.
    by_path: std.StringHashMapUnmanaged(usize) = .empty,
    /// The moves and writes planned so far.
    pending: changes.Changes,
    /// The new address of each moved section, printed before the paths.
    addresses: std.ArrayList([]const u8) = .empty,
    /// The exit status, once the command has stopped.
    status: u8 = 0,
    /// Moved sections may lose cells, whose keys are then taken out.
    drop_platforms: bool = false,
    /// The scope of each section of each spec file, before the change, by
    /// spec file; each worked out when first needed.
    scopes: []?platforms.Scopes = &.{},
    /// What changed in a moved section's cells, with its address, for the
    /// report.
    notes: std.ArrayList([]const u8) = .empty,

    /// Opens and parses the project; null once that has failed and been
    /// reported, which is exit status 2.
    pub fn open(ctx: *cli.Ctx, command: []const u8) cli.Error!?Editor {
        const proj = (try project.open(ctx)) orelse return null;
        return try fromProject(ctx, command, proj);
    }

    /// Parses a project already read, as `open` does once it has read it.
    pub fn fromProject(
        ctx: *cli.Ctx,
        command: []const u8,
        proj: project.Project,
    ) Allocator.Error!Editor {
        const n = proj.spec_files.len;
        var e: Editor = .{
            .ctx = ctx,
            .command = command,
            .proj = proj,
            .specs = try ctx.arena.alloc(spec.SpecFile, n),
            .found = try ctx.arena.alloc(diag.List, n),
            .pending = .{ .ctx = ctx, .root = proj.root, .command = command },
        };
        const flavor = proj.config.markdown_flavor;
        for (proj.spec_files, 0..) |f, i| {
            e.found[i] = .empty;
            e.specs[i] = try spec.parse(ctx.arena, f.path, f.content, flavor, &e.found[i]);
            try e.by_path.put(ctx.arena, f.path, i);
        }
        return e;
    }

    /// Carries out what was planned, unless planning stopped, and returns
    /// the exit status.
    pub fn conclude(e: *Editor, planned: Error!void) cli.Error!u8 {
        planned catch |err| return e.statusOf(err);
        e.commit() catch |err| return e.statusOf(err);
        return 0;
    }

    fn statusOf(e: *const Editor, err: Error) cli.Error!u8 {
        switch (err) {
            error.Stopped => return e.status,
            else => |other| return other,
        }
    }

    /// Reports why the command stops, and stops it with `status`.
    pub fn stop(e: *Editor, status: u8, comptime format: []const u8, args: anytype) Error {
        e.ctx.stderr.print("specrail: " ++ format ++ "\n", args) catch |err| return err;
        e.status = status;
        return error.Stopped;
    }

    /// Reports a usage error, and stops the command with status 2.
    pub fn misuse(e: *Editor, comptime format: []const u8, args: anytype) Error {
        e.status = cli.usageError(e.ctx, e.command, format, args) catch |err| return err;
        return error.Stopped;
    }

    /// Reports the errors in a spec file that keep it from being rewritten
    /// safely, and stops the command with status 1.
    pub fn refuse(e: *Editor, index: usize) Error {
        const intro = "specrail: {s} has errors that keep {s} from rewriting it:\n";
        e.ctx.stderr.print(intro, .{ e.specs[index].path, e.command }) catch |err| return err;
        diag.sort(e.found[index].items);
        for (e.found[index].items) |d| {
            if (d.severity != .err) continue;
            diag.write(e.ctx.stderr, d, e.ctx.color_stderr) catch |err| return err;
        }
        e.status = 1;
        return error.Stopped;
    }

    /// Whether the spec file at `index` can be rewritten.
    pub fn rewritable(e: *const Editor, index: usize) bool {
        return e.specs[index].rewritable();
    }

    /// The outline of the spec file at `index`.
    pub fn outline(e: *const Editor, index: usize) Allocator.Error!Outline {
        const content = e.proj.spec_files[index].content;
        return Outline.init(e.ctx.arena, &e.specs[index], index, content);
    }

    /// `text` parsed as a section in reference form, after an optional
    /// `see` or `verifies`, with its path normalized and below the spec root.
    pub fn section(e: *Editor, text: []const u8) Error!refs.Form {
        var form = switch (refs.parseArgument(text, .required)) {
            .ok => |f| f,
            .err => |msg| return e.misuse("'{s}' is not a section: {s}", .{ text, msg }),
        };
        form.path = try e.specPath(form.path);
        return form;
    }

    /// `arg` as a project path below the spec root. Absolute paths, and paths
    /// with a `..` component, are refused before they can leave it.
    pub fn specPath(e: *Editor, arg: []const u8) Error![]const u8 {
        const root = e.proj.config.spec_root;
        const path = config.normalizeDir(try cli.argumentPath(e.ctx, arg)) orelse "";
        const below = path.len > 0 and !std.mem.eql(u8, path, root) and files.isUnder(path, root);
        if (!below) return e.misuse("'{s}' is not a path below the spec root", .{arg});
        return path;
    }

    /// Finds the section `form` names, which must match it exactly. `role`
    /// says which argument it is, for the error when it does not.
    pub fn find(e: *Editor, form: refs.Form, role: []const u8) Error!Place {
        const fi = e.by_path.get(form.path) orelse {
            return e.stop(1, "dangling {s}: there is no spec file {s}", .{ role, form.path });
        };
        if (!e.rewritable(fi)) return e.refuse(fi);
        const sections = e.specs[fi].sections;
        for (sections, 0..) |s, i| {
            const same_number = std.mem.eql(u8, s.number, form.number);
            if (same_number and std.mem.eql(u8, s.title, form.title)) {
                return .{ .file = fi, .index = i };
            }
        }
        for (sections, 0..) |s, i| {
            const same_number = std.mem.eql(u8, s.number, form.number);
            // A section with its title under another parent is not the one
            // it meant, and offering it would invite acting on that one.
            const same_title = std.mem.eql(u8, s.title, form.title) and
                spec.underParentOf(sections, i, form.number);
            if (!same_number and !same_title) continue;
            const msg = "stale {s} § {s} {s}: {s} has § {s} {s}";
            const args = .{ role, form.number, form.title, form.path, s.number, s.title };
            return e.stop(1, msg, args);
        }
        const missing = try spec.missingSection(e.ctx.arena, form.path, form.number, form.title);
        return e.stop(1, "dangling {s}: {s}", .{ role, missing });
    }

    /// Whether the section at `inner` lies in the subtree of the section at
    /// `outer`. The heading levels decide, not the numbers, which a file
    /// numbered out of order does not keep in step with them.
    pub fn contains(e: *const Editor, outer: Place, inner: Place) bool {
        if (outer.file != inner.file or inner.index <= outer.index) return false;
        const sections = e.specs[outer.file].sections;
        const level = sections[outer.index].level;
        for (sections[outer.index + 1 .. inner.index + 1]) |s| {
            if (s.level <= level) return false;
        }
        return true;
    }

    /// Sets the heading levels of a block of sections so that its first is at
    /// `level`, and puts the block in `group`.
    pub fn relevel(e: *Editor, block: []Entry, level: usize, group: Group) Error!void {
        const shift = @as(isize, @intCast(level)) - @as(isize, block[0].level);
        for (block) |*x| {
            const new = @as(isize, x.level) + shift;
            if (new < 1 or new > 6) {
                const msg = "§ {s} {s} would need heading level {d}, and the deepest is 6";
                return e.stop(2, msg, .{ x.old.number, x.old.title, new });
            }
            x.level = @intCast(new);
            x.group = group;
        }
    }

    /// Numbers the edited outlines as `numbers` says, records the new address
    /// of each section in `moved`, and plans writing the outlines and
    /// rewriting what names a section whose heading changed.
    pub fn finishSections(
        e: *Editor,
        outlines: []const *Outline,
        moved: []const Name,
        numbers: Numbers,
    ) Error!void {
        const arena = e.ctx.arena;
        var renames: std.ArrayList(Rename) = .empty;
        defer renames.deinit(arena);
        var edited: std.ArrayList(Write) = .empty;
        defer edited.deinit(arena);
        for (outlines) |o| {
            try o.keepStatuses(arena);
            var kept: std.ArrayList(Note) = .empty;
            defer kept.deinit(arena);
            try e.keepPlatforms(o, &kept);
            try o.renumber(arena, &renames, numbers);
            for (kept.items) |n| {
                const x = o.entries.items[n.index];
                const at = .{ o.path, refs.section_sign, o.numbers[n.index], x.title, n.text };
                try e.notes.append(arena, try arena.print("{s} {s} {s} {s} {s}", at));
            }
            const content = try o.render(arena);
            try e.expectReadsBack(o, content);
            try edited.append(arena, .{ .origin = o.path, .path = o.path, .content = content });
        }
        for (moved) |name| {
            outlines: for (outlines) |o| {
                const address = (try o.addressOf(arena, name)) orelse continue :outlines;
                try e.addresses.append(arena, address);
            }
        }
        const list: Renames = .{ .items = renames.items };
        try e.rewriteAll(list.rewriter(), edited.items);
    }

    /// The scope of each section of the spec file at `index`, before the
    /// change.
    fn scopesOf(e: *Editor, index: usize) Allocator.Error!platforms.Scopes {
        const arena = e.ctx.arena;
        if (e.scopes.len == 0) {
            e.scopes = try arena.alloc(?platforms.Scopes, e.specs.len);
            @memset(e.scopes, null);
        }
        if (e.scopes[index]) |known| return known;
        // Check reports what is wrong in them; an edit only keeps them.
        var found: diag.List = .empty;
        defer found.deinit(arena);
        const declared = e.proj.config.platforms;
        const resolved = try platforms.resolve(arena, &e.specs[index], declared, &found);
        e.scopes[index] = resolved;
        return resolved;
    }

    /// Keeps the cells of the sections of `o`. Where the edit would change a
    /// section's scope, or its status for one platform, it writes onto the
    /// section what it had: the `platforms` it inherited, the exclusions
    /// that list needs, and its status for each platform. Each section
    /// inherits from the nearest one before it one level higher, which is
    /// kept first. What still changes, cells gained or dropped, goes into
    /// `notes`.
    fn keepPlatforms(e: *Editor, o: *Outline, notes: *std.ArrayList(Note)) Error!void {
        const declared = e.proj.config.platforms;
        if (declared.len == 0) return;
        const done = try e.ctx.arena.alloc(spec.Status, declared.len);
        @memset(done, .done);
        // What the last section seen at each level hands down, after the
        // edit; the top level inherits no scope.
        var above: [7]Inherited = undefined;
        above[0] = .{ .scope = null, .chain = done };
        for (o.entries.items, 0..) |x, i| {
            const k: Keeping = .{ .outline = o, .index = i, .parent = above[x.level - 1] };
            above[x.level] = try e.keepEntry(k, notes);
        }
    }

    /// Keeps the cells of one entry, and returns what it hands down.
    fn keepEntry(e: *Editor, k: Keeping, notes: *std.ArrayList(Note)) Error!Inherited {
        const arena = e.ctx.arena;
        const x = &k.outline.entries.items[k.index];
        const origin = x.origin orelse return k.parent;
        const sections = e.specs[origin.file].sections;
        const was = (try e.scopesOf(origin.file))[origin.index];
        var edits: Edits = .{};
        const kept = try e.keepScope(.{
            .keeping = k,
            .origin = origin,
            .was = was,
            .meta = sections[origin.index].metadata,
        }, &edits, notes);
        const chain = try arena.dupe(spec.Status, k.parent.chain);
        for (e.proj.config.platforms, 0..) |p, i| {
            if (p.isGroup()) continue;
            if (kept.meta) |m| if (m.platformKey(.status, p.name)) |own| {
                chain[i] = own.value.status;
                continue;
            };
            const old = was orelse continue;
            const now = kept.scope orelse continue;
            if (!old.isSet(i) or !now.isSet(i)) continue;
            const before = spec.platformStatus(sections, origin.index, p.name).status;
            if (before == chain[i]) continue;
            chain[i] = before;
            const key = try arena.print("status_{s}", .{p.name});
            const value = try arena.print("\"{s}\"", .{before.name()});
            try edits.set.append(arena, .{ .key = key, .value = value });
        }
        const change: KeyChange = .{ .set = edits.set.items, .remove = edits.remove.items };
        if (!change.isEmpty()) _ = try setKeys(arena, x, change, k.outline.newline);
        return .{ .scope = kept.scope, .chain = chain };
    }

    /// Keeps the scope of the entry `w` is about, adding to `edits` what to
    /// write onto it, and returns the scope it gets and the metadata it keeps.
    fn keepScope(e: *Editor, w: Was, edits: *Edits, notes: *std.ArrayList(Note)) Error!Kept {
        const arena = e.ctx.arena;
        const declared = e.proj.config.platforms;
        const k = w.keeping;
        const placed = try platforms.scopeUnder(arena, declared, k.parent.scope, w.meta);
        const old = w.was orelse {
            // A section without a scope takes its new place's, and its block
            // reports the cells it gains.
            const now = placed.scope orelse return .{ .scope = null, .meta = w.meta };
            if (now.count() > 0) try e.note(k, notes, "gains cells on", now);
            return .{ .scope = now, .meta = w.meta };
        };
        // An empty scope is an error check reports already.
        if (old.count() == 0) return .{ .scope = placed.scope, .meta = w.meta };
        const allowed = try e.allows(k.parent.scope);
        if (placed.scope) |now| if (now.eql(old)) {
            // Its scope stays, but a name in its `platforms`, or an exclusion
            // of its own, can stand for nothing at its new place, where its
            // parent's scope may already leave that platform out. Check would
            // report it there, so it goes. One that stood for nothing at its
            // old place already is an error check reported before the edit,
            // which the edit only keeps.
            const s = e.specs[w.origin.file].sections[w.origin.index];
            const scopes = try e.scopesOf(w.origin.file);
            const above: ?platforms.Set = if (s.parent) |at| scopes[at] else null;
            var meta = w.meta;
            if (meta) |m| if (m.platforms != null) {
                meta = try e.dropNames(m, allowed, try e.allows(above), edits);
            };
            const was = try platforms.scopeUnder(arena, declared, above, w.meta);
            const before: Before = .{ .now = placed.before.?, .was = was.before };
            try e.dropExclusions(w, before, edits, notes);
            return .{ .scope = now, .meta = meta };
        };
        var target = try old.clone(arena);
        target.setIntersection(allowed);
        var meta = w.meta;
        if (target.count() < old.count()) meta = try e.dropCells(w, target, edits, notes);
        const own_names = if (meta) |m| m.platforms else null;
        if (own_names == null) {
            try e.writeScope(w, .{ .scope = target, .allowed = allowed }, edits, notes);
            return .{ .scope = target, .meta = meta };
        }
        const m = meta.?;
        // Its own `platforms` stays, and gives it what its new place allows.
        // A name with nothing there gave it no cell, and check would report
        // it, so it goes.
        meta = try e.dropNames(m, allowed, null, edits);
        const own = try platforms.scopeUnder(arena, declared, k.parent.scope, meta);
        try e.dropExclusions(w, .{ .now = own.before.? }, edits, notes);
        var gained = try own.scope.?.clone(arena);
        var it = target.iterator(.{});
        while (it.next()) |p| gained.unset(p);
        if (gained.count() > 0) try e.note(k, notes, "gains cells on", gained);
        return .{ .scope = own.scope, .meta = meta };
    }

    /// The platforms a section's `platforms` can name under a parent whose
    /// scope is `parent`: those of that scope, or every platform at the top.
    fn allows(e: *Editor, parent: ?platforms.Set) Allocator.Error!platforms.Set {
        const declared = e.proj.config.platforms;
        var allowed: platforms.Set = try .initEmpty(e.ctx.arena, declared.len);
        if (parent) |p| {
            allowed.setUnion(p);
        } else for (declared, 0..) |p, i| {
            if (!p.isGroup()) allowed.set(i);
        }
        return allowed;
    }

    /// Stops the edit when the entry `w` is about would lose cells, whose
    /// platforms are in its old scope and not in `target`, unless asked to
    /// drop them. Then takes the keys that name them out of its block, and
    /// returns its metadata without them.
    fn dropCells(
        e: *Editor,
        w: Was,
        target: platforms.Set,
        edits: *Edits,
        notes: *std.ArrayList(Note),
    ) Error!?spec.Metadata {
        const arena = e.ctx.arena;
        const declared = e.proj.config.platforms;
        var lost = try w.was.?.clone(arena);
        var it = target.iterator(.{});
        while (it.next()) |p| lost.unset(p);
        const s = e.specs[w.origin.file].sections[w.origin.index];
        const where = .{
            e.specs[w.origin.file].path,
            s.number,
            s.title,
            try platforms.nameList(arena, lost, declared),
        };
        if (!e.drop_platforms) return e.stop(
            2,
            "{s} § {s} {s} would lose its cells on {s}, which its new place does not have; " ++
                "nothing was changed. Give --drop-platforms to move it anyway",
            where,
        );
        if (target.count() == 0) return e.stop(
            2,
            "{s} § {s} {s} would lose its cells on {s}, all it has; nothing was changed",
            where,
        );
        try e.note(w.keeping, notes, "drops its cells on", lost);
        var m = w.meta orelse return null;
        var keys: std.ArrayList(spec.PlatformKey) = .empty;
        errdefer keys.deinit(arena);
        for (m.platform_keys) |pk| {
            const i = platforms.indexOf(declared, pk.platform);
            if (i == null or !lost.isSet(i.?)) {
                try keys.append(arena, pk);
                continue;
            }
            try edits.remove.append(arena, try pk.key(arena));
        }
        m.platform_keys = try keys.toOwnedSlice(arena);
        const names = m.platforms orelse return m;
        var left: std.ArrayList(spec.Name) = .empty;
        errdefer left.deinit(arena);
        for (names) |n| {
            const i = platforms.indexOf(declared, n.name) orelse continue;
            var named = try platforms.expand(arena, declared, i);
            named.setIntersection(target);
            if (named.count() > 0) try left.append(arena, n);
        }
        // A section keeps a cell only on a platform one of its names stands
        // for, so while it keeps any, a name is left; this only guards
        // against writing an empty list.
        if (left.items.len == 0) return e.stop(
            2,
            "{s} § {s} {s} would have no platform left in its 'platforms'; nothing was changed",
            .{ where[0], where[1], where[2] },
        );
        m.platforms = try left.toOwnedSlice(arena);
        const value = try listValue(arena, m.platforms.?);
        try edits.set.append(arena, .{ .key = "platforms", .value = value });
        return m;
    }

    /// `m`, the metadata of an entry, without the names in its `platforms`
    /// that stand for no platform in `allowed`, its new parent's scope, which
    /// are taken out of its block. Given `was`, what its old parent allowed,
    /// a name that stood for no platform there either stays as written.
    fn dropNames(
        e: *Editor,
        m: spec.Metadata,
        allowed: platforms.Set,
        was: ?platforms.Set,
        edits: *Edits,
    ) Error!spec.Metadata {
        const arena = e.ctx.arena;
        const declared = e.proj.config.platforms;
        const names = m.platforms.?;
        var left: std.ArrayList(spec.Name) = .empty;
        errdefer left.deinit(arena);
        for (names) |n| {
            // An undeclared name is check's to report; it stays as written.
            const i = platforms.indexOf(declared, n.name) orelse {
                try left.append(arena, n);
                continue;
            };
            const named = try platforms.expand(arena, declared, i);
            var here = try named.clone(arena);
            here.setIntersection(allowed);
            if (here.count() > 0) {
                try left.append(arena, n);
                continue;
            }
            const there = was orelse continue;
            var before = try named.clone(arena);
            before.setIntersection(there);
            if (before.count() == 0) try left.append(arena, n);
        }
        if (left.items.len == names.len or left.items.len == 0) return m;
        var kept = m;
        kept.platforms = try left.toOwnedSlice(arena);
        const value = try listValue(arena, kept.platforms.?);
        for (edits.set.items) |*l| {
            if (!std.mem.eql(u8, l.key, "platforms")) continue;
            l.value = value;
            return kept;
        }
        try edits.set.append(arena, .{ .key = "platforms", .value = value });
        return kept;
    }

    /// Adds to `edits` the `platforms` and exclusions that give the entry `w`
    /// is about, which has no `platforms` of its own, the scope `target`
    /// under its new parent, which allows `allowed`: the `platforms` it
    /// inherited, as written, with the exclusions that list needs and their
    /// reasons; or, when a platform that list needs out has no reason to give,
    /// the platforms of `target` themselves.
    fn writeScope(
        e: *Editor,
        w: Was,
        want: Wanted,
        edits: *Edits,
        notes: *std.ArrayList(Note),
    ) Error!void {
        const arena = e.ctx.arena;
        const target = want.scope;
        const allowed = want.allowed;
        const declared = e.proj.config.platforms;
        const file = &e.specs[w.origin.file];
        const inherited = nearestPlatforms(file, w.origin.index);
        var list: []const spec.Name = inherited;
        var named = (try platforms.scopeUnder(arena, declared, allowed, .{
            .line = 0,
            .platforms = inherited,
        })).scope.?;
        var reasons: std.ArrayList(blocks.Line) = .empty;
        errdefer reasons.deinit(arena);
        const fits = try e.literalFits(inherited, allowed) and
            try e.exclusionsFor(w, named, target, &reasons);
        if (!fits) {
            reasons.clearRetainingCapacity();
            var names: std.ArrayList(spec.Name) = .empty;
            var it = target.iterator(.{});
            while (it.next()) |p| {
                try names.append(arena, .{ .name = declared[p].name, .line = 0, .column = 0 });
            }
            list = try names.toOwnedSlice(arena);
            named = target;
        }
        try edits.set.append(arena, .{ .key = "platforms", .value = try listValue(arena, list) });
        try edits.set.appendSlice(arena, reasons.items);
        try e.dropExclusions(w, .{ .now = named }, edits, notes);
    }

    /// Whether `names`, written as a section's `platforms` under a parent
    /// whose scope allows `allowed`, would be valid there: each name
    /// declared, each platform in the parent's scope, and each group with a
    /// member there.
    fn literalFits(e: *Editor, names: []const spec.Name, allowed: platforms.Set) Error!bool {
        const declared = e.proj.config.platforms;
        for (names) |n| {
            const i = platforms.indexOf(declared, n.name) orelse return false;
            var named = try platforms.expand(e.ctx.arena, declared, i);
            named.setIntersection(allowed);
            if (named.count() == 0) return false;
        }
        return true;
    }

    /// Adds to `reasons` an exclusion of each platform in `named` but not in
    /// `target`, with the reason given where it was excluded before, unless
    /// the entry `w` is about excludes it itself; false when one has no
    /// reason to give.
    fn exclusionsFor(
        e: *Editor,
        w: Was,
        named: platforms.Set,
        target: platforms.Set,
        reasons: *std.ArrayList(blocks.Line),
    ) Error!bool {
        const arena = e.ctx.arena;
        const declared = e.proj.config.platforms;
        const file = &e.specs[w.origin.file];
        const before = try platforms.exclusions(arena, file, w.origin.index);
        var it = named.iterator(.{});
        outside: while (it.next()) |p| {
            if (target.isSet(p)) continue :outside;
            const name = declared[p].name;
            if (w.meta) |m| if (m.platformKey(.excluded, name) != null) continue :outside;
            excluded: for (before) |pk| {
                if (!std.mem.eql(u8, pk.platform, name)) continue :excluded;
                const key = try arena.print("excluded_{s}", .{name});
                const text = try reasonIn(arena, file, pk, w.keeping.outline.path);
                const value = try rewrite.basicString(arena, text);
                try reasons.append(arena, .{ .key = key, .value = value });
                continue :outside;
            }
            return false;
        }
        return true;
    }

    /// Takes out of the block of the entry `w` is about each exclusion of
    /// its own whose platform is not in `before.now`, its scope before its
    /// own exclusions at its new place, which check would report there.
    /// Given `before.was`, that scope at its old place, an exclusion whose
    /// platform was not in it either stays.
    fn dropExclusions(
        e: *Editor,
        w: Was,
        before: Before,
        edits: *Edits,
        notes: *std.ArrayList(Note),
    ) Error!void {
        const arena = e.ctx.arena;
        const m = w.meta orelse return;
        for (m.platform_keys) |pk| {
            if (pk.base != .excluded) continue;
            const i = platforms.indexOf(e.proj.config.platforms, pk.platform) orelse continue;
            if (before.now.isSet(i)) continue;
            if (before.was) |there| if (!there.isSet(i)) continue;
            try edits.remove.append(arena, try pk.key(arena));
            const text = try arena.print(
                "no longer excludes {s}, which its new place does not have",
                .{pk.platform},
            );
            try addNote(arena, notes, .{ .index = w.keeping.index, .text = text });
        }
    }

    /// Notes of the entry `k` is about the platforms of `set`, after `what`.
    fn note(
        e: *Editor,
        k: Keeping,
        notes: *std.ArrayList(Note),
        what: []const u8,
        set: platforms.Set,
    ) Allocator.Error!void {
        const arena = e.ctx.arena;
        const names = try platforms.nameList(arena, set, e.proj.config.platforms);
        const text = try arena.print("{s} {s}", .{ what, names });
        try addNote(arena, notes, .{ .index = k.index, .text = text });
    }

    /// Whether `file` has exactly the sections of `o`, by level, number and
    /// title, in order.
    fn readsAs(file: *const spec.SpecFile, o: *const Outline) bool {
        if (file.sections.len != o.entries.items.len) return false;
        for (file.sections, o.entries.items, o.numbers) |s, x, n| {
            if (s.level != x.level or !std.mem.eql(u8, s.number, n)) return false;
            if (!std.mem.eql(u8, s.title, x.title)) return false;
        }
        return true;
    }

    /// Stops the command, with status 2, unless `content`, the new text of the
    /// outline `o`, reads back with exactly the sections `o` holds. Lines
    /// moved from one file to another can read differently there: a `---`
    /// that was prose after one file's separator becomes the separator of a
    /// file without one, and the sections above it its context.
    fn expectReadsBack(e: *Editor, o: *const Outline, content: []const u8) Error!void {
        const arena = e.ctx.arena;
        var found: diag.List = .empty;
        defer found.deinit(arena);
        const flavor = e.proj.config.markdown_flavor;
        const file = try spec.parse(arena, o.path, content, flavor, &found);
        if (readsAs(&file, o)) return;
        const separator_moved = o.entries.items.len > 0 and file.separator != null and
            (file.sections.len == 0 or file.separator.? > file.sections[0].line - 1);
        if (separator_moved) {
            const msg = "a --- line moved into {s} would become its separator, and the sections " ++
                "above it context; nothing was changed";
            return e.stop(2, msg, .{o.path});
        }
        const msg = "{s} would not read back with the sections planned; nothing was changed";
        return e.stop(2, msg, .{o.path});
    }

    /// Rewrites, with `rw`, the dependency entries of every spec file and the
    /// references in every source file, and plans writing each file that
    /// changes. `edited` holds the new content of the spec files the command
    /// edits itself; one with a path no spec file has is a file it creates.
    pub fn rewriteAll(e: *Editor, rw: rewrite.Rewriter, edited: []const Write) Error!void {
        const arena = e.ctx.arena;
        for (e.proj.spec_files) |f| {
            const content = for (edited) |w| {
                if (std.mem.eql(u8, w.path, f.path)) break w.content;
            } else f.content;
            try e.rewriteSpec(rw, f.path, f.content, content);
        }
        for (edited) |w| {
            if (e.by_path.get(w.path) == null) try e.rewriteSpec(rw, w.path, "", w.content);
        }
        for (e.proj.source_files) |f| {
            const after = (try rewrite.rewriteReferences(arena, rw, f.content)) orelse continue;
            const final = try e.pending.finalPath(f.path);
            const w: Write = .{ .origin = f.path, .path = final, .content = after };
            try e.pending.writes.append(arena, w);
        }
        try e.writeTargets(edited);
    }

    /// Whether the change deletes the file at `path`, or a directory it is in.
    fn deletes(e: *const Editor, path: []const u8) bool {
        for (e.pending.deletes.items) |d| {
            if (files.isUnder(path, d.path)) return true;
        }
        return false;
    }

    /// The planned write of the spec file now at `origin`, if any.
    fn writeOf(e: *Editor, origin: []const u8) ?*Write {
        for (e.pending.writes.items) |*w| {
            if (std.mem.eql(u8, w.origin, origin)) return w;
        }
        return null;
    }

    /// Writes the targets of the links in the spec files as they will be
    /// once the planned changes are made, and plans the writes that needs.
    fn writeTargets(e: *Editor, edited: []const Write) Error!void {
        const arena = e.ctx.arena;
        var all: std.ArrayList(targets.File) = .empty;
        defer all.deinit(arena);
        var origins: std.ArrayList([]const u8) = .empty;
        defer origins.deinit(arena);
        for (e.proj.spec_files) |f| {
            if (e.deletes(f.path)) continue;
            const final = try e.pending.finalPath(f.path);
            const w = e.writeOf(f.path);
            try all.append(arena, .{
                .after = if (w) |x| x.content else f.content,
                .before = f.content,
                .every = w != null or !std.mem.eql(u8, final, f.path),
                .path = final,
            });
            try origins.append(arena, f.path);
        }
        for (edited) |w| {
            if (e.by_path.get(w.path) != null) continue;
            const planned = e.writeOf(w.path) orelse continue;
            try all.append(arena, .{
                .after = planned.content,
                .before = null,
                .every = true,
                .path = w.path,
            });
            try origins.append(arena, w.path);
        }
        const flavor = e.proj.config.markdown_flavor;
        const written = try targets.write(arena, flavor, all.items, &.{});
        for (all.items, origins.items, written) |f, origin, after| {
            const content = after orelse continue;
            if (e.writeOf(origin)) |w| {
                w.content = content;
                continue;
            }
            const w: Write = .{ .origin = origin, .path = f.path, .content = content };
            try e.pending.writes.append(arena, w);
        }
    }

    /// Rebases the section links in the lines of `block`, those in its
    /// reasons too, sections moving between the spec files `j` names: a link
    /// without a path meant the file they leave, and one with the path of the
    /// file they land in now needs none.
    pub fn rebaseLinks(e: *Editor, block: []Entry, j: Journey) Allocator.Error!void {
        const arena = e.ctx.arena;
        for (block) |*entry| {
            const origin = entry.origin orelse continue;
            const file = &e.specs[origin.file];
            const heading = file.sections[origin.index].line;
            const body = try arena.dupe([]const u8, entry.body);
            lines: for (body, 0..) |*line, k| {
                const n: u32 = heading + 1 + @as(u32, @intCast(k));
                line.* = try rebaseLine(arena, line.*, file.linksOn(n), j);
                const reason = file.reasonOn(n) orelse continue :lines;
                const text = try rebaseLine(arena, reason.text, reason.links, j);
                if (std.mem.eql(u8, text, reason.text)) continue :lines;
                line.* = try rewrite.withReason(arena, line.*, reason, text);
            }
            entry.body = body;
            // A block whose keys change is written anew from these lines.
            if (entry.block) |*b| {
                const inner = try arena.dupe([]const u8, b.inner);
                for (body[b.open + 1 .. b.close], inner) |line, *l| {
                    l.* = std.mem.trimEnd(u8, line, "\r\n");
                }
                b.inner = inner;
            }
        }
    }

    /// Rewrites the dependency entries of the spec file at `path`, which will
    /// hold `content`, and plans writing it when that differs from `original`.
    fn rewriteSpec(
        e: *Editor,
        rw: rewrite.Rewriter,
        path: []const u8,
        original: []const u8,
        content: []const u8,
    ) Error!void {
        const arena = e.ctx.arena;
        var found: diag.List = .empty;
        defer found.deinit(arena);
        const flavor = e.proj.config.markdown_flavor;
        const file = try spec.parse(arena, path, content, flavor, &found);
        // The rewriting skips a metadata block that is never closed or does
        // not parse, though check still reads its dependency entries; a file
        // with one that names a change is refused rather than left stale.
        if (e.by_path.get(path)) |i| {
            if (!e.rewritable(i) and namesChange(rw, &file)) return e.refuse(i);
        }
        const raw = try rewrite.splitLines(arena, content);
        const after = (try rewrite.rewriteSpec(arena, rw, &file, raw)) orelse content;
        if (std.mem.eql(u8, after, original)) return;
        if (e.by_path.get(path)) |i| {
            if (!e.rewritable(i)) return e.refuse(i);
        }
        const final = try e.pending.finalPath(path);
        try e.pending.writes.append(arena, .{ .origin = path, .path = final, .content = after });
    }

    /// Makes the planned changes, then prints what changed.
    fn commit(e: *Editor) Error!void {
        const status = try e.pending.make();
        if (status != 0) {
            e.status = status;
            return error.Stopped;
        }
        try e.report();
    }

    /// Prints the new address of each moved section, then, sorted, the new
    /// path of each file that was moved or written, whatever it holds, and
    /// the path of each file that was deleted. What changed in the cells of
    /// moved sections goes to stderr.
    fn report(e: *Editor) Error!void {
        const arena = e.ctx.arena;
        for (e.notes.items) |n| try e.ctx.stderr.print("specrail: {s}\n", .{n});
        for (e.addresses.items) |a| try e.ctx.stdout.print("{s}\n", .{a});
        var touched: std.ArrayList([]const u8) = .empty;
        defer touched.deinit(arena);
        try touched.appendSlice(arena, e.pending.moved.items);
        for (e.pending.writes.items) |w| try touched.append(arena, w.path);
        for (e.pending.deletes.items) |d| {
            if (!d.directory) try touched.append(arena, d.path);
        }
        std.mem.sort([]const u8, touched.items, {}, lessThan);
        for (touched.items, 0..) |path, i| {
            const repeat = i > 0 and std.mem.eql(u8, path, touched.items[i - 1]);
            if (!repeat) try e.ctx.stdout.print("{s}\n", .{path});
        }
    }
};

/// A small project for the tests of the commands built on this engine.
pub const fixture = struct {
    const sandbox = @import("../testing/sandbox.zig");
    const testing = std.testing;
    const WriteError = Io.Dir.CreateDirPathError || Io.Dir.WriteFileError;
    const ExpectError = error{ TestExpectedEqual, TestUnexpectedResult };

    /// The spec file most tests edit.
    pub const login_path = "specs/auth/login.spec.md";

    /// Its content.
    pub const login =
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
        \\# § 2 Logout
        \\
        \\It MUST log out.
        \\
    ;

    /// A spec file of planned work, whose sections inherit the status of
    /// the first.
    pub const later_path = "specs/later.spec.md";

    /// Its content.
    pub const later =
        \\# § 1 Later
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\## § 1.1 Soon
        \\```toml
        \\x-owner = "a"
        \\```
        \\It MUST come soon.
        \\
    ;

    /// The `specrail.toml` of `clientsProject`: three platforms, and the
    /// groups `mobile`, of iOS and Android, and `clients`, of all three.
    pub const clients_toml =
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
        \\[[platforms]]
        \\name    = "windows"
        \\include = ["windows/**"]
        \\
        \\[[platforms]]
        \\name    = "mobile"
        \\members = ["ios", "android"]
        \\
        \\[[platforms]]
        \\name    = "clients"
        \\members = ["ios", "android", "windows"]
        \\
    ;

    /// The spec file of `clientsProject`.
    pub const clients_path = "specs/clients.spec.md";

    /// A project with three platforms and two groups of them: leaves for
    /// every client but Android, one planned on Windows; leaves for mobile
    /// clients, one planned on Android; and server leaves, without a scope.
    pub fn clientsProject(s: *sandbox.Sandbox) WriteError!void {
        try s.write("specrail.toml", clients_toml);
        try s.write(clients_path,
            \\# § 1 Clients
            \\```toml
            \\platforms        = ["clients"]
            \\excluded_android = "Not on Android"
            \\status_windows   = "planned"
            \\```
            \\## § 1.1 Tray
            \\
            \\It MUST sit in the tray.
            \\## § 1.2 Menus
            \\
            \\It MUST show menus.
            \\## § 1.3 Touch
            \\```toml
            \\excluded_windows = "No touch on Windows"
            \\```
            \\It MUST take touch.
            \\# § 2 Mobile
            \\```toml
            \\platforms = ["mobile"]
            \\```
            \\## § 2.1 Push
            \\```toml
            \\status_android = "planned"
            \\```
            \\It MUST push.
            \\# § 3 Server
            \\## § 3.1 Health
            \\
            \\It MUST report health.
            \\## § 3.2 Logs
            \\
            \\It MUST keep logs.
            \\
        );
        try s.write("ios/ClientTests.swift",
            \\// specrail: verifies specs/clients.spec.md § 1.1 Tray
            \\// specrail: verifies specs/clients.spec.md § 1.2 Menus
            \\// specrail: verifies specs/clients.spec.md § 1.3 Touch
            \\// specrail: verifies specs/clients.spec.md § 2.1 Push
            \\
        );
        try s.write("server/health_test.go",
            \\// specrail: verifies specs/clients.spec.md § 3.1 Health
            \\// specrail: verifies specs/clients.spec.md § 3.2 Logs
            \\
        );
    }

    /// A project with a root file, a parent file and its directory, a
    /// dependency entry and references.
    pub fn authProject(s: *sandbox.Sandbox) WriteError!void {
        try s.write("specrail.toml", "spec_root = \"specs\"\n");
        try s.write("specs/root.spec.md", "Root context.\n");
        try s.write("specs/auth.spec.md", "Auth context.\n");
        try s.write(login_path, login);
        try s.write("specs/other.spec.md",
            \\# § 1 Waits
            \\```toml
            \\dependencies = ["specs/auth/login.spec.md § 1.2 Google"]
            \\```
            \\It MUST wait.
            \\
        );
        try s.write("src/t.zig",
            \\// specrail: verifies specs/auth/login.spec.md § 1.1 Password
            \\// specrail: verifies specs/auth/login.spec.md § 1.2 Google
            \\// specrail: verifies specs/auth/login.spec.md § 2 Logout
            \\// specrail: verifies specs/other.spec.md § 1 Waits
            \\
        );
    }

    /// Expects `specrail check` to pass, and shows its output when it does
    /// not.
    pub fn expectChecks(s: *sandbox.Sandbox) (Allocator.Error || ExpectError)!void {
        const o = try s.runAtRoot(&.{"check"});
        if (o.code != 0) std.debug.print("{s}{s}", .{ o.stdout, o.stderr });
        try testing.expectEqual(@as(u8, 0), o.code);
    }

    /// Expects the project `authProject` made to be as it was.
    pub fn expectUnchanged(s: *sandbox.Sandbox) (Io.Dir.ReadFileAllocError || ExpectError)!void {
        try testing.expectEqualStrings(login, try s.read(login_path));
        try testing.expectEqualStrings("Auth context.\n", try s.read("specs/auth.spec.md"));
        const t = try s.read("src/t.zig");
        const logout = "// specrail: verifies specs/auth/login.spec.md § 2 Logout\n";
        try sandbox.expectContains(t, logout);
        try sandbox.expectContains(t, "// specrail: verifies specs/other.spec.md § 1 Waits\n");
    }
};

/// What the fuzz tests of the commands built on this engine share: a made-up
/// project held in memory, an editor for it, and the properties every edit
/// keeps.
pub const fuzzed = struct {
    const fmt = @import("fmt.zig");
    const fuzzing = @import("../testing/fuzzing.zig");
    const testing = std.testing;
    const ExpectError = error{ TestExpectedEqual, TestUnexpectedResult };

    /// The project root: a directory that does not exist, so that the one
    /// thing planning asks of the disk, whether a path exists, finds nothing.
    const root = "/nonexistent/specrail-fuzz";

    /// A command's context, its output kept in memory.
    pub fn context(arena: Allocator) Allocator.Error!*cli.Ctx {
        const out = try arena.create(Io.Writer.Allocating);
        out.* = .init(arena);
        const err = try arena.create(Io.Writer.Allocating);
        err.* = .init(arena);
        const ctx = try arena.create(cli.Ctx);
        ctx.* = .{
            .arena = arena,
            .io = testing.io,
            .stdout = &out.writer,
            .stderr = &err.writer,
            .cwd = root,
            .now = 20774 * 86400,
        };
        return ctx;
    }

    /// A made-up project: two spec files, and a source file that references
    /// them.
    pub fn madeUp(smith: *testing.Smith, arena: Allocator) Allocator.Error!project.Project {
        const specs = try arena.alloc(project.SourceFile, fuzzing.spec_paths.len);
        for (specs, fuzzing.spec_paths) |*f, path| {
            f.* = .{ .path = path, .content = try fuzzing.specText(smith, arena) };
        }
        const sources = try arena.alloc(project.SourceFile, 1);
        sources[0] = .{ .path = "src/t.zig", .content = try fuzzing.sourceText(smith, arena) };
        const declared: []const config.Platform = if (smith.value(bool))
            &fuzzing.platforms
        else
            &.{};
        return .{
            .root = root,
            .config = .{ .spec_root = "specs", .platforms = declared },
            .spec_files = specs,
            .source_files = sources,
        };
    }

    /// A section of a spec file the editor can rewrite, in reference form;
    /// null when there is none.
    pub fn pickSection(
        smith: *testing.Smith,
        arena: Allocator,
        e: *const Editor,
    ) Allocator.Error!?[]const u8 {
        const fi = smith.index(e.specs.len);
        const file = &e.specs[fi];
        if (!e.rewritable(fi) or file.sections.len == 0) return null;
        const s = file.sections[smith.index(file.sections.len)];
        const parts = .{ file.path, refs.section_sign, s.number, s.title };
        return try arena.print("{s} {s} {s} {s}", parts);
    }

    /// Whether the changes `e` planned delete the file at `path`.
    fn deleted(e: *const Editor, path: []const u8) bool {
        for (e.pending.deletes.items) |d| {
            if (files.isUnder(path, d.path)) return true;
        }
        return false;
    }

    /// The project once the changes `e` planned are made.
    pub fn applied(arena: Allocator, e: *const Editor) Allocator.Error!project.Project {
        var specs: std.ArrayList(project.SourceFile) = .empty;
        errdefer specs.deinit(arena);
        var sources: std.ArrayList(project.SourceFile) = .empty;
        errdefer sources.deinit(arena);
        for (e.proj.spec_files) |f| {
            if (deleted(e, f.path)) continue;
            const path = try e.pending.finalPath(f.path);
            try specs.append(arena, .{ .path = path, .content = f.content });
        }
        for (e.proj.source_files) |f| {
            const path = try e.pending.finalPath(f.path);
            try sources.append(arena, .{ .path = path, .content = f.content });
        }
        writes: for (e.pending.writes.items) |w| {
            for ([_]*std.ArrayList(project.SourceFile){ &specs, &sources }) |list| {
                files: for (list.items) |*f| {
                    if (!std.mem.eql(u8, f.path, w.path)) continue :files;
                    f.content = w.content;
                    continue :writes;
                }
            }
            // Only spec files are created.
            try specs.append(arena, .{ .path = w.path, .content = w.content });
        }
        return .{
            .root = root,
            .config = e.proj.config,
            .spec_files = try specs.toOwnedSlice(arena),
            .source_files = try sources.toOwnedSlice(arena),
        };
    }

    fn parsed(arena: Allocator, proj: project.Project) Allocator.Error![]spec.SpecFile {
        var found: diag.List = .empty;
        defer found.deinit(arena);
        const out = try arena.alloc(spec.SpecFile, proj.spec_files.len);
        for (proj.spec_files, out) |f, *file| {
            file.* = try spec.parse(arena, f.path, f.content, .default, &found);
        }
        return out;
    }

    /// Whether `form` names a section of `specs` exactly.
    fn namesExactly(specs: []const spec.SpecFile, form: refs.Form) bool {
        for (specs) |file| {
            if (!std.mem.eql(u8, file.path, form.path)) continue;
            for (file.sections) |s| {
                const same_title = std.mem.eql(u8, s.title, form.title);
                if (same_title and std.mem.eql(u8, s.number, form.number)) return true;
            }
        }
        return false;
    }

    /// How many references, citations, dependency entries and links in
    /// reasons in `proj` name a section exactly.
    pub fn exactNames(arena: Allocator, proj: project.Project) Allocator.Error!usize {
        return countNames(arena, proj, .every_file);
    }

    /// Whose citations and dependency entries `countNames` counts.
    pub const Within = enum {
        every_file,
        /// Only the spec files fmt may rewrite: those whose section tree it
        /// can build, without duplicate headings.
        rewritable_files,
    };

    /// How many references, and citations, dependency entries and links in
    /// reasons in the spec files `within` names, in `proj` name a section
    /// exactly.
    pub fn countNames(
        arena: Allocator,
        proj: project.Project,
        within: Within,
    ) Allocator.Error!usize {
        const specs = try parsed(arena, proj);
        var count: usize = 0;
        for (proj.source_files) |f| {
            for (try refs.scanText(arena, f.content)) |found| {
                if (namesLine(specs, found.ref)) count += 1;
            }
        }
        files: for (specs) |file| {
            const left_alone = file.broken or file.duplicate;
            if (within == .rewritable_files and left_alone) continue :files;
            for (file.citations) |c| {
                if (namesLine(specs, c.ref)) count += 1;
            }
            sections: for (file.sections) |s| {
                const m = s.metadata orelse continue :sections;
                for (m.dependencies) |d| {
                    if (namesExactly(specs, d.form)) count += 1;
                }
            }
            for (file.reasons) |r| {
                links_in: for (r.links) |l| {
                    var form = switch (l.link.names) {
                        .section => |form| form,
                        else => continue :links_in,
                    };
                    if (form.path.len == 0) form.path = file.path;
                    if (namesExactly(specs, form)) count += 1;
                }
            }
        }
        return count;
    }

    /// Whether a reference or citation parses and names a section of `specs`
    /// exactly.
    fn namesLine(specs: []const spec.SpecFile, ref: refs.LineRef) bool {
        return switch (ref.result) {
            .ok => |form| namesExactly(specs, form),
            .err => false,
        };
    }

    fn lessThanText(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    /// Every section title in `proj`, sorted, to compare as a multiset.
    pub fn titles(arena: Allocator, proj: project.Project) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(arena);
        for (try parsed(arena, proj)) |file| {
            for (file.sections) |s| try out.append(arena, s.title);
        }
        std.mem.sort([]const u8, out.items, {}, lessThanText);
        return out.toOwnedSlice(arena);
    }

    /// Every heading in `proj`, file by file: its path, level and title.
    pub fn outlineOf(arena: Allocator, proj: project.Project) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(arena);
        for (try parsed(arena, proj)) |file| {
            for (file.sections) |s| {
                try out.print(arena, "{s} {d} {s}\n", .{ file.path, s.level, s.title });
            }
        }
        return out.toOwnedSlice(arena);
    }

    /// How many non-blank lines the spec files of `proj` hold, other than
    /// headings, separators and metadata blocks: the prose and context that
    /// an edit moves, and never adds or drops. An edit may write a metadata
    /// block anew, so its lines are counted by `metadataKeys` instead.
    pub fn proseLines(arena: Allocator, proj: project.Project) Allocator.Error!usize {
        var count: usize = 0;
        for (try parsed(arena, proj)) |file| {
            const in_block = try arena.alloc(bool, file.lines.len);
            @memset(in_block, false);
            sections: for (file.sections) |s| {
                const m = s.metadata orelse continue :sections;
                if (m.close_line > 0) @memset(in_block[m.line - 1 .. m.close_line], true);
            }
            for (file.lines, in_block) |l, b| {
                if (!b and !isBlank(l)) count += 1;
            }
            count -= file.sections.len + @intFromBool(file.separator != null);
        }
        return count;
    }

    /// How many keys the metadata blocks of `proj` hold, in the blocks that
    /// can be read.
    pub fn metadataKeys(arena: Allocator, proj: project.Project) Allocator.Error!usize {
        var count: usize = 0;
        for (try parsed(arena, proj)) |file| {
            sections: for (file.sections) |s| {
                const m = s.metadata orelse continue :sections;
                if (m.close_line == 0) continue :sections;
                const inner = file.lines[m.line .. m.close_line - 1];
                const read = (try blocks.entries(arena, inner, "\n")) orelse continue :sections;
                count += read.len;
            }
        }
        return count;
    }

    /// Each section's title and effective status, one `<title> <status>` line
    /// each, sorted, to compare as a multiset; null when the `status` of some
    /// section is not a status, which an edit leaves for its author to fix.
    pub fn statuses(arena: Allocator, proj: project.Project) Allocator.Error!?[]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(arena);
        for (try parsed(arena, proj)) |file| {
            for (file.sections) |s| {
                if (s.metadata) |m| {
                    if (m.close_line == 0) return null;
                    const inner = file.lines[m.line .. m.close_line - 1];
                    const read = (try blocks.entries(arena, inner, "\n")) orelse return null;
                    for (read) |e| {
                        if (std.mem.eql(u8, e.key, "status") and m.status == null) return null;
                    }
                }
                try out.append(arena, try arena.print("{s} {s}", .{ s.title, s.effective.name() }));
            }
        }
        std.mem.sort([]const u8, out.items, {}, lessThanText);
        return try out.toOwnedSlice(arena);
    }

    /// Whether `cells` names each cell's section by its title.
    pub const Titles = enum { titled, untitled };

    /// Each cell of each section with a scope, one `<title> <platform>
    /// <status>` line each, with an empty title when `naming` is
    /// `untitled`, sorted, to compare as a multiset; null when `statuses` is.
    pub fn cells(
        arena: Allocator,
        proj: project.Project,
        naming: Titles,
    ) Allocator.Error!?[]const []const u8 {
        _ = (try statuses(arena, proj)) orelse return null;
        const declared = proj.config.platforms;
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(arena);
        for (try parsed(arena, proj)) |*file| {
            var found: diag.List = .empty;
            const scopes = try platforms.resolve(arena, file, declared, &found);
            sections: for (file.sections, scopes, 0..) |s, scope, i| {
                const set = scope orelse continue :sections;
                var it = set.iterator(.{});
                while (it.next()) |p| {
                    const status = platforms.cellStatus(file, i, declared[p].name).name();
                    const title = if (naming == .titled) s.title else "";
                    const name = declared[p].name;
                    try out.append(arena, try arena.print("{s} {s} {s}", .{ title, name, status }));
                }
            }
        }
        std.mem.sort([]const u8, out.items, {}, lessThanText);
        return try out.toOwnedSlice(arena);
    }

    /// Expects every line of `before` in `after`, as many times, as `cells`
    /// gives them: each cell kept, with its status. A section can gain cells.
    pub fn expectCellsKept(
        before: ?[]const []const u8,
        after: ?[]const []const u8,
    ) ExpectError!void {
        const was = before orelse return;
        const now = after orelse return error.TestUnexpectedResult;
        var k: usize = 0;
        for (was) |line| {
            while (k < now.len and std.mem.order(u8, now[k], line) == .lt) k += 1;
            if (k == now.len or !std.mem.eql(u8, now[k], line)) {
                std.debug.print("lost the cell '{s}'\n", .{line});
                return error.TestUnexpectedResult;
            }
            k += 1;
        }
    }

    /// How many errors check reports in the platforms keys of `proj`.
    pub fn scopeErrors(arena: Allocator, proj: project.Project) Allocator.Error!usize {
        var count: usize = 0;
        for (try parsed(arena, proj)) |*file| {
            var found: diag.List = .empty;
            _ = try platforms.resolve(arena, file, proj.config.platforms, &found);
            for (found.items) |d| count += @intFromBool(d.severity == .err);
        }
        return count;
    }

    /// Expects `after` to hold the lines `expected` holds, as `statuses`
    /// gives them; nothing when `expected` is null.
    pub fn expectStatuses(
        arena: Allocator,
        expected: ?[]const []const u8,
        after: project.Project,
    ) (Allocator.Error || ExpectError)!void {
        const want = expected orelse return;
        const got = (try statuses(arena, after)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try testing.expectEqualStrings(w, g);
    }

    /// Expects what every edit keeps: the references and dependency entries
    /// that named a section exactly still do, and no prose or metadata key is
    /// lost but an exclusion the edit `e` says it took out, which check would
    /// report where the section is now.
    pub fn expectKept(
        arena: Allocator,
        before: project.Project,
        after: project.Project,
        e: *const Editor,
    ) (Allocator.Error || ExpectError)!void {
        // An exclusion taken out takes the links in its reason with it.
        const named = try exactNames(arena, after) + reason_links_max * droppedExclusions(e);
        try testing.expect(named >= try exactNames(arena, before));
        try testing.expectEqual(try proseLines(arena, before), try proseLines(arena, after));
        const keys = try metadataKeys(arena, after) + droppedExclusions(e);
        try testing.expect(keys >= try metadataKeys(arena, before));
        try testing.expect(try scopeErrors(arena, after) <= try scopeErrors(arena, before));
    }

    /// The most links that a reason made up for a fuzz test has.
    const reason_links_max = 2;

    /// How many exclusions the edit `e` says it took out.
    fn droppedExclusions(e: *const Editor) usize {
        var count: usize = 0;
        for (e.notes.items) |n| {
            const said = std.mem.find(u8, n, " no longer excludes ") != null and
                std.mem.endsWith(u8, n, ", which its new place does not have");
            count += @intFromBool(said);
        }
        return count;
    }

    /// Expects `address` to name a section of `proj` exactly, and that
    /// section's spec file to be rewritable, and numbered in order when the
    /// edit numbered it by position.
    pub fn expectLanded(
        arena: Allocator,
        proj: project.Project,
        address: []const u8,
        numbers: Numbers,
    ) (Allocator.Error || ExpectError)!void {
        const form = switch (refs.parseForm(address, .required)) {
            .ok => |f| f,
            .err => return error.TestUnexpectedResult,
        };
        const specs = try parsed(arena, proj);
        try testing.expect(namesExactly(specs, form));
        for (specs) |*file| {
            if (!std.mem.eql(u8, file.path, form.path)) continue;
            try testing.expect(!file.broken);
            try testing.expect(!file.duplicate);
            if (numbers == .by_position) try testing.expect(!try fmt.outOfOrder(arena, file));
        }
    }

    /// Shows the project before and after an edit, for a failure.
    pub fn show(before: project.Project, after: project.Project) void {
        for ([_]project.Project{ before, after }, [_][]const u8{ "before", "after" }) |p, when| {
            const all = [_][]const project.SourceFile{ p.spec_files, p.source_files };
            for (all) |list| {
                for (list) |f| std.debug.print("--- {s} {s}\n{s}\n", .{ when, f.path, f.content });
            }
        }
    }
};
