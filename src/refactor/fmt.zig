//! `specrail fmt`: puts spec files into canonical form. It renumbers sections
//! by position, and rewrites the references, citations and dependency
//! entries that name them so that they keep naming the same sections. It
//! never edits prose, except for citation lines and links, whose targets it
//! writes as `specs/format/links.spec.md` gives them.

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;

const blocks = @import("../spec/blocks.zig");
const changes = @import("changes.zig");
const cli = @import("../cli.zig");
const config = @import("../config.zig");
const diag = @import("../diag.zig");
const flavors = @import("../markdown/flavors.zig");
const project = @import("../project.zig");
const refs = @import("../spec/refs.zig");
const rewrite = @import("../spec/rewrite.zig");
const spec = @import("../spec/spec.zig");
const targets = @import("targets.zig");
const toml = @import("../spec/toml.zig");

/// Help text for `specrail fmt --help`.
pub const usage =
    \\Usage: specrail fmt [--check [--json]] [<spec file or directory>...]
    \\
    \\Put spec files into canonical form: number sections by position, normalize
    \\headings and metadata blocks, and rewrite the references, citations and
    \\dependency entries that name renumbered sections, anywhere in the project.
    \\A line with neither `verifies` nor `see` after `specrail:` is left as it
    \\is. Given paths, format only those spec files.
    \\
    \\Options:
    \\  --check   Write nothing; report each file that would change, and fail
    \\  --json    With --check, print one JSON object instead of diagnostic lines
    \\  --help    Show this help
    \\
;

/// Command-line options for `specrail fmt`.
pub const Options = struct {
    check: bool = false,
    json: bool = false,
    paths: []const []const u8 = &.{},
};

/// A file whose content fmt changes.
pub const Change = struct {
    path: []const u8,
    before: []const u8,
    after: []const u8,
};

/// Everything fmt would do, worked out before anything is written.
pub const Outcome = struct {
    changes: []const Change,
    /// The errors of the spec files fmt leaves alone.
    diagnostics: []const diag.Diagnostic,
};

/// How the sections of a spec file that fmt formats are renumbered.
const Plan = struct {
    file: *const spec.SpecFile,
    /// The new number of each section, by index.
    numbers: []const []const u8,
};

/// Works out what references and dependency entries should say.
const Renamer = struct {
    /// The spec files fmt formats, by path.
    plans: std.StringHashMapUnmanaged(Plan) = .empty,

    /// The number `form` should carry; null when it names no formatted file.
    /// A form that matches a heading exactly follows it; a stale one whose
    /// title matches exactly one section follows that section, when it sits
    /// under the parent that the form's number points into.
    fn number(r: *const Renamer, form: refs.Form) ?[]const u8 {
        const target = r.plans.get(form.path) orelse return null;
        const secs = target.file.sections;
        for (secs, 0..) |s, i| {
            const same_number = std.mem.eql(u8, s.number, form.number);
            if (same_number and std.mem.eql(u8, s.title, form.title)) return target.numbers[i];
        }
        var only: ?usize = null;
        for (secs, 0..) |s, i| {
            if (!std.mem.eql(u8, s.title, form.title)) continue;
            if (only != null) return form.number;
            only = i;
        }
        const i = only orelse return form.number;
        return if (spec.underParentOf(secs, i, form.number)) target.numbers[i] else form.number;
    }

    /// The path of the formatted file `form` names: its own path, or else
    /// the one it names once `/` replaces each `\` in it. Null for none.
    fn targetPath(r: *const Renamer, form: refs.Form) ?[]const u8 {
        if (r.plans.contains(form.path)) return form.path;
        var paths = r.plans.keyIterator();
        while (paths.next()) |path| {
            if (refs.namesWithSlashes(form.path, path.*)) return path.*;
        }
        return null;
    }

    /// What `form` should say: its file's path, written with `/`, and the
    /// number its section now has.
    fn replace(context: *const anyopaque, form: refs.Form) ?rewrite.Replacement {
        const r: *const Renamer = @ptrCast(@alignCast(context));
        var named = form;
        named.path = r.targetPath(form) orelse return null;
        return .{ .path = named.path, .number = r.number(named).? };
    }

    fn rewriter(r: *const Renamer) rewrite.Rewriter {
        return .{ .context = r, .replaceFn = replace };
    }
};

/// Whether `lines`, as `SpecFile.lines` holds them, are all blank, as the
/// parser judges them: a carriage return left inside a line is content.
fn allBlank(lines: []const []const u8) bool {
    for (lines) |l| {
        if (!spec.isBlank(l)) return false;
    }
    return true;
}

/// Whether `lines`, as `SpecFile.lines` holds them, hold anything but blank
/// lines and the `---` lines fmt drops.
fn contentBefore(lines: []const []const u8, dropped: Dropped) bool {
    for (lines, 0..) |l, i| {
        const gone = i >= dropped.start and i < dropped.end and spec.isSeparator(l);
        if (!gone and !spec.isBlank(l)) return true;
    }
    return false;
}

/// A run of lines, by index, from `start` up to `end`.
const Dropped = struct {
    start: usize,
    end: usize,
};

/// The lines whose `---` lines fmt drops: none, or, when the separator has
/// nothing but blank lines before it, the separator and every `---` line
/// after it up to the first other content. Dropping only the separator would
/// make the next `---` line the separator, with nothing before it either, and
/// fmt would not be idempotent. `lines` are as `SpecFile.lines` holds them,
/// so that a `---` line is judged as the parser judged it, without the
/// carriage returns it takes off.
fn droppedSeparators(lines: []const []const u8, separator: ?usize) Dropped {
    const sep = separator orelse return .{ .start = 0, .end = 0 };
    if (!allBlank(lines[0..sep])) return .{ .start = 0, .end = 0 };
    var end = sep;
    while (end < lines.len) : (end += 1) {
        if (!spec.isBlank(lines[end]) and !spec.isSeparator(lines[end])) break;
    }
    return .{ .start = sep, .end = end };
}

/// The number each section gets from its position.
fn positions(arena: Allocator, file: *const spec.SpecFile) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, file.sections.len);
    errdefer arena.free(out);
    var numbering: spec.Numbering = .{};
    for (file.sections, out) |s, *n| n.* = try numbering.next(arena, s.level);
    return out;
}

const isKnown = blocks.isKnown;

/// Writes one spec file in canonical form.
const Formatter = struct {
    arena: Allocator,
    rewriter: rewrite.Rewriter,
    plan: Plan,
    /// The line ending the file uses.
    newline: []const u8,
    /// The `[[platforms]]` entries, to tell a platform's name from a
    /// misspelling, which check reports.
    declared: []const config.Platform = &.{},
    out: std.ArrayList(u8) = .empty,

    fn file(f: *const Formatter) *const spec.SpecFile {
        return f.plan.file;
    }

    /// The whole file, from its lines.
    fn format(f: *Formatter, raw: []const []const u8) Allocator.Error![]const u8 {
        const secs = f.file().sections;
        // The lines as the parser read them, to judge them as it did.
        const texts = f.file().lines;
        const heading_of = try f.arena.alloc(?usize, raw.len);
        defer f.arena.free(heading_of);
        @memset(heading_of, null);
        for (secs, 0..) |s, i| heading_of[s.line - 1] = i;
        const first: ?usize = if (secs.len > 0) secs[0].line - 1 else null;
        const separator = f.file().separator;
        var dropped = droppedSeparators(texts, separator);
        if (try f.promotesSeparator(raw, dropped)) dropped = .{ .start = 0, .end = 0 };
        // Whether a separator is missing is decided after dropping one, which
        // can leave content before the first section.
        const kept = separator != null and dropped.start == dropped.end;
        const add_separator = !kept and first != null and
            contentBefore(texts[0..first.?], dropped);
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (i >= dropped.start and i < dropped.end and spec.isSeparator(texts[i])) continue;
            const si = heading_of[i] orelse {
                try f.out.appendSlice(f.arena, raw[i]);
                continue;
            };
            if (add_separator and i == first.?) try f.out.print(
                f.arena,
                "{s}---{s}",
                .{ f.newline, f.newline },
            );
            const s = secs[si];
            try f.out.appendNTimes(f.arena, '#', s.level);
            try f.out.print(
                f.arena,
                " § {s} {s}{s}",
                .{ f.plan.numbers[si], s.title, rewrite.ending(raw[i]) },
            );
            const m = s.metadata orelse continue;
            // The block starts on the line after its opening fence; blank lines
            // between the heading and the block are dropped with it.
            const close = m.close_line - 1;
            try f.block(si, raw[m.line - 1 .. close + 1], raw[close + 1 ..]);
            i = close;
        }
        return f.out.toOwnedSlice(f.arena);
    }

    /// Whether dropping the `---` lines in `dropped` would make a later `---`
    /// line the separator, and so turn the sections above it into context.
    fn promotesSeparator(
        f: *Formatter,
        raw: []const []const u8,
        dropped: Dropped,
    ) Allocator.Error!bool {
        if (dropped.start == dropped.end) return false;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(f.arena);
        for (raw, f.file().lines, 0..) |l, t, i| {
            const gone = i >= dropped.start and i < dropped.end and spec.isSeparator(t);
            if (!gone) try text.appendSlice(f.arena, l);
        }
        var found: diag.List = .empty;
        defer found.deinit(f.arena);
        const without = try spec.parse(
            f.arena,
            f.file().path,
            text.items,
            f.file().flavor,
            &found,
        );
        return without.separator != null;
    }

    /// Writes a section's metadata block in canonical form. `fences` are the
    /// block's lines, fences included, and `rest` the lines after them. A
    /// block left with no keys goes, unless another `toml` block follows it,
    /// which would take its place; then it stays, empty.
    fn block(
        f: *Formatter,
        si: usize,
        fences: []const []const u8,
        rest: []const []const u8,
    ) Allocator.Error!void {
        const m = f.file().sections[si].metadata.?;
        // The lines between the fences as the parser reads them: a carriage
        // return it drops from the end of a line, if kept in a value, would
        // join the line ending once written, and change the value.
        const lines = f.file().lines[m.line .. m.close_line - 1];
        const last_ending = rewrite.ending(fences[fences.len - 1]);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(f.arena);
        for (lines, 0..) |l, k| {
            if (k > 0) try text.appendSlice(f.arena, f.newline);
            try text.appendSlice(f.arena, l);
        }
        const doc = switch (try toml.parse(f.arena, text.items)) {
            .ok => |d| d,
            // Not expected, since the file is not broken; the block stays as written.
            .err => {
                for (fences) |l| try f.out.appendSlice(f.arena, l);
                return;
            },
        };
        var keys: std.ArrayList(toml.Entry) = .empty;
        defer keys.deinit(f.arena);
        const redundant = f.redundantStatus(si, doc);
        for (doc.entries) |e| {
            if (redundant and std.mem.eql(u8, e.key, "status")) continue;
            if (f.redundantPlatformStatus(si, e)) continue;
            try keys.append(f.arena, e);
        }
        blocks.sortEntries(keys.items);
        if (keys.items.len == 0) {
            // Removing the block would make the next one the metadata block.
            if (spec.tomlBlockFollows(rest)) {
                try f.out.print(f.arena, "```toml{s}```{s}", .{ f.newline, last_ending });
            }
            return;
        }
        var width: usize = 0;
        for (keys.items) |e| width = @max(width, e.key.len);
        try f.out.print(f.arena, "```toml{s}", .{f.newline});
        for (keys.items) |e| {
            try f.out.appendSlice(f.arena, e.key);
            try f.out.appendNTimes(f.arena, ' ', width - e.key.len);
            try f.out.print(f.arena, " = {s}{s}", .{ try f.value(e), f.newline });
        }
        try f.out.print(f.arena, "```{s}", .{last_ending});
    }

    /// Whether the section's `status = "done"` or `status = "unverified"`
    /// changes nothing, because the section would have that status without
    /// it. An explicit `done` under an unverified ancestor is kept: it says
    /// that the section has its test.
    fn redundantStatus(f: *const Formatter, si: usize, doc: toml.Document) bool {
        const e = doc.get("status") orelse return false;
        if (e.value != .string) return false;
        const status = spec.Status.parse(e.value.string) orelse return false;
        if (status != .done and status != .unverified) return false;
        const s = f.file().sections[si];
        const inherited: spec.Status = if (s.parent) |p| f.file().sections[p].effective else .done;
        return inherited == status;
    }

    /// Whether `e`, a `status_<platform>` entry of `done` or `unverified`,
    /// changes nothing, because the section's status for that platform alone
    /// would be the same without it. A cell takes the less finished of that
    /// and the section's status, so it changes no cell either. One that names
    /// no declared platform is kept, for check to report.
    fn redundantPlatformStatus(f: *const Formatter, si: usize, e: toml.Entry) bool {
        const k = spec.splitKey(e.key) orelse return false;
        if (k.base != .status or e.value != .string) return false;
        const status = spec.Status.parse(e.value.string) orelse return false;
        if (status != .done and status != .unverified) return false;
        const declared = for (f.declared) |p| {
            if (std.mem.eql(u8, p.name, k.platform)) break p;
        } else return false;
        if (declared.isGroup()) return false;
        const sections = f.file().sections;
        const parent = sections[si].parent orelse return status == .done;
        return spec.platformStatus(sections, parent, k.platform).status == status;
    }

    fn value(f: *const Formatter, e: toml.Entry) Allocator.Error![]const u8 {
        if (std.mem.eql(u8, e.key, "dependencies") and e.value == .array) {
            return f.dependencies(e.value.array);
        }
        if (std.mem.eql(u8, e.key, "platforms") and e.value == .array) {
            return f.names(e.value.array);
        }
        if (spec.isReason(e.key) and e.value == .string) {
            const text = e.value.string;
            const path = f.file().path;
            const new = try rewrite.rewriteReason(f.arena, f.rewriter, path, text, .canonical);
            return rewrite.basicString(f.arena, new orelse text);
        }
        if (isKnown(e.key) and e.value == .string) {
            return rewrite.basicString(f.arena, e.value.string);
        }
        return e.text;
    }

    /// The names of `platforms` on one line, as basic strings, so that
    /// `rg` finds a platform's name beside the key.
    fn names(f: *const Formatter, items: []const toml.Item) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(f.arena);
        try out.append(f.arena, '[');
        for (items, 0..) |item, i| {
            if (i > 0) try out.appendSlice(f.arena, ", ");
            const text = if (item.value == .string)
                try rewrite.basicString(f.arena, item.value.string)
            else
                item.text;
            try out.appendSlice(f.arena, text);
        }
        try out.append(f.arena, ']');
        return out.toOwnedSlice(f.arena);
    }

    fn dependencies(f: *const Formatter, items: []const toml.Item) Allocator.Error![]const u8 {
        if (items.len == 0) return "[]";
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(f.arena);
        try out.print(f.arena, "[{s}", .{f.newline});
        for (items) |item| {
            const text = if (item.value == .string)
                try f.dependency(item.value.string)
            else
                item.text;
            try out.print(f.arena, "  {s},{s}", .{ text, f.newline });
        }
        try out.append(f.arena, ']');
        return out.toOwnedSlice(f.arena);
    }

    fn dependency(f: *const Formatter, entry: []const u8) Allocator.Error![]const u8 {
        const rewritten = switch (refs.parseForm(entry, .required)) {
            .ok => |form| (try f.rewriter.rewrite(f.arena, entry, form)) orelse entry,
            .err => entry,
        };
        return rewrite.basicString(f.arena, rewritten);
    }
};

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, item)) return true;
    }
    return false;
}

/// What fmt takes from `specrail.toml`.
pub const Settings = struct {
    /// The `[[platforms]]` entries, to tell a platform's name from a
    /// misspelling, which check reports.
    declared: []const config.Platform,
    /// The Markdown flavor whose anchors the targets of links follow.
    flavor: flavors.Flavor,
};

/// Works out every change fmt makes, without writing anything. `selected`
/// lists the spec files to format; null formats all of them.
pub fn plan(
    arena: Allocator,
    spec_files: []const project.SourceFile,
    source_files: []const project.SourceFile,
    selected: ?[]const []const u8,
    settings: Settings,
) Allocator.Error!Outcome {
    const declared = settings.declared;
    var problems: diag.List = .empty;
    errdefer problems.deinit(arena);
    var renamer: Renamer = .{};
    const parsed = try arena.alloc(spec.SpecFile, spec_files.len);
    for (spec_files, 0..) |f, i| {
        var found: diag.List = .empty;
        defer found.deinit(arena);
        parsed[i] = try spec.parse(arena, f.path, f.content, settings.flavor, &found);
        const chosen = if (selected) |sel| contains(sel, f.path) else true;
        if (!chosen) continue;
        if (parsed[i].broken or parsed[i].duplicate) {
            for (found.items) |d| {
                if (d.severity == .err) try problems.append(arena, d);
            }
            continue;
        }
        const numbers = try positions(arena, &parsed[i]);
        try renamer.plans.put(arena, f.path, .{ .file = &parsed[i], .numbers = numbers });
    }

    const rewriter = renamer.rewriter();
    var planned: std.ArrayList(Change) = .empty;
    errdefer planned.deinit(arena);
    for (spec_files, 0..) |f, i| {
        if (parsed[i].broken or parsed[i].duplicate) continue;
        const raw = try rewrite.splitLines(arena, f.content);
        const after = if (renamer.plans.get(f.path)) |pl| formatted: {
            _ = try rewrite.rewriteCitations(arena, rewriter, &parsed[i], raw);
            _ = try rewrite.rewriteLinks(arena, rewriter, &parsed[i], raw, .canonical);
            var formatter: Formatter = .{
                .arena = arena,
                .rewriter = rewriter,
                .plan = pl,
                .newline = rewrite.fileEnding(raw),
                .declared = declared,
            };
            break :formatted try formatter.format(raw);
        } else (try rewrite.rewriteSpec(arena, rewriter, &parsed[i], raw)) orelse continue;
        if (std.mem.eql(u8, after, f.content)) continue;
        try planned.append(arena, .{ .path = f.path, .before = f.content, .after = after });
    }
    const read: Read = .{ .parsed = parsed, .renamer = &renamer, .spec_files = spec_files };
    try writeTargets(arena, settings.flavor, read, &planned);
    for (source_files) |f| {
        const after = (try rewrite.rewriteReferences(arena, rewriter, f.content)) orelse continue;
        try planned.append(arena, .{ .path = f.path, .before = f.content, .after = after });
    }
    return .{
        .changes = try planned.toOwnedSlice(arena),
        .diagnostics = try problems.toOwnedSlice(arena),
    };
}

/// The spec files as fmt read them, and the files it formats.
const Read = struct {
    parsed: []const spec.SpecFile,
    renamer: *const Renamer,
    spec_files: []const project.SourceFile,
};

/// Writes the targets of the links in the spec files, from their content
/// after the changes `planned` already holds: every target in the files fmt
/// formats or changes, and in the others those that were right.
fn writeTargets(
    arena: Allocator,
    flavor: flavors.Flavor,
    read: Read,
    planned: *std.ArrayList(Change),
) Allocator.Error!void {
    const spec_files = read.spec_files;
    const parsed = read.parsed;
    const renamer = read.renamer;
    const files = try arena.alloc(targets.File, spec_files.len);
    for (spec_files, parsed, files) |f, sf, *t| {
        const change = for (planned.items) |c| {
            if (std.mem.eql(u8, c.path, f.path)) break c;
        } else null;
        // A file fmt leaves alone, for its errors, has its targets left too.
        const alone = sf.broken or sf.duplicate;
        t.* = .{
            .after = if (change) |c| c.after else f.content,
            .before = f.content,
            .every = !alone and (change != null or renamer.plans.contains(f.path)),
            .path = f.path,
        };
    }
    const written = try targets.write(arena, flavor, files, &.{});
    for (files, written, parsed) |f, w, sf| {
        const after = w orelse continue;
        if (sf.broken or sf.duplicate) continue;
        for (planned.items) |*c| {
            if (std.mem.eql(u8, c.path, f.path)) {
                c.after = after;
                break;
            }
        } else try planned.append(arena, .{ .path = f.path, .before = f.before.?, .after = after });
    }
}

/// `content`, the text `file` was parsed from, as fmt would write it, but
/// with every section keeping its number: an editor's document formatting
/// changes one file, and renumbering changes the references in others too.
/// Null when the file has errors that keep fmt from rewriting it.
pub fn formatKeepingNumbers(
    arena: Allocator,
    file: *const spec.SpecFile,
    content: []const u8,
    declared: []const config.Platform,
) Allocator.Error!?[]const u8 {
    if (file.broken or file.duplicate) return null;
    const numbers = try arena.alloc([]const u8, file.sections.len);
    for (file.sections, numbers) |s, *n| n.* = s.number;
    var renamer: Renamer = .{};
    const kept: Plan = .{ .file = file, .numbers = numbers };
    try renamer.plans.put(arena, file.path, kept);
    const raw = try rewrite.splitLines(arena, content);
    _ = try rewrite.rewriteCitations(arena, renamer.rewriter(), file, raw);
    _ = try rewrite.rewriteLinks(arena, renamer.rewriter(), file, raw, .canonical);
    var formatter: Formatter = .{
        .arena = arena,
        .rewriter = renamer.rewriter(),
        .plan = kept,
        .newline = rewrite.fileEnding(raw),
        .declared = declared,
    };
    return try formatter.format(raw);
}

/// Whether any section of `file` has a number other than the one its
/// position gives it, which `specrail fmt` would change.
pub fn outOfOrder(arena: Allocator, file: *const spec.SpecFile) Allocator.Error!bool {
    for (file.sections, try positions(arena, file)) |s, n| {
        if (!std.mem.eql(u8, s.number, n)) return true;
    }
    return false;
}

/// The 1-based line on which `after` first differs from `before`.
fn firstDifference(before: []const u8, after: []const u8) u32 {
    const n = @min(before.len, after.len);
    const at = for (0..n) |k| {
        if (before[k] != after[k]) break k;
    } else n;
    return @intCast(std.mem.count(u8, before[0..at], "\n") + 1);
}

/// Runs `specrail fmt` and returns its exit status.
pub fn run(ctx: *cli.Ctx, opts: Options) cli.Error!u8 {
    const p = (try project.open(ctx)) orelse return 2;
    const selected: ?[]const []const u8 = switch (try project.selectSpecs(
        ctx,
        p,
        opts.paths,
        "fmt",
    )) {
        .refused => return 2,
        .all => null,
        .some => |paths| paths,
    };
    const outcome = try plan(ctx.arena, p.spec_files, p.source_files, selected, .{
        .declared = p.config.platforms,
        .flavor = p.config.markdown_flavor,
    });
    if (!opts.check) {
        var pending: changes.Changes = .{ .ctx = ctx, .root = p.root, .command = "fmt" };
        for (outcome.changes) |c| {
            const w: changes.Write = .{ .origin = c.path, .path = c.path, .content = c.after };
            try pending.writes.append(ctx.arena, w);
        }
        const status = try pending.make();
        if (status != 0) return status;
    }
    var report: std.ArrayList(diag.Diagnostic) = .empty;
    defer report.deinit(ctx.arena);
    try report.appendSlice(ctx.arena, outcome.diagnostics);
    for (outcome.changes) |c| {
        try report.append(ctx.arena, .{
            .path = c.path,
            .line = firstDifference(c.before, c.after),
            .column = 1,
            .severity = if (opts.check) .err else .note,
            .code = if (opts.check) .unformatted_file else null,
            .message = if (opts.check) "not formatted; run specrail fmt" else "formatted",
        });
    }
    diag.sort(report.items);
    var errors: u32 = 0;
    for (report.items) |d| {
        if (d.severity == .err) errors += 1;
    }
    if (opts.json) {
        try ctx.stdout.writeAll("{\"diagnostics\":[");
        for (report.items, 0..) |d, i| {
            if (i > 0) try ctx.stdout.writeAll(",");
            try diag.writeJson(ctx.stdout, d);
        }
        try ctx.stdout.print("],\"summary\":{{\"files\":{d}}}}}\n", .{outcome.changes.len});
    } else {
        for (report.items) |d| try diag.write(ctx.stdout, d, ctx.color);
    }
    return if (errors > 0) 1 else 0;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

/// The outcome of formatting files in memory.
const Formatted = struct {
    arena: std.heap.ArenaAllocator,
    outcome: Outcome,

    fn deinit(self: *Formatted) void {
        self.arena.deinit();
    }

    /// The content of `path` after formatting; null when fmt leaves it alone.
    fn after(self: *const Formatted, path: []const u8) ?[]const u8 {
        for (self.outcome.changes) |c| {
            if (std.mem.eql(u8, c.path, path)) return c.after;
        }
        return null;
    }

    fn expectAfter(self: *const Formatted, path: []const u8, expected: []const u8) !void {
        const got = self.after(path) orelse {
            std.debug.print("fmt left {s} unchanged\n", .{path});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqualStrings(expected, got);
    }

    fn expectUnchanged(self: *const Formatted, path: []const u8) !void {
        if (self.after(path)) |got| {
            std.debug.print("fmt changed {s} to:\n{s}\n", .{ path, got });
            return error.TestUnexpectedResult;
        }
    }

    fn expectProblem(self: *const Formatted, needle: []const u8) !void {
        for (self.outcome.diagnostics) |d| {
            if (std.mem.find(u8, d.message, needle) != null) return;
        }
        std.debug.print("no problem says '{s}'\n", .{needle});
        return error.TestUnexpectedResult;
    }
};

/// iOS, Android and Windows, and the group `mobile`, of the first two.
const test_platforms = [_]config.Platform{
    .{ .name = "ios", .line = 1, .include = &.{"ios/**"} },
    .{ .name = "android", .line = 4, .include = &.{"android/**"} },
    .{ .name = "windows", .line = 7, .include = &.{"windows/**"} },
    .{ .name = "mobile", .line = 10, .members = &.{ 0, 1 } },
};

fn formatTest(
    spec_files: []const project.SourceFile,
    source_files: []const project.SourceFile,
    selected: ?[]const []const u8,
) !Formatted {
    var f: Formatted = .{ .arena = .init(testing.allocator), .outcome = undefined };
    f.outcome = try plan(f.arena.allocator(), spec_files, source_files, selected, .{
        .declared = &test_platforms,
        .flavor = .github,
    });
    return f;
}

/// One spec file, `specs/t.spec.md`, returned by value so that it outlives the call.
fn one(content: []const u8) [1]project.SourceFile {
    return .{.{ .path = "specs/t.spec.md", .content = content }};
}

// specrail: verifies specs/cli/fmt.spec.md § 1.1 Heading spacing
test "headings get single spaces and no trailing whitespace" {
    var f = try formatTest(
        &.{.{ .path = "specs/t.spec.md", .content = "#   §  1   Title   \n\nIt MUST work.\n" }},
        &.{},
        null,
    );
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "# § 1 Title\n\nIt MUST work.\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.2 Missing separator
test "content before the first section gets a separator" {
    var f = try formatTest(
        &.{.{ .path = "specs/t.spec.md", .content = "Intro.\n# § 1 One\n\nIt MUST work.\n" }},
        &.{},
        null,
    );
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "Intro.\n\n---\n# § 1 One\n\nIt MUST work.\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.3 Empty context
test "a separator with only a blank line before it goes, though content follows it" {
    // The --- on line 2 has no non-blank content before it, so it goes, and
    // Intro. follows the blank line directly. The separator after Intro. is
    // the one § 1.2 inserts for the content it leaves before § 1.
    var f = try formatTest(&one("\n---\nIntro.\n# § 1 One\n\nIt MUST work.\n"), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "\nIntro.\n\n---\n# § 1 One\n\nIt MUST work.\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.2 Missing separator
test "content left before the first section by a removed separator gets a separator" {
    // The --- separates nothing, so it goes, which leaves Intro. as
    // non-blank content before § 1 in a file without a separator: a blank
    // line and a --- line go directly before the heading.
    var f = try formatTest(&one("\n---\nIntro.\n# § 1 One\n\nIt MUST work.\n"), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "\nIntro.\n\n---\n# § 1 One\n\nIt MUST work.\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 4.4 Idempotence
test "a separator that separates nothing moves below the content after it in one run" {
    // Found by fuzzing: dropping the separator left content before the first
    // section, and the next run added a separator back.
    var f = try formatTest(&one("\n---\nIntro.\n# § 1 One\n\nIt MUST work.\n"), &.{}, null);
    defer f.deinit();
    const once = f.after("specs/t.spec.md").?;
    try testing.expectEqualStrings("\nIntro.\n\n---\n# § 1 One\n\nIt MUST work.\n", once);
    var again = try formatTest(&one(once), &.{}, null);
    defer again.deinit();
    try again.expectUnchanged("specs/t.spec.md");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.3 Empty context
test "every --- line that would separate nothing goes at once" {
    // Found by fuzzing: dropping only the first, the separator, made the
    // second the separator for the next run to drop. The file has no
    // sections for a later --- to turn into context, and the last --- has
    // Text. before it, so it stays.
    var f = try formatTest(&one("\r\n---\r\n---\r\n\r\n---\r\nText.\r\n---\r\n"), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "\r\n\r\nText.\r\n---\r\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 4.4 Idempotence
test "a file of --- lines that would separate nothing is formatted in one run" {
    // Found by fuzzing: dropping only the first, the separator, made the
    // second the separator for the next run to drop.
    var f = try formatTest(&one("\r\n---\r\n---\r\n\r\n---\r\nText.\r\n---\r\n"), &.{}, null);
    defer f.deinit();
    const once = f.after("specs/t.spec.md").?;
    try testing.expectEqualStrings("\r\n\r\nText.\r\n---\r\n", once);
    var again = try formatTest(&one(once), &.{}, null);
    defer again.deinit();
    try again.expectUnchanged("specs/t.spec.md");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.3 Empty context
test "a separator stays when removing it would make a later --- the separator" {
    // Found by fuzzing: the later --- became the separator, the sections
    // above it context, and the next run renumbered the rest.
    const content = "\n---\n# § 1 One\n\nIt MUST work.\n\n---\n\n# § 2 Two\n\nIt MUST work.\n";
    var f = try formatTest(&one(content), &.{}, null);
    defer f.deinit();
    try f.expectUnchanged("specs/t.spec.md");
}

// specrail: verifies specs/cli/fmt.spec.md § 4.4 Idempotence
test "a separator kept for a later --- line is kept by the next run too" {
    // Found by fuzzing: had the separator gone, the later --- would have
    // become the separator, § 1 context, and the next run would have
    // renumbered § 2 Two to § 1.
    const content = "\n---\n#  §  3  One\n\nIt MUST work.\n\n---\n\n# § 2 Two\n\nIt MUST work.\n";
    var f = try formatTest(&one(content), &.{}, null);
    defer f.deinit();
    const once = f.after("specs/t.spec.md").?;
    const kept = "\n---\n# § 1 One\n\nIt MUST work.\n\n---\n\n# § 2 Two\n\nIt MUST work.\n";
    try testing.expectEqualStrings(kept, once);
    var again = try formatTest(&one(once), &.{}, null);
    defer again.deinit();
    try again.expectUnchanged("specs/t.spec.md");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.1 Heading spacing
test "a title ending in a carriage return between blanks is written as it reads" {
    // The tab after the number becomes one space, and the tab, carriage
    // return and tab after the title are trailing whitespace, which goes.
    var f = try formatTest(&one("# § 1\tA title\t\r\t\n\nIt MUST work.\n"), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "# § 1 A title\n\nIt MUST work.\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 4.4 Idempotence
test "a title ending in a carriage return between blanks is formatted in one run" {
    // Found by fuzzing: the title kept its carriage return, the newline fmt
    // wrote after it made the two a line ending, and the next run read a
    // shorter title.
    var f = try formatTest(&one("# § 1\tA title\t\r\t\n\nIt MUST work.\n"), &.{}, null);
    defer f.deinit();
    const once = f.after("specs/t.spec.md").?;
    try testing.expectEqualStrings("# § 1 A title\n\nIt MUST work.\n", once);
    var again = try formatTest(&one(once), &.{}, null);
    defer again.deinit();
    try again.expectUnchanged("specs/t.spec.md");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.3 Empty context
test "a separator with nothing before it is removed" {
    var f = try formatTest(
        &.{.{ .path = "specs/t.spec.md", .content = "\n---\n\n# § 1 One\n\nIt MUST work.\n" }},
        &.{},
        null,
    );
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "\n\n# § 1 One\n\nIt MUST work.\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.3 Empty context
test "a separator ending in carriage returns, with nothing before it, is removed" {
    // The parser takes every carriage return off the end of a line, so it
    // reads ---\r\r as a --- line, and fmt must too.
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\n---\r\r\n\n# § 1 One\n\nIt MUST work.\n", "\n\n# § 1 One\n\nIt MUST work.\n" },
        .{ "\n---\n---\r\r\n\n# § 1 One\n\nIt MUST work.\n", "\n\n# § 1 One\n\nIt MUST work.\n" },
    };
    for (cases) |c| {
        var f = try formatTest(&one(c[0]), &.{}, null);
        defer f.deinit();
        try f.expectAfter("specs/t.spec.md", c[1]);
    }
}

// specrail: verifies specs/cli/fmt.spec.md § 1.3 Empty context
test "a line with a carriage return inside it is content, so the separator after it stays" {
    // The parser takes carriage returns off only the end of a line, so to it
    // a line of a carriage return and a space is not blank.
    var f = try formatTest(&one("\r \n\n---\n# § 1 One\n\nIt MUST work.\n"), &.{}, null);
    defer f.deinit();
    try f.expectUnchanged("specs/t.spec.md");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.2 Missing separator
test "a line with a carriage return inside it is content that gets a separator" {
    // The parser takes carriage returns off only the end of a line, so to it
    // a line of a carriage return and a space is not blank.
    var f = try formatTest(&one("\r \n# § 1 One\n\nIt MUST work.\n"), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "\r \n\n---\n# § 1 One\n\nIt MUST work.\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 1.4 Section sign
test "percent becomes the section sign in headings, references and dependencies" {
    var f = try formatTest(&.{
        .{ .path = "specs/t.spec.md", .content = "# % 1 One\n\nIt MUST work.\n" },
        .{ .path = "specs/d.spec.md", .content =
        \\# § 1 Waits
        \\```toml
        \\dependencies = ["specs/t.spec.md % 1 One"]
        \\```
        \\It MUST wait.
        \\
        },
    }, &.{.{
        .path = "src/a.zig",
        .content = "x\n// specrail: verifies specs/t.spec.md % 1 One\n",
    }}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try f.expectAfter("specs/d.spec.md",
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/t.spec.md § 1 One",
        \\]
        \\```
        \\It MUST wait.
        \\
    );
    try f.expectAfter("src/a.zig", "x\n// specrail: verifies specs/t.spec.md § 1 One\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 2.1 Renumber by position
test "sections are renumbered by position" {
    // § 3 B is the second top-level section, so § 2, and § 3.5 C is the
    // first section under it, so § 2.1. § 1 A is where its number says.
    var f = try formatTest(&one(
        \\# § 1 A
        \\
        \\It MUST a.
        \\
        \\# § 3 B
        \\## § 3.5 C
        \\
        \\It MUST c.
        \\
    ), &.{}, null);
    defer f.deinit();
    try f.expectAfter(
        "specs/t.spec.md",
        "# § 1 A\n\nIt MUST a.\n\n# § 2 B\n## § 2.1 C\n\nIt MUST c.\n",
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 2.2 Rewrite references
test "references and dependency entries follow the sections fmt renumbers" {
    // Formatting renumbers § 3 B to § 2 and § 3.5 C to § 2.1, and leaves § 1 A.
    const renumbered = "# § 1 A\n\nIt MUST a.\n\n# § 3 B\n## § 3.5 C\n\nIt MUST c.\n";
    var f = try formatTest(&.{
        .{ .path = "specs/t.spec.md", .content = renumbered },
        .{ .path = "specs/d.spec.md", .content =
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/t.spec.md § 3 B",
        \\]
        \\```
        \\It MUST wait.
        \\
        },
    }, &.{.{ .path = "src/a.zig", .content =
        \\/* specrail: verifies specs/t.spec.md § 3.5 C */
        \\// specrail: verifies specs/t.spec.md  §  3.5  C
        \\// specrail: verifies specs/t.spec.md § 1 A
        \\
    }}, null);
    defer f.deinit();
    try f.expectAfter(
        "specs/t.spec.md",
        "# § 1 A\n\nIt MUST a.\n\n# § 2 B\n## § 2.1 C\n\nIt MUST c.\n",
    );
    // Only the number changes on each line that named § 3 B or § 3.5 C: the
    // closer and the spacing stay. The reference to § 1 A, whose heading fmt
    // leaves, stays as it was.
    try f.expectAfter("specs/d.spec.md",
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/t.spec.md § 2 B",
        \\]
        \\```
        \\It MUST wait.
        \\
    );
    try f.expectAfter("src/a.zig",
        \\/* specrail: verifies specs/t.spec.md § 2.1 C */
        \\// specrail: verifies specs/t.spec.md  §  2.1  C
        \\// specrail: verifies specs/t.spec.md § 1 A
        \\
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 2.3 Repair number drift
test "a stale reference follows its title to the one section of it under the same parent" {
    var f = try formatTest(&.{
        .{
            .path = "specs/t.spec.md",
            .content = "# § 1 A\n\nIt MUST a.\n\n# § 3 B\n## § 3.5 C\n\nIt MUST c.\n",
        },
        .{
            .path = "specs/u.spec.md",
            .content = "# § 1 Same\n\nIt MUST one.\n\n# § 2 Same\n\nIt MUST two.\n",
        },
    }, &.{
        // § 3.5 C is under § 3 B as the file is written; fmt makes them § 2 and § 2.1.
        .{ .path = "src/a.zig", .content = "// specrail: verifies specs/t.spec.md § 3.9 C\n" },
        .{ .path = "src/b.zig", .content = "// specrail: verifies specs/u.spec.md § 7 Same\n" },
        .{ .path = "src/c.zig", .content = "// specrail: verifies specs/t.spec.md § 7 A\n" },
    }, null);
    defer f.deinit();
    try f.expectAfter("src/a.zig", "// specrail: verifies specs/t.spec.md § 2.1 C\n");
    try f.expectUnchanged("src/b.zig");
    try f.expectAfter("src/c.zig", "// specrail: verifies specs/t.spec.md § 1 A\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 2.3 Repair number drift
test "a stale reference follows its title by its parent's position" {
    // The parent is written § 1.1, but its position makes it § 1, which is
    // what the reference's § 1.2 points into. Words is the one section of
    // that title, so the reference names it, as § 1.1 once renumbered.
    const reference = "// specrail: verifies specs/t.spec.md § 1.2 Words\n";
    var f = try formatTest(
        &one("# § 1.1 Two\n## § 2 Words\n\nIt MUST work.\n"),
        &.{.{ .path = "src/a.zig", .content = reference }},
        null,
    );
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "# § 1 Two\n## § 1.1 Words\n\nIt MUST work.\n");
    try f.expectAfter("src/a.zig", "// specrail: verifies specs/t.spec.md § 1.1 Words\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 2.3 Repair number drift
test "a stale dependency entry follows its title as a stale reference does" {
    // Formatting makes § 3 B § 2, and § 3.5 C § 2.1. The first entry's number
    // points into § 3, as C's parent is written, the second's into § 2, its
    // position, and the third, of one component, means a top-level section.
    // The last points into § 1, which has no C, so it is left for check.
    var f = try formatTest(&.{
        .{
            .path = "specs/t.spec.md",
            .content = "# § 1 A\n\nIt MUST a.\n\n# § 3 B\n## § 3.5 C\n\nIt MUST c.\n",
        },
        .{ .path = "specs/d.spec.md", .content =
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/t.spec.md § 3.9 C",
        \\  "specs/t.spec.md § 2.7 C",
        \\  "specs/t.spec.md § 7 A",
        \\  "specs/t.spec.md § 1.1 C",
        \\]
        \\```
        \\It MUST wait.
        \\
        },
    }, &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/d.spec.md",
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/t.spec.md § 2.1 C",
        \\  "specs/t.spec.md § 2.1 C",
        \\  "specs/t.spec.md § 1 A",
        \\  "specs/t.spec.md § 1.1 C",
        \\]
        \\```
        \\It MUST wait.
        \\
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 4.4 Idempotence
test "a stale reference under a misnumbered parent is repaired in one run" {
    // Found by fuzzing: the parent was written § 1.1, though its position
    // made it § 1, so the first run left the reference alone and the second,
    // once the parent was renumbered, repaired it.
    const reference = "// specrail: verifies specs/t.spec.md § 1.2 Words\n";
    var f = try formatTest(
        &one("# § 1.1 Two\n## § 2 Words\n\nIt MUST work.\n"),
        &.{.{ .path = "src/a.zig", .content = reference }},
        null,
    );
    defer f.deinit();
    try f.expectAfter("src/a.zig", "// specrail: verifies specs/t.spec.md § 1.1 Words\n");
    var again = try formatTest(
        &one(f.after("specs/t.spec.md").?),
        &.{.{ .path = "src/a.zig", .content = f.after("src/a.zig").? }},
        null,
    );
    defer again.deinit();
    try again.expectUnchanged("specs/t.spec.md");
    try again.expectUnchanged("src/a.zig");
}

// specrail: verifies specs/cli/fmt.spec.md § 2.3 Repair number drift
test "a stale reference does not follow its title to another parent" {
    // § 2.1 Existing destination was deleted by hand. Following its title to
    // § 1.1 would make its test claim a requirement it was not written for.
    var f = try formatTest(&one(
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
    ), &.{
        .{
            .path = "src/a.zig",
            .content = "// specrail: verifies specs/t.spec.md § 2.1 Existing destination\n",
        },
        .{
            .path = "src/b.zig",
            .content = "// specrail: verifies specs/t.spec.md § 3 Existing destination\n",
        },
        .{ .path = "src/c.zig", .content = "// specrail: verifies specs/t.spec.md § 2.5 Files\n" },
        .{
            .path = "src/d.zig",
            .content = "// specrail: verifies specs/t.spec.md § 2.2 Valid destination\n",
        },
    }, null);
    defer f.deinit();
    try f.expectUnchanged("src/a.zig");
    try f.expectUnchanged("src/b.zig");
    try f.expectUnchanged("src/c.zig");
    try f.expectAfter(
        "src/d.zig",
        "// specrail: verifies specs/t.spec.md § 2.1 Valid destination\n",
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 2.4 Ambiguous headings
test "a file with duplicate headings is left alone, and so are references to it" {
    var f = try formatTest(
        &one("# § 2 One\n\nIt MUST work.\n\n# § 2 One\n\nIt MUST work.\n"),
        &.{.{ .path = "src/a.zig", .content = "// specrail: verifies specs/t.spec.md § 2 One\n" }},
        null,
    );
    defer f.deinit();
    try f.expectUnchanged("specs/t.spec.md");
    try f.expectUnchanged("src/a.zig");
    try f.expectProblem("duplicate section § 2 One");
}

// specrail: verifies specs/cli/fmt.spec.md § 2.2 Rewrite references
test "fmt after an inserted section rewrites citations in spec files and in source files" {
    // The pilot's failing case: a section inserted above others, and the
    // citations naming those others left behind.
    var f = try formatTest(&.{
        .{ .path = "specs/a.spec.md", .content =
        \\Login, and the sessions it starts.
        \\specrail: see specs/a.spec.md § 1 Login
        \\
        \\---
        \\
        \\# § 1 Signup
        \\
        \\It MUST sign up.
        \\
        \\# § 1 Login
        \\
        \\It MUST log in.
        \\
        \\# % 2 Logout
        \\
        \\It MUST log out.
        \\
        },
        .{ .path = "specs/b.spec.md", .content =
        \\# § 1 Sessions
        \\
        \\It MUST end at logout.
        \\- specrail: see specs/a.spec.md % 2 Logout
        \\<!-- specrail: see specs/a.spec.md § 1 Login -->
        \\
        },
    }, &.{.{ .path = "src/a.zig", .content =
        \\// specrail: see specs/a.spec.md § 2 Logout
        \\// specrail: verifies specs/a.spec.md § 1 Login
        \\fn logout() void {}
        \\
    }}, null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md",
        \\Login, and the sessions it starts.
        \\specrail: see specs/a.spec.md § 2 Login
        \\
        \\---
        \\
        \\# § 1 Signup
        \\
        \\It MUST sign up.
        \\
        \\# § 2 Login
        \\
        \\It MUST log in.
        \\
        \\# § 3 Logout
        \\
        \\It MUST log out.
        \\
    );
    try f.expectAfter("specs/b.spec.md",
        \\# § 1 Sessions
        \\
        \\It MUST end at logout.
        \\- specrail: see specs/a.spec.md § 3 Logout
        \\<!-- specrail: see specs/a.spec.md § 2 Login -->
        \\
    );
    try f.expectAfter("src/a.zig",
        \\// specrail: see specs/a.spec.md § 3 Logout
        \\// specrail: verifies specs/a.spec.md § 2 Login
        \\fn logout() void {}
        \\
    );
}

// specrail: verifies specs/format/references.spec.md § 4.1 Citation line
test "a whole line of a comment prefix, specrail: see and a section is a citation fmt rewrites" {
    // Formatting renumbers § 2 Login and § 3 Logout to § 1. The first six
    // lines are citations, as each is a reference in all but its word: a
    // prefix the rules of references allow, or none, then specrail: see, a
    // path, which may hold blanks, and a section, with the closer of its
    // opener after the title. The last three are prose, not citations: a
    // section named in the middle of a sentence, or after a string's quote or
    // a Zig multiline string's backslashes, which no prefix allows.
    var f = try formatTest(&.{
        .{ .path = "specs/t.spec.md", .content = "# § 2 Login\n\nIt MUST log in.\n" },
        .{ .path = "specs/two words.spec.md", .content = "# § 3 Logout\n\nIt MUST log out.\n" },
    }, &.{.{ .path = "docs/login.md", .content =
        \\specrail: see specs/t.spec.md § 2 Login
        \\// specrail: see specs/t.spec.md § 2 Login
        \\  # specrail:  see  specs/t.spec.md § 2 Login
        \\- specrail: see specs/t.spec.md § 2 Login
        \\<!-- specrail: see specs/t.spec.md § 2 Login -->
        \\/* specrail: see specs/two words.spec.md § 3 Logout */
        \\Login is in specrail: see specs/t.spec.md § 2 Login
        \\x = "specrail: see specs/t.spec.md § 2 Login"
        \\\\specrail: see specs/t.spec.md § 2 Login
        \\
    }}, null);
    defer f.deinit();
    try f.expectAfter("docs/login.md",
        \\specrail: see specs/t.spec.md § 1 Login
        \\// specrail: see specs/t.spec.md § 1 Login
        \\  # specrail:  see  specs/t.spec.md § 1 Login
        \\- specrail: see specs/t.spec.md § 1 Login
        \\<!-- specrail: see specs/t.spec.md § 1 Login -->
        \\/* specrail: see specs/two words.spec.md § 1 Logout */
        \\Login is in specrail: see specs/t.spec.md § 2 Login
        \\x = "specrail: see specs/t.spec.md § 2 Login"
        \\\\specrail: see specs/t.spec.md § 2 Login
        \\
    );
}

// specrail: verifies specs/format/references.spec.md § 4.1 Citation line
test "a line with see but without the form of a citation is malformed, and fmt leaves it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // Fmt renumbers § 2 to § 1, so it rewrites the one citation here. Of the
    // other lines, each lacks a part of the form: the path, the section
    // sign, a valid number, the title, or the blank after the word.
    try s.write("specs/t.spec.md", "# § 2 Login\n\nIt MUST log in.\n");
    const malformed =
        \\// specrail: see § 2 Login
        \\// specrail: see specs/t.spec.md 2 Login
        \\// specrail: see specs/t.spec.md § 02 Login
        \\// specrail: see specs/t.spec.md § 2
        \\// specrail: seespecs/t.spec.md § 2 Login
        \\
    ;
    try s.write("src/login.zig", "// specrail: see specs/t.spec.md § 2 Login\n" ++ malformed);
    try s.write("src/t.zig", "// specrail: verifies specs/t.spec.md § 2 Login\n");
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"fmt"})).code);
    try testing.expectEqualStrings(
        "// specrail: see specs/t.spec.md § 1 Login\n" ++ malformed,
        try s.read("src/login.zig"),
    );
    const checked = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), checked.code);
    try testing.expect(std.mem.find(u8, checked.stdout, "src/login.zig:1:") == null);
    const arena = s.arena_state.allocator();
    for (2..7) |line| {
        const says = try arena.print("src/login.zig:{d}:4: error: malformed", .{line});
        try sandbox.expectContains(checked.stdout, says);
    }
}

// specrail: verifies specs/format/references.spec.md § 4.1 Citation line
test "a line is read the same whether its word is see or verifies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Formatting makes § 2 Login and § 3 x --> both § 1. It finds the first
    // six lines, whatever comment marker comes before, with either section
    // sign, and with the closer of the line's own opener, which is no part of
    // the title. It leaves the last four: code before the marker, a string, a
    // number that is not one, and a closer that nothing on its line opened.
    const lines =
        \\; specrail: WORD specs/t.spec.md § 2 Login
        \\-- specrail: WORD specs/t.spec.md % 2 Login
        \\(* specrail: WORD specs/t.spec.md § 2 Login *)
        \\{- specrail: WORD specs/t.spec.md § 2 Login -}
        \\# specrail: WORD specs/two words.spec.md § 3 x -->
        \\<!-- specrail: WORD specs/two words.spec.md § 3 x --> -->
        \\x // specrail: WORD specs/t.spec.md § 2 Login
        \\"// specrail: WORD specs/t.spec.md § 2 Login"
        \\// specrail: WORD specs/t.spec.md § 2.0 Login
        \\// specrail: WORD specs/t.spec.md § 2 Login */
        \\
    ;
    const formatted =
        \\; specrail: WORD specs/t.spec.md § 1 Login
        \\-- specrail: WORD specs/t.spec.md § 1 Login
        \\(* specrail: WORD specs/t.spec.md § 1 Login *)
        \\{- specrail: WORD specs/t.spec.md § 1 Login -}
        \\# specrail: WORD specs/two words.spec.md § 1 x -->
        \\<!-- specrail: WORD specs/two words.spec.md § 1 x --> -->
        \\x // specrail: WORD specs/t.spec.md § 2 Login
        \\"// specrail: WORD specs/t.spec.md § 2 Login"
        \\// specrail: WORD specs/t.spec.md § 2.0 Login
        \\// specrail: WORD specs/t.spec.md § 2 Login */
        \\
    ;
    for ([_][]const u8{ "verifies", "see" }) |word| {
        errdefer std.debug.print("word: {s}\n", .{word});
        const content = try std.mem.replaceOwned(u8, arena, lines, "WORD", word);
        var f = try formatTest(&.{
            .{ .path = "specs/t.spec.md", .content = "# § 2 Login\n\nIt MUST log in.\n" },
            .{ .path = "specs/two words.spec.md", .content = "# § 3 x -->\n\nIt MUST be.\n" },
        }, &.{.{ .path = "t.txt", .content = content }}, null);
        defer f.deinit();
        const want = try std.mem.replaceOwned(u8, arena, formatted, "WORD", word);
        try f.expectAfter("t.txt", want);
    }
}

// specrail: verifies specs/cli/fmt.spec.md § 2.5 Lines without a word
test "fmt leaves a line without a word, or with another word, exactly as it was" {
    const spec_file = "Context.\nspecrail: specs/t.spec.md § 2 One\n\n---\n\n" ++
        "# § 2 One\n\nIt MUST work.\n";
    const lines = "// specrail: specs/t.spec.md § 2 One\n" ++
        "// specrail: See specs/t.spec.md % 2 One\n" ++
        "#  specrail:   verify specs/t.spec.md § 2 One  \r\n";
    var f = try formatTest(&one(spec_file), &.{.{ .path = "src/a.zig", .content = lines }}, null);
    defer f.deinit();
    try f.expectUnchanged("src/a.zig");
    try f.expectAfter(
        "specs/t.spec.md",
        "Context.\nspecrail: specs/t.spec.md § 2 One\n\n---\n\n# § 1 One\n\nIt MUST work.\n",
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 1.4 Section sign
test "fmt replaces a percent section sign on a line, and nothing else on it" {
    // § 1 One keeps its number, so the % is all fmt changes: the word, the
    // doubled space, the tabs and the line ending stay as written.
    const before = "// specrail: verifies  specs/t.spec.md % 1 One\n" ++
        "# specrail:\tsee\tspecs/t.spec.md % 1 One\r\n";
    const source: project.SourceFile = .{ .path = "src/a.zig", .content = before };
    var f = try formatTest(&one("# § 1 One\n\nIt MUST work.\n"), &.{source}, null);
    defer f.deinit();
    try f.expectUnchanged("specs/t.spec.md");
    try f.expectAfter(
        "src/a.zig",
        "// specrail: verifies  specs/t.spec.md § 1 One\n" ++
            "# specrail:\tsee\tspecs/t.spec.md § 1 One\r\n",
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 2.2 Rewrite references
test "fmt keeps the word on the lines it rewrites" {
    // Formatting renumbers § 2 One to § 1, and changes only the number on
    // each line naming it: the word, the doubled space, the tabs and the line
    // ending stay as written.
    const before = "// specrail: verifies  specs/t.spec.md § 2 One\n" ++
        "# specrail:\tsee\tspecs/t.spec.md § 2 One\r\n";
    const source: project.SourceFile = .{ .path = "src/a.zig", .content = before };
    var f = try formatTest(&one("# § 2 One\n\nIt MUST work.\n"), &.{source}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try f.expectAfter(
        "src/a.zig",
        "// specrail: verifies  specs/t.spec.md § 1 One\n" ++
            "# specrail:\tsee\tspecs/t.spec.md § 1 One\r\n",
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 1.5 Path separators
test "fmt writes with slashes a path that names a spec file only once written so" {
    const specs = [_]project.SourceFile{
        .{ .path = "specs/a/t.spec.md", .content = "# § 2 One\n\nIt MUST work.\n" },
        .{ .path = "specs/waits.spec.md", .content = "# § 1 Waits\n```toml\n" ++
            "dependencies = ['specs\\a\\t.spec.md § 2 One']\n```\nIt MUST wait.\n" },
    };
    const lines = "// specrail: verifies specs\\a\\t.spec.md § 2 One\r\n" ++
        "// specrail: see specs/a\\t.spec.md % 2 One\n" ++
        "// specrail: verifies specs\\a\\nope.spec.md § 2 One\n";
    const source: project.SourceFile = .{ .path = "src/a.zig", .content = lines };
    var f = try formatTest(&specs, &.{source}, null);
    defer f.deinit();
    try f.expectAfter(
        "src/a.zig",
        "// specrail: verifies specs/a/t.spec.md § 1 One\r\n" ++
            "// specrail: see specs/a/t.spec.md § 1 One\n" ++
            "// specrail: verifies specs\\a\\nope.spec.md § 2 One\n",
    );
    try f.expectAfter(
        "specs/waits.spec.md",
        "# § 1 Waits\n```toml\ndependencies = [\n  \"specs/a/t.spec.md § 1 One\",\n]\n" ++
            "```\nIt MUST wait.\n",
    );
    // Only a path to a spec file fmt formats is rewritten.
    var other = try formatTest(&specs, &.{source}, &.{"specs/waits.spec.md"});
    defer other.deinit();
    try other.expectUnchanged("src/a.zig");
}

// specrail: verifies specs/cli/fmt.spec.md § 3.1 Placement
test "blank lines between a heading and its metadata block are removed" {
    var f = try formatTest(
        &one("# § 1 One\n\n```toml\nstatus = \"planned\"\n```\nIt MUST work.\n"),
        &.{},
        null,
    );
    defer f.deinit();
    try f.expectAfter(
        "specs/t.spec.md",
        "# § 1 One\n```toml\nstatus = \"planned\"\n```\nIt MUST work.\n",
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 3.6 Redundant platform statuses
test "a platform status that changes nothing goes, unless it names no declared platform" {
    var f = try formatTest(&one(
        \\# § 1 Clients
        \\```toml
        \\platforms  = ["mobile"]
        \\status_ios = "planned"
        \\```
        \\## § 1.1 Released
        \\```toml
        \\status_ios     = "done"
        \\status_android = "done"
        \\```
        \\It MUST work.
        \\## § 1.2 Same
        \\```toml
        \\status_ios = "planned"
        \\```
        \\It MUST work.
        \\## § 1.3 Typo
        \\```toml
        \\status_iso    = "done"
        \\status_mobile = "done"
        \\```
        \\It MUST work.
        \\## § 1.4 Empty
        \\```toml
        \\status_android = "done"
        \\```
        \\It MUST work.
        \\
    ), &.{}, null);
    defer f.deinit();
    // The done on iOS releases what § 1 plans, so it stays; Android was
    // done already. A planned status is never dropped, and a name check
    // will report is kept for it to report.
    try f.expectAfter("specs/t.spec.md",
        \\# § 1 Clients
        \\```toml
        \\platforms  = ["mobile"]
        \\status_ios = "planned"
        \\```
        \\## § 1.1 Released
        \\```toml
        \\status_ios = "done"
        \\```
        \\It MUST work.
        \\## § 1.2 Same
        \\```toml
        \\status_ios = "planned"
        \\```
        \\It MUST work.
        \\## § 1.3 Typo
        \\```toml
        \\status_iso    = "done"
        \\status_mobile = "done"
        \\```
        \\It MUST work.
        \\## § 1.4 Empty
        \\It MUST work.
        \\
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 3.6 Redundant platform statuses
test "a platform status goes when the nearest one above it says the same, unverified or done" {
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
    try s.write("specs/t.spec.md",
        \\# § 1 Clients
        \\```toml
        \\platforms      = ["android", "ios"]
        \\status_android = "unverified"
        \\status_ios     = "unverified"
        \\```
        \\## § 1.1 Repeats
        \\```toml
        \\status_ios = "unverified"
        \\```
        \\It MUST work.
        \\## § 1.2 Released on iOS
        \\```toml
        \\status_ios = "done"
        \\```
        \\### § 1.2.1 Unverified on both
        \\```toml
        \\status_android = "unverified"
        \\status_ios     = "unverified"
        \\```
        \\It MUST work.
        \\### § 1.2.2 Released on iOS too
        \\```toml
        \\status_ios = "done"
        \\status_iso = "done"
        \\```
        \\It MUST work.
        \\# § 2 Nothing above
        \\```toml
        \\platforms      = ["android", "ios"]
        \\status         = "planned"
        \\status_android = "unverified"
        \\status_ios     = "done"
        \\```
        \\It MUST work.
        \\
    );
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"fmt"})).code);
    // Under § 1.2, the nearest status above is § 1's for Android and § 1.2's
    // for iOS. No platform is named iso, so check is left to report it. Above
    // § 2 there is none, which counts as done, whatever § 2's own status is.
    try testing.expectEqualStrings(
        \\# § 1 Clients
        \\```toml
        \\platforms      = ["android", "ios"]
        \\status_android = "unverified"
        \\status_ios     = "unverified"
        \\```
        \\## § 1.1 Repeats
        \\It MUST work.
        \\## § 1.2 Released on iOS
        \\```toml
        \\status_ios = "done"
        \\```
        \\### § 1.2.1 Unverified on both
        \\```toml
        \\status_ios = "unverified"
        \\```
        \\It MUST work.
        \\### § 1.2.2 Released on iOS too
        \\```toml
        \\status_iso = "done"
        \\```
        \\It MUST work.
        \\# § 2 Nothing above
        \\```toml
        \\platforms      = ["android", "ios"]
        \\status         = "planned"
        \\status_android = "unverified"
        \\```
        \\It MUST work.
        \\
    , try s.read("specs/t.spec.md"));
}

// specrail: verifies specs/cli/fmt.spec.md § 3.6 Redundant platform statuses
test "a platforms entry stays when it repeats its parent's scope" {
    // § 1.1 and § 1.3 name § 1's group again, and § 1.2 names its members:
    // none of them narrows the scope, and each keeps its platforms entry,
    // though the platform statuses beside them go.
    var f = try formatTest(&one(
        \\# § 1 Clients
        \\```toml
        \\platforms = ["mobile"]
        \\```
        \\## § 1.1 Group
        \\```toml
        \\platforms  = ["mobile"]
        \\status_ios = "done"
        \\```
        \\It MUST work.
        \\## § 1.2 Members
        \\```toml
        \\platforms      = ["android", "ios"]
        \\status_android = "done"
        \\```
        \\It MUST work.
        \\## § 1.3 Alone
        \\```toml
        \\platforms = ["mobile"]
        \\```
        \\It MUST work.
        \\
    ), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md",
        \\# § 1 Clients
        \\```toml
        \\platforms = ["mobile"]
        \\```
        \\## § 1.1 Group
        \\```toml
        \\platforms = ["mobile"]
        \\```
        \\It MUST work.
        \\## § 1.2 Members
        \\```toml
        \\platforms = ["android", "ios"]
        \\```
        \\It MUST work.
        \\## § 1.3 Alone
        \\```toml
        \\platforms = ["mobile"]
        \\```
        \\It MUST work.
        \\
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 3.2 Key order
test "metadata keys are ordered, and per-platform keys platform by platform" {
    // The block is aligned and its values are written as fmt writes them, so
    // only its order changes: the keys of no platform, then each platform's,
    // android, ios and windows by name, then dependencies, then the extension
    // keys in the order they were written, x-b before x-a.
    var f = try formatTest(&one(
        \\# § 1 One
        \\```toml
        \\x-b              = "b"
        \\dependencies     = [
        \\  "specs/t.spec.md § 2 Two",
        \\]
        \\status_windows   = "planned"
        \\due_windows      = 2027-03-01
        \\assigned_ios     = "someone"
        \\x-a              = "a"
        \\excluded_android = "No menu bar"
        \\status_ios       = "planned"
        \\assigned-until   = 2027-01-01T00:00:00Z
        \\platforms        = ["mobile", "windows"]
        \\assigned         = "someone"
        \\due              = 2027-01-01
        \\status           = "planned"
        \\```
        \\It MUST work.
        \\
        \\# § 2 Two
        \\
        \\It MUST work.
        \\
    ), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md",
        \\# § 1 One
        \\```toml
        \\platforms        = ["mobile", "windows"]
        \\status           = "planned"
        \\due              = 2027-01-01
        \\assigned         = "someone"
        \\assigned-until   = 2027-01-01T00:00:00Z
        \\excluded_android = "No menu bar"
        \\status_ios       = "planned"
        \\assigned_ios     = "someone"
        \\status_windows   = "planned"
        \\due_windows      = 2027-03-01
        \\dependencies     = [
        \\  "specs/t.spec.md § 2 Two",
        \\]
        \\x-b              = "b"
        \\x-a              = "a"
        \\```
        \\It MUST work.
        \\
        \\# § 2 Two
        \\
        \\It MUST work.
        \\
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 3.3 Alignment
test "every = in a metadata block lines up one space after the longest key" {
    // The block is in order and its values are written as fmt writes them,
    // so only the padding changes: dependencies is the longest key, and every
    // = moves to one space after it, from too few spaces or too many.
    var f = try formatTest(&one(
        \\# § 1 One
        \\```toml
        \\status    = "planned"
        \\assigned = "someone"
        \\dependencies   = [
        \\  "specs/t.spec.md § 2 Two",
        \\]
        \\x-b = 'kept as written'
        \\x-a = [1,2]
        \\```
        \\It MUST work.
        \\
        \\# § 2 Two
        \\
        \\It MUST work.
        \\
    ), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md",
        \\# § 1 One
        \\```toml
        \\status       = "planned"
        \\assigned     = "someone"
        \\dependencies = [
        \\  "specs/t.spec.md § 2 Two",
        \\]
        \\x-b          = 'kept as written'
        \\x-a          = [1,2]
        \\```
        \\It MUST work.
        \\
        \\# § 2 Two
        \\
        \\It MUST work.
        \\
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 3.4 Values
test "metadata values are written one way each, and extension values as they were" {
    // The block is in order and aligned, so only its values change: strings
    // in double quotes, platforms on one line, its names separated by a comma
    // and a space, and dependencies one entry per line, indented by two
    // spaces and followed by a comma. The extension keys' values stay as
    // written, single quotes and missing spaces too.
    var f = try formatTest(&one(
        \\# § 1 One
        \\```toml
        \\platforms        = [ 'mobile',
        \\  "windows" ]
        \\status           = 'planned'
        \\assigned         = 'someone'
        \\excluded_android = 'No menu bar'
        \\dependencies     = ['specs/t.spec.md § 2 Two', "specs/t.spec.md § 3 Three"]
        \\x-b              = 'kept as written'
        \\x-a              = [1,2]
        \\```
        \\It MUST work.
        \\
        \\# § 2 Two
        \\
        \\It MUST work.
        \\
        \\# § 3 Three
        \\
        \\It MUST work.
        \\
    ), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md",
        \\# § 1 One
        \\```toml
        \\platforms        = ["mobile", "windows"]
        \\status           = "planned"
        \\assigned         = "someone"
        \\excluded_android = "No menu bar"
        \\dependencies     = [
        \\  "specs/t.spec.md § 2 Two",
        \\  "specs/t.spec.md § 3 Three",
        \\]
        \\x-b              = 'kept as written'
        \\x-a              = [1,2]
        \\```
        \\It MUST work.
        \\
        \\# § 2 Two
        \\
        \\It MUST work.
        \\
        \\# § 3 Three
        \\
        \\It MUST work.
        \\
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 3.5 Redundant metadata
test "an empty block stays when the next block would take its place" {
    // Found by fuzzing: without it, the code block below became metadata.
    const prose = "\n```toml\nx = 1\n```\nIt MUST work.\n";
    const content = "# § 1 One\n```toml\nstatus = \"done\"\n```\n" ++ prose;
    var f = try formatTest(&one(content), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md", "# § 1 One\n```toml\n```\n" ++ prose);
}

// specrail: verifies specs/cli/fmt.spec.md § 3.5 Redundant metadata
test "a done or unverified status that changes nothing is removed, and so is an empty block" {
    var f = try formatTest(&one(
        \\# § 1 Done already
        \\```toml
        \\status = "done"
        \\```
        \\It MUST work.
        \\
        \\# § 2 Planned
        \\```toml
        \\status = "planned"
        \\```
        \\## § 2.1 Finished early
        \\```toml
        \\status = "done"
        \\```
        \\It MUST work.
        \\
        \\# § 3 Extension only
        \\```toml
        \\status = "done"
        \\x-note = "kept"
        \\```
        \\It MUST work.
        \\
        \\# § 4 Unverified
        \\```toml
        \\status = "unverified"
        \\```
        \\## § 4.1 Tested
        \\```toml
        \\status = "done"
        \\```
        \\It MUST work.
        \\
        \\## § 4.2 Repeats its parent
        \\```toml
        \\status = "unverified"
        \\```
        \\It MUST work.
        \\
    ), &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/t.spec.md",
        \\# § 1 Done already
        \\It MUST work.
        \\
        \\# § 2 Planned
        \\```toml
        \\status = "planned"
        \\```
        \\## § 2.1 Finished early
        \\```toml
        \\status = "done"
        \\```
        \\It MUST work.
        \\
        \\# § 3 Extension only
        \\```toml
        \\x-note = "kept"
        \\```
        \\It MUST work.
        \\
        \\# § 4 Unverified
        \\```toml
        \\status = "unverified"
        \\```
        \\## § 4.1 Tested
        \\```toml
        \\status = "done"
        \\```
        \\It MUST work.
        \\
        \\## § 4.2 Repeats its parent
        \\It MUST work.
        \\
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 4.1 Scope
test "every spec file is formatted, or only those given, but what names them follows" {
    const spec_files = [_]project.SourceFile{
        .{ .path = "specs/a.spec.md", .content = "# § 3 A\n\nIt MUST a.\n" },
        .{ .path = "specs/b.spec.md", .content =
        \\#  § 1  B
        \\```toml
        \\dependencies = ["specs/a.spec.md § 3 A"]
        \\```
        \\It MUST b.
        \\
        },
    };
    const source_files = [_]project.SourceFile{
        .{ .path = "src/a.zig", .content = "// specrail: verifies specs/a.spec.md § 3 A\n" },
    };
    // With no paths, both files are formatted: b's heading and dependency list too.
    var all = try formatTest(&spec_files, &source_files, null);
    defer all.deinit();
    try all.expectAfter("specs/a.spec.md", "# § 1 A\n\nIt MUST a.\n");
    try all.expectAfter("specs/b.spec.md",
        \\# § 1 B
        \\```toml
        \\dependencies = [
        \\  "specs/a.spec.md § 1 A",
        \\]
        \\```
        \\It MUST b.
        \\
    );
    var f = try formatTest(&spec_files, &source_files, &.{"specs/a.spec.md"});
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 A\n\nIt MUST a.\n");
    try f.expectAfter("specs/b.spec.md",
        \\#  § 1  B
        \\```toml
        \\dependencies = ["specs/a.spec.md § 1 A"]
        \\```
        \\It MUST b.
        \\
    );
    try f.expectAfter("src/a.zig", "// specrail: verifies specs/a.spec.md § 1 A\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 4.1 Scope
test "fmt formats the spec files in a directory it is given, and with no arguments every one" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/auth/b.spec.md", "# § 2 B\n\nIt MUST b.\n");
    try s.write("specs/auth/deep/c.spec.md", "# § 2 C\n\nIt MUST c.\n");
    // Neither of these is in specs/auth, though one's name starts the same.
    const waits = "# § 2 A\n```toml\ndependencies = [\"specs/auth/b.spec.md § 2 B\"]\n```\n";
    try s.write("specs/a.spec.md", waits ++ "It MUST a.\n");
    try s.write("specs/authors.spec.md", "# § 2 D\n\nIt MUST d.\n");
    try s.write("src/t.zig", "// specrail: verifies specs/auth/deep/c.spec.md § 2 C\n" ++
        "// specrail: verifies specs/authors.spec.md § 2 D\n");
    const directory = try s.runAtRoot(&.{ "fmt", "specs/auth" });
    try testing.expectEqual(@as(u8, 0), directory.code);
    const b = "# § 1 B\n\nIt MUST b.\n";
    const c = "# § 1 C\n\nIt MUST c.\n";
    try testing.expectEqualStrings(b, try s.read("specs/auth/b.spec.md"));
    try testing.expectEqualStrings(c, try s.read("specs/auth/deep/c.spec.md"));
    // Only the number changes in specs/a.spec.md, in the entry that names B.
    const follows = "# § 2 A\n```toml\ndependencies = [\"specs/auth/b.spec.md § 1 B\"]\n```\n";
    try testing.expectEqualStrings(follows ++ "It MUST a.\n", try s.read("specs/a.spec.md"));
    const authors = "# § 2 D\n\nIt MUST d.\n";
    try testing.expectEqualStrings(authors, try s.read("specs/authors.spec.md"));
    try testing.expectEqualStrings("// specrail: verifies specs/auth/deep/c.spec.md § 1 C\n" ++
        "// specrail: verifies specs/authors.spec.md § 2 D\n", try s.read("src/t.zig"));
    const everything = try s.runAtRoot(&.{"fmt"});
    try testing.expectEqual(@as(u8, 0), everything.code);
    try testing.expectEqualStrings(
        "# § 1 A\n```toml\ndependencies = [\n  \"specs/auth/b.spec.md § 1 B\",\n]\n```\n" ++
            "It MUST a.\n",
        try s.read("specs/a.spec.md"),
    );
    try testing.expectEqualStrings("# § 1 D\n\nIt MUST d.\n", try s.read("specs/authors.spec.md"));
    try testing.expectEqualStrings(b, try s.read("specs/auth/b.spec.md"));
    try testing.expectEqualStrings(c, try s.read("specs/auth/deep/c.spec.md"));
}

// specrail: verifies specs/cli/fmt.spec.md § 4.3 Untouched lines
test "lines fmt does not rewrite keep their bytes and line endings" {
    var f = try formatTest(&.{
        .{ .path = "specs/t.spec.md", .content = "Intro.\r\n# § 3 One\r\n\r\nIt MUST work.  \r\n" },
        .{
            .path = "specs/u.spec.md",
            .content = "Intro.\n\n---\n\n# § 1 One\n\nIt  MUST  work.\n",
        },
    }, &.{}, null);
    defer f.deinit();
    try f.expectAfter(
        "specs/t.spec.md",
        "Intro.\r\n\r\n---\r\n# § 1 One\r\n\r\nIt MUST work.  \r\n",
    );
    try f.expectUnchanged("specs/u.spec.md");
}

// specrail: verifies specs/cli/fmt.spec.md § 4.4 Idempotence
test "formatting formatted files changes nothing" {
    const messy = [_]project.SourceFile{
        .{ .path = "specs/t.spec.md", .content =
        \\Intro.
        \\#  %  4  One
        \\
        \\```toml
        \\x-z = 1
        \\status = 'planned'
        \\dependencies = ["specs/t.spec.md % 9 Two"]
        \\```
        \\## § 4.7 Two
        \\
        \\It MUST work.
        \\
        },
    };
    const sources = [_]project.SourceFile{
        .{ .path = "src/a.zig", .content = "// specrail: verifies specs/t.spec.md § 4.7 Two\n" },
    };
    var first = try formatTest(&messy, &sources, null);
    defer first.deinit();
    const tidy = [_]project.SourceFile{
        .{ .path = "specs/t.spec.md", .content = first.after("specs/t.spec.md").? },
    };
    const tidy_sources = [_]project.SourceFile{
        .{ .path = "src/a.zig", .content = first.after("src/a.zig").? },
    };
    var second = try formatTest(&tidy, &tidy_sources, null);
    defer second.deinit();
    try testing.expectEqual(@as(usize, 0), second.outcome.changes.len);
}

// specrail: verifies specs/cli/fmt.spec.md § 4.4 Idempotence
test "a value whose lines end in carriage returns is formatted once" {
    // A carriage return the parser drops from the end of a line inside the
    // value, if kept, joins the line ending when written, and changes the
    // value the next run reads.
    const contents = [_][]const u8{
        "# § 1 One\n```toml\nx = [\n\r\r\n]\n```\n\nIt MUST work.\n",
        "# § 1 One\n```toml\nx = [\n  1,\r\r\r\n]\n```\n\nIt MUST work.\n",
    };
    for (contents) |content| {
        var first = try formatTest(&one(content), &.{}, null);
        defer first.deinit();
        var second = try formatTest(&one(first.after("specs/t.spec.md").?), &.{}, null);
        defer second.deinit();
        try second.expectUnchanged("specs/t.spec.md");
    }
}

// specrail: verifies specs/cli/fmt.spec.md § 4.5 Unparseable files
test "files whose tree or metadata cannot be read are left alone and reported" {
    var f = try formatTest(&.{
        .{ .path = "specs/a.spec.md", .content = "## § 3 Starts deep\n\nIt MUST work.\n" },
        .{
            .path = "specs/b.spec.md",
            .content = "# § 3 One\n```toml\nstatus = \n```\nIt MUST work.\n",
        },
        .{
            .path = "specs/c.spec.md",
            .content = "# § 3 One\n```toml\n# why\nstatus = \"planned\"\n```\nIt MUST work.\n",
        },
    }, &.{.{
        .path = "src/a.zig",
        .content = "// specrail: verifies specs/b.spec.md § 3 One\n",
    }}, null);
    defer f.deinit();
    try f.expectUnchanged("specs/a.spec.md");
    try f.expectUnchanged("specs/b.spec.md");
    try f.expectUnchanged("specs/c.spec.md");
    try f.expectUnchanged("src/a.zig");
    try f.expectProblem("must be level 1");
    try f.expectProblem("invalid metadata");
    try f.expectProblem("comments are not allowed");
}

// specrail: verifies specs/cli/fmt.spec.md § 4.5 Unparseable files
test "fmt prints the errors of each file it cannot read, and exits with status 1" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // The tree of one file cannot be built, nor the block of another parsed.
    const deep = "## § 3 Starts deep\n\nIt MUST work.\n";
    const invalid = "# § 3 One\n```toml\nstatus = \n```\nIt MUST work.\n";
    try s.write("specs/a.spec.md", deep);
    try s.write("specs/b.spec.md", invalid);
    try s.write("specs/c.spec.md", "# § 3 Fine\n\nIt MUST work.\n");
    const o = try s.runAtRoot(&.{"fmt"});
    try testing.expectEqual(@as(u8, 1), o.code);
    try testing.expectEqualStrings(
        "specs/a.spec.md:1:1: error: heading level 2 does not match § 3, which has 1 " ++
            "components [heading-level-mismatch]\n" ++
            "specs/a.spec.md:1:1: error: the first section heading is level 2; it must be " ++
            "level 1 ('#') [first-heading-not-level-1]\n" ++
            "specs/b.spec.md:1:1: error: § 3 is out of order; by its position it is § 1 " ++
            "[section-out-of-order]\n" ++
            "specs/b.spec.md:3:10: error: invalid metadata: expected a value [invalid-toml]\n" ++
            "specs/c.spec.md:1:1: note: formatted\n",
        o.stdout,
    );
    try testing.expectEqualStrings(deep, try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(invalid, try s.read("specs/b.spec.md"));
    try testing.expectEqualStrings("# § 1 Fine\n\nIt MUST work.\n", try s.read("specs/c.spec.md"));
}

// specrail: verifies specs/cli/fmt.spec.md § 4.5 Unparseable files
test "a citation in a file fmt cannot rewrite stays as it is" {
    // Found by fuzzing: the citation went stale, which fmt may not prevent
    // without touching the file.
    var f = try formatTest(&.{
        .{ .path = "specs/a.spec.md", .content = "# § 2 Two\n\nIt MUST work.\n" },
        .{
            .path = "specs/b.spec.md",
            .content = "## § 1 Deep\n* specrail: see specs/a.spec.md § 2 Two\n",
        },
    }, &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 Two\n\nIt MUST work.\n");
    try f.expectUnchanged("specs/b.spec.md");
    try f.expectProblem("must be level 1");
}

const bee: project.SourceFile = .{
    .path = "specs/b.spec.md",
    .content = "# § 1 Bee\n\nIt MUST buzz.\n",
};

fn linkFormat(a: []const u8, selected: ?[]const []const u8) !Formatted {
    return formatTest(&.{ .{ .path = "specs/a.spec.md", .content = a }, bee }, &.{}, selected);
}

// specrail: verifies specs/format/links.spec.md § 6.1 Writing targets
test "fmt writes the target of each link, or adds one where there is none" {
    var f = try linkFormat("# § 1 One\n\nIt MUST hold, as [§ 1 One], " ++
        "[specs/b.spec.md § 1 Bee](wrong) and [specs/b.spec.md]( b.spec.md ) say.\n", null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n\nIt MUST hold, as [§ 1 One](#-1-one), " ++
        "[specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) and [specs/b.spec.md](b.spec.md) say.\n");
}

// specrail: verifies specs/format/links.spec.md § 6.2 Own path
test "fmt takes the path out of a section link to its own file" {
    var f = try linkFormat("# § 1 One\n\nIt MUST be [specs/a.spec.md § 1 One](#-1-one).\n", null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n\nIt MUST be [§ 1 One](#-1-one).\n");
}

// specrail: verifies specs/format/links.spec.md § 6.3 Section sign in links
test "fmt writes § for a % in a section link's text" {
    var f = try linkFormat("# § 1 One\n\nIt MUST be [% 1 One](#-1-one) and " ++
        "[specs/b.spec.md % 1 Bee](b.spec.md#-1-bee).\n", null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n\nIt MUST be [§ 1 One](#-1-one) and " ++
        "[specs/b.spec.md § 1 Bee](b.spec.md#-1-bee).\n");
}

// specrail: verifies specs/format/links.spec.md § 6.4 Backslashes in links
test "fmt writes / for \\ in the path of a link to a spec file it formats" {
    var f = try linkFormat("# § 1 One\n\nIt MUST be " ++
        "[specs\\b.spec.md § 1 Bee](b.spec.md#-1-bee) " ++
        "and [specs\\b.spec.md](b.spec.md).\n", null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n\nIt MUST be " ++
        "[specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) and [specs/b.spec.md](b.spec.md).\n");
}

// specrail: verifies specs/format/links.spec.md § 6.5.1 fmt
test "fmt rewrites the section links that named a section it renumbers" {
    const a = "# § 1 One\n\nIt MUST be [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee).\n";
    const inserted: project.SourceFile = .{
        .path = "specs/b.spec.md",
        .content = "# § 7 New\n\nIt MUST be new.\n\n# § 1 Bee\n\nIt MUST buzz.\n",
    };
    const specs = [_]project.SourceFile{ .{ .path = "specs/a.spec.md", .content = a }, inserted };
    var f = try formatTest(&specs, &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n\nIt MUST be " ++
        "[specs/b.spec.md § 2 Bee](b.spec.md#-2-bee).\n");
}

// specrail: verifies specs/format/links.spec.md § 9.6 Removing targets
test "fmt takes the target out of each section link and file link in a reason" {
    var f = try linkFormat("# § 1 One\n```toml\nunjudged = \"[§ 1 One](#-1-one), " ++
        "[specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) and [specs/b.spec.md](b.spec.md)\"\n" ++
        "```\n\nIt MUST hold.\n", null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n```toml\nunjudged = \"[§ 1 One], " ++
        "[specs/b.spec.md § 1 Bee] and [specs/b.spec.md]\"\n" ++
        "```\n\nIt MUST hold.\n");
}

// specrail: see specs/format/links.spec.md § 9.6 Removing targets
test "fmt keeps the target of a link out of the project, and a parenthesis after a target" {
    var f = try linkFormat("# § 1 One\n```toml\nunjudged = \"[RFC § 1 X](https://x.y/z) " ++
        "and [§ 1 One](#-1-one)(or so)\"\n```\n\nIt MUST hold.\n", null);
    defer f.deinit();
    // Right after the link, `(or so)` would be its target in turn.
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n```toml\nunjudged = " ++
        "\"[RFC § 1 X](https://x.y/z) and [§ 1 One] (or so)\"\n```\n\nIt MUST hold.\n");
}

// specrail: verifies specs/format/links.spec.md § 9.7 Canonical links in reasons
test "fmt writes the links in reasons without their own path, with § and with /" {
    var f = try linkFormat("# § 1 One\n```toml\nunjudged = '[specs/a.spec.md § 1 One], " ++
        "[% 1 One], [specs\\b.spec.md % 1 Bee] and [specs\\b.spec.md]'\n```\n\n" ++
        "It MUST hold.\n", null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n```toml\nunjudged = \"[§ 1 One], " ++
        "[§ 1 One], [specs/b.spec.md § 1 Bee] and [specs/b.spec.md]\"\n```\n\n" ++
        "It MUST hold.\n");
}

// specrail: verifies specs/format/links.spec.md § 9.8.1 fmt
test "fmt rewrites the links in reasons that named a section it renumbers" {
    // Say "hi" has quotes, which the reason's string escapes.
    const a = "# § 1 One\n```toml\n" ++
        "unjudged = \"as [specs/b.spec.md § 1 Say \\\"hi\\\"] \\\\o/\"\n" ++
        "```\n\nIt MUST hold.\n\n# § 5 Five\n```toml\nunjudged = \"[§ 5 Five]\"\n```\n\n" ++
        "It MUST hold.\n";
    const inserted: project.SourceFile = .{
        .path = "specs/b.spec.md",
        .content = "# § 7 New\n\nIt MUST be new.\n\n# § 1 Say \"hi\"\n\nIt MUST buzz.\n",
    };
    const specs = [_]project.SourceFile{ .{ .path = "specs/a.spec.md", .content = a }, inserted };
    const followed = "unjudged = \"as [specs/b.spec.md § 2 Say \\\"hi\\\"] \\\\o/\"\n";
    var f = try formatTest(&specs, &.{}, null);
    defer f.deinit();
    try f.expectAfter("specs/a.spec.md", "# § 1 One\n```toml\n" ++ followed ++
        "```\n\nIt MUST hold.\n\n# § 2 Five\n```toml\nunjudged = \"[§ 2 Five]\"\n```\n\n" ++
        "It MUST hold.\n");
    // A file that fmt is not asked to format follows too.
    var other = try formatTest(&specs, &.{}, &.{"specs/b.spec.md"});
    defer other.deinit();
    try other.expectAfter("specs/a.spec.md", "# § 1 One\n```toml\n" ++ followed ++
        "```\n\nIt MUST hold.\n\n# § 5 Five\n```toml\nunjudged = \"[§ 5 Five]\"\n```\n\n" ++
        "It MUST hold.\n");
}

// specrail: verifies specs/format/links.spec.md § 6.8 Targets kept
test "a target that was right before fmt changes the project is right after" {
    const inserted: project.SourceFile = .{
        .path = "specs/b.spec.md",
        .content = "# § 7 New\n\nIt MUST be new.\n\n# § 1 Bee\n\nIt MUST buzz.\n",
    };
    // File c, which fmt is not asked to format, links to Bee, which moves to § 2,
    // and to b, which stays where it is.
    const c: project.SourceFile = .{
        .path = "specs/x/c.spec.md",
        .content = "# § 1 See\n\nIt MUST see [specs/b.spec.md § 1 Bee](../b.spec.md#-1-bee) " ++
            "in [specs/b.spec.md](../b.spec.md).\n",
    };
    var f = try formatTest(&.{ inserted, c }, &.{}, &.{"specs/b.spec.md"});
    defer f.deinit();
    try f.expectAfter("specs/x/c.spec.md", "# § 1 See\n\nIt MUST see " ++
        "[specs/b.spec.md § 2 Bee](../b.spec.md#-2-bee) in [specs/b.spec.md](../b.spec.md).\n");
}

// specrail: see specs/format/links.spec.md § 1.1 Link text
test "fmt writes nothing into a code span that runs over the end of a line" {
    const text = "# § 1 One\n\nIt MUST hold, as `code\nand [§ 1 One] end` say.\n";
    var f = try formatTest(&one(text), &.{}, null);
    defer f.deinit();
    try f.expectUnchanged("specs/t.spec.md");
}

fn unformattedProject(s: *sandbox.Sandbox) !void {
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 2 One\n\nIt MUST work.\n");
    try s.write("src/a_test.zig", "// specrail: verifies specs/a.spec.md § 2 One\n");
}

// specrail: verifies specs/cli/fmt.spec.md § 4.2 Check mode
test "fmt --check reports each file it would change as an error, and writes nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // A spec file whose § 2 is § 1 by position, and a reference to it.
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 2 One\n\nIt MUST work.\n");
    try s.write("src/a_test.zig", "// specrail: verifies specs/a.spec.md § 2 One\n");
    const checked = try s.runAtRoot(&.{ "fmt", "--check" });
    try testing.expectEqual(@as(u8, 1), checked.code);
    try testing.expectEqualStrings(
        "specs/a.spec.md:1:1: error: not formatted; run specrail fmt [unformatted-file]\n" ++
            "src/a_test.zig:1:1: error: not formatted; run specrail fmt [unformatted-file]\n",
        checked.stdout,
    );
    try testing.expectEqualStrings("# § 2 One\n\nIt MUST work.\n", try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        "// specrail: verifies specs/a.spec.md § 2 One\n",
        try s.read("src/a_test.zig"),
    );
    // Once fmt has written both, --check has nothing to report.
    const written = try s.runAtRoot(&.{"fmt"});
    try testing.expectEqual(@as(u8, 0), written.code);
    try testing.expectEqualStrings("# § 1 One\n\nIt MUST work.\n", try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        "// specrail: verifies specs/a.spec.md § 1 One\n",
        try s.read("src/a_test.zig"),
    );
    const clean = try s.runAtRoot(&.{ "fmt", "--check" });
    try testing.expectEqual(@as(u8, 0), clean.code);
    try testing.expectEqualStrings("", clean.stdout);
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
}

// specrail: verifies specs/cli/fmt.spec.md § 4.6 Diagnostic lines
test "fmt prints its diagnostics to stdout as lines sorted by path, then line, then column" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 2 One\n\nIt MUST work.\n");
    // Two sections of one number and title keep fmt out of this file, and
    // it reports the file's problems instead: on line 1, twice on line 6, and
    // on line 8 at columns 17 and 20, one for each entry that is no string.
    try s.write("specs/b.spec.md", "Intro.\n# § 1 One\n\nIt MUST work.\n\n" ++
        "# § 1 One\n```toml\ndependencies = [1, 2]\n```\nIt MUST work.\n");
    // The spec files are planned before the other files, but a_test.zig
    // sorts before them all, and src/b_test.zig after.
    try s.write("a_test.zig", "// specrail: verifies specs/a.spec.md § 2 One\n");
    try s.write("src/b_test.zig", "x\n// specrail: verifies specs/a.spec.md § 2 One\n");
    const o = try s.runAtRoot(&.{ "fmt", "--check" });
    try testing.expectEqual(@as(u8, 1), o.code);
    try testing.expectEqualStrings(
        "a_test.zig:1:1: error: not formatted; run specrail fmt [unformatted-file]\n" ++
            "specs/a.spec.md:1:1: error: not formatted; run specrail fmt [unformatted-file]\n" ++
            "specs/b.spec.md:1:1: error: content before the first section heading; " ++
            "a '---' separator is missing or misplaced [content-before-first-section]\n" ++
            "specs/b.spec.md:6:1: error: duplicate section § 1 One; " ++
            "references cannot tell the two apart [duplicate-section]\n" ++
            "specs/b.spec.md:6:1: error: § 1 is out of order; by its position it is § 2 " ++
            "[section-out-of-order]\n" ++
            "specs/b.spec.md:8:17: error: dependency entries must be strings, not an integer " ++
            "[wrong-metadata-type]\n" ++
            "specs/b.spec.md:8:20: error: dependency entries must be strings, not an integer " ++
            "[wrong-metadata-type]\n" ++
            "src/b_test.zig:2:1: error: not formatted; run specrail fmt [unformatted-file]\n",
        o.stdout,
    );
    try testing.expectEqualStrings("", o.stderr);
}

// specrail: verifies specs/cli/fmt.spec.md § 4.7 JSON output
test "fmt --check --json prints one JSON object" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try unformattedProject(&s);
    const o = try s.runAtRoot(&.{ "fmt", "--check", "--json" });
    try testing.expectEqual(@as(u8, 1), o.code);
    try testing.expectEqualStrings(
        "{\"diagnostics\":[" ++
            "{\"path\":\"specs/a.spec.md\",\"line\":1,\"column\":1,\"severity\":\"error\"," ++
            "\"code\":\"unformatted-file\",\"message\":\"not formatted; run specrail fmt\"}," ++
            "{\"path\":\"src/a_test.zig\",\"line\":1,\"column\":1,\"severity\":\"error\"," ++
            "\"code\":\"unformatted-file\",\"message\":\"not formatted; run specrail fmt\"}]," ++
            "\"summary\":{\"files\":2}}\n",
        o.stdout,
    );
    try testing.expectEqual(@as(u8, 2), (try s.runAtRoot(&.{ "fmt", "--json" })).code);
}

// specrail: verifies specs/cli/fmt.spec.md § 4.8 Symbolic links
test "fmt refuses to write through a symbolic link" {
    const reference = "// specrail: verifies specs/a.spec.md § 2 One\n";
    var outside = try sandbox.Sandbox.init();
    defer outside.deinit();
    try outside.write("t.zig", reference);
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const misnumbered = "# § 2 One\n\nIt MUST work.\n";
    try s.write("specs/a.spec.md", misnumbered);
    const target = try std.Io.Dir.path.join(testing.allocator, &.{ outside.root, "t.zig" });
    defer testing.allocator.free(target);
    try s.symlink(target, "src/t.zig");
    const o = try s.runAtRoot(&.{"fmt"});
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "src/t.zig is a symbolic link");
    try testing.expectEqualStrings(misnumbered, try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(reference, try outside.read("t.zig"));
    // With --check nothing is written, so the link is no hazard.
    try testing.expectEqual(@as(u8, 1), (try s.runAtRoot(&.{ "fmt", "--check" })).code);
}

// specrail: verifies specs/cli/fmt.spec.md § 4.9 Failed writes
test "when a file cannot be written, fmt changes nothing and cleans up" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const misnumbered = "# § 2 One\n\nIt MUST work.\n";
    try s.write("specs/a.spec.md", misnumbered);
    const reference = "// specrail: verifies specs/a.spec.md § 2 One\n";
    try s.write("src/t.zig", reference);
    // The spec file is written first, and then src/t.zig. Something already
    // at src/t.zig's temporary path makes the second write fail after the
    // first is staged.
    try s.write("src/.t.zig.1.specrail-tmp/blocker", "");
    const o = try s.runAtRoot(&.{"fmt"});
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "cannot write src/t.zig");
    try sandbox.expectContains(o.stderr, "nothing was changed");
    try testing.expectEqualStrings(misnumbered, try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(reference, try s.read("src/t.zig"));
    try testing.expect(!s.exists("specs/.a.spec.md.0.specrail-tmp"));
    try testing.expect(s.exists("src/.t.zig.1.specrail-tmp/blocker"));
    // With nothing in the way, the same command replaces both.
    try s.tmp.dir.deleteTree(testing.io, "src/.t.zig.1.specrail-tmp");
    const done = try s.runAtRoot(&.{"fmt"});
    try testing.expectEqual(@as(u8, 0), done.code);
    try testing.expectEqualStrings("# § 1 One\n\nIt MUST work.\n", try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        "// specrail: verifies specs/a.spec.md § 1 One\n",
        try s.read("src/t.zig"),
    );
}

// specrail: verifies specs/cli/fmt.spec.md § 4.9 Failed writes
test "whichever file cannot be written, fmt has replaced no other yet" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const before = [_][2][]const u8{
        .{ "specs/a.spec.md", "# § 2 One\n\nIt MUST work.\n" },
        .{ "specs/b.spec.md", "# § 2 Two\n\nIt MUST work.\n" },
        .{ "src/t.zig", "// specrail: verifies specs/a.spec.md § 2 One\n" },
    };
    for (before) |file| try s.write(file[0], file[1]);
    // Each file's new content is written beside it first. Something already
    // at that temporary path makes the write of one of the three fail.
    const temporaries = [_][]const u8{
        "specs/.a.spec.md.0.specrail-tmp",
        "specs/.b.spec.md.1.specrail-tmp",
        "src/.t.zig.2.specrail-tmp",
    };
    for (temporaries, before) |temporary, unwritable| {
        try s.write(try arena.print("{s}/blocker", .{temporary}), "");
        const o = try s.runAtRoot(&.{"fmt"});
        try testing.expectEqual(@as(u8, 2), o.code);
        const says = try arena.print("cannot write {s}", .{unwritable[0]});
        try sandbox.expectContains(o.stderr, says);
        // All three are as they were, so none was replaced before the failure.
        for (before) |file| try testing.expectEqualStrings(file[1], try s.read(file[0]));
        try s.tmp.dir.deleteTree(testing.io, temporary);
    }
    // With nothing in the way, fmt replaces all three.
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"fmt"})).code);
    for (before) |file| {
        try testing.expect(!std.mem.eql(u8, file[1], try s.read(file[0])));
    }
}

// specrail: verifies specs/cli/fmt.spec.md § 4.9 Failed writes
test "fmt keeps the permissions of the files it rewrites" {
    // Windows has no permission bits for fmt to keep.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 2 One\n\nIt MUST work.\n");
    try s.write("run.sh", "#!/bin/sh\n# specrail: verifies specs/a.spec.md § 2 One\n");
    const executable: std.Io.File.Permissions = .fromMode(0o755);
    try s.tmp.dir.setFilePermissions(testing.io, "run.sh", executable, .{});
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"fmt"})).code);
    try testing.expectEqualStrings(
        "#!/bin/sh\n# specrail: verifies specs/a.spec.md § 1 One\n",
        try s.read("run.sh"),
    );
    const st = try s.tmp.dir.statFile(testing.io, "run.sh", .{});
    try testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
}

// ---------------------------------------------------------------- fuzz tests

const check = @import("../commands/check.zig");
const fuzzed = @import("edit.zig").fuzzed;
const fuzzing = @import("../testing/fuzzing.zig");

/// The made-up project of `specs` and `sources`.
fn madeUpProject(
    specs: []const project.SourceFile,
    sources: []const project.SourceFile,
) project.Project {
    return .{
        .root = "/nonexistent/specrail-fuzz",
        .config = .{ .spec_root = "specs" },
        .spec_files = specs,
        .source_files = sources,
    };
}

/// `files` with `made` made.
fn applied(
    arena: Allocator,
    files: []const project.SourceFile,
    made: []const Change,
) Allocator.Error![]const project.SourceFile {
    const out = try arena.dupe(project.SourceFile, files);
    for (out) |*f| {
        for (made) |c| {
            if (std.mem.eql(u8, c.path, f.path)) f.content = c.after;
        }
    }
    return out;
}

/// Shows what fmt did to one file, for a failure.
fn show(change: Change) void {
    const parts = .{ change.path, change.before, change.after };
    std.debug.print("--- {s} before\n{s}\n--- after\n{s}\n---\n", parts);
}

/// Formatting changes nothing in fmt's own output, and every reference,
/// citation and dependency entry that named a section exactly still does
/// afterwards.
fn formatTwice(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const specs = [_]project.SourceFile{
        .{ .path = fuzzing.spec_paths[0], .content = try fuzzing.specText(smith, arena) },
        .{ .path = fuzzing.spec_paths[1], .content = try fuzzing.specText(smith, arena) },
    };
    const sources = [_]project.SourceFile{
        .{ .path = "src/t.zig", .content = try fuzzing.sourceText(smith, arena) },
    };
    const once = try plan(arena, &specs, &sources, null, .{
        .declared = &fuzzing.platforms,
        .flavor = .github,
    });
    const specs_after = try applied(arena, &specs, once.changes);
    const sources_after = try applied(arena, &sources, once.changes);
    const twice = try plan(arena, specs_after, sources_after, null, .{
        .declared = &fuzzing.platforms,
        .flavor = .github,
    });
    if (twice.changes.len != 0) {
        for (once.changes) |c| show(c);
        for (twice.changes) |c| show(c);
        return error.TestNotIdempotent;
    }
    const before = try check.analyze(arena, .{ .spec_files = &specs, .source_files = &sources }, 0);
    const input_after: check.Input = .{ .spec_files = specs_after, .source_files = sources_after };
    const after = try check.analyze(arena, input_after, 0);
    if (after.references.len < before.references.len) {
        for (once.changes) |c| show(c);
        return error.TestReferenceLost;
    }
    // Citations and dependency entries too: every one that matched still
    // does, except in the spec files fmt must not touch.
    const before_project = madeUpProject(&specs, &sources);
    const matched_before = try fuzzed.countNames(arena, before_project, .rewritable_files);
    const after_project = madeUpProject(specs_after, sources_after);
    const matched_after = try fuzzed.countNames(arena, after_project, .rewritable_files);
    if (matched_after < matched_before) {
        for (once.changes) |c| show(c);
        return error.TestReferenceLost;
    }
}

// specrail: see specs/cli/fmt.spec.md § 2.2 Rewrite references
// specrail: see specs/cli/fmt.spec.md § 4.4 Idempotence
test "fuzz: fmt's output is its own, and references still match" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, formatTwice, .{ .corpus = corpus });
}

// ---------------------------------------------------------------- naughty strings

const blns = @import("../testing/blns.zig");

/// Formatting renumbers a misnumbered section titled `s`, and the references
/// to it, in line and block comments, follow; formatting again changes
/// nothing.
fn renumberTitled(arena: Allocator, s: []const u8) !void {
    const specs = [_]project.SourceFile{.{
        .path = "specs/a.spec.md",
        .content = try std.mem.concat(arena, u8, &.{ "# § 2 ", s, "\n\nIt MUST work.\n" }),
    }};
    const sources = [_]project.SourceFile{.{
        .path = "src/t.zig",
        .content = try std.mem.concat(arena, u8, &.{
            "/* specrail: verifies specs/a.spec.md § 2 ",
            s,
            " */\n",
            "// specrail: verifies specs/a.spec.md § 2 ",
            s,
            "\n",
        }),
    }};
    const once = try plan(arena, &specs, &sources, null, .{
        .declared = &.{},
        .flavor = .github,
    });
    const specs_after = try applied(arena, &specs, once.changes);
    const sources_after = try applied(arena, &sources, once.changes);
    errdefer for (once.changes) |c| show(c);
    const twice = try plan(arena, specs_after, sources_after, null, .{
        .declared = &.{},
        .flavor = .github,
    });
    try testing.expectEqual(@as(usize, 0), twice.changes.len);
    const before = madeUpProject(&specs, &sources);
    const after = madeUpProject(specs_after, sources_after);
    const matched_before = try fuzzed.countNames(arena, before, .rewritable_files);
    try testing.expect(try fuzzed.countNames(arena, after, .rewritable_files) >= matched_before);
    // A title the heading accepts is named at least by the block comment.
    const first_line = s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len];
    if (std.mem.trim(u8, first_line, " \t\r").len == 0) return;
    const input: check.Input = .{ .spec_files = specs_after, .source_files = sources_after };
    try testing.expect((try check.analyze(arena, input, 0)).references.len >= 1);
}

test "naughty strings: fmt renumbers a section titled with any, and its references follow" {
    var list_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer list_arena.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (try blns.all(list_arena.allocator())) |s| {
        _ = arena_state.reset(.retain_capacity);
        errdefer std.debug.print("title: \"{f}\"\n", .{std.zig.fmtString(s)});
        try renumberTitled(arena_state.allocator(), s);
    }
}
