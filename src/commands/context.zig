//! `specrail context`: prints what an agent should read before working on a
//! section, from the most general context down to the section itself.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const check = @import("check.zig");
const cli = @import("../cli.zig");
const files = @import("../files.zig");
const links = @import("../spec/links.zig");
const platforms = @import("../spec/platforms.zig");
const project = @import("../project.zig");
const refs = @import("../spec/refs.zig");
const spec = @import("../spec/spec.zig");

/// Help text for `specrail context --help`.
pub const usage =
    \\Usage: specrail context <path> [§ <number> [<title>]]
    \\
    \\Print what to read before working on a section: the context of every spec
    \\file above it, its ancestors, the section and its subsections, its
    \\dependencies, and the tests that verify it, each with the other sections it
    \\also verifies. Given only a spec file, print its context and an outline of
    \\its sections. Paths are relative to the project root, and `%` may stand in
    \\for `§`. A section can be pasted from a reference or citation with its
    \\word, `verifies` or `see`.
    \\
    \\Options:
    \\  --help   Show this help
    \\
;

/// Writes the pieces of the output, with a blank line between them.
const Printer = struct {
    out: *Writer,
    started: bool = false,

    fn gap(pr: *Printer) Writer.Error!void {
        if (pr.started) try pr.out.writeByte('\n');
        pr.started = true;
    }

    /// Writes the lines of `range`, trimmed of blank lines at either end, after
    /// a marker naming the file and the line they start on.
    fn piece(pr: *Printer, file: *const spec.SpecFile, range: spec.Range) Writer.Error!void {
        var start = range.start;
        var end = range.end;
        while (start < end and isBlank(file.lines[start])) start += 1;
        while (end > start and isBlank(file.lines[end - 1])) end -= 1;
        if (start == end) return;
        try pr.gap();
        try pr.out.print("<!-- {s}:{d} -->\n", .{ file.path, start + 1 });
        for (file.lines[start..end], start + 1..) |line, n| {
            try links.writeWithoutTargets(pr.out, line, file.linksOn(@intCast(n)));
            try pr.out.writeByte('\n');
        }
    }
};

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

fn missing(ctx: *cli.Ctx, comptime fmt: []const u8, args: anytype) Writer.Error!u8 {
    try ctx.stderr.print("specrail: " ++ fmt ++ "\n", args);
    return 1;
}

/// Runs `specrail context` and returns its exit status.
pub fn run(ctx: *cli.Ctx, args: []const []const u8) cli.Error!u8 {
    if (args.len == 0) return cli.usageError(ctx, "context", "missing a spec file or section", .{});
    const joined = try std.mem.join(ctx.arena, " ", args);
    // What follows the marker on any line can be pasted, word and all.
    const address = std.mem.trim(u8, refs.withoutWord(joined), " \t");
    const p = (try project.open(ctx)) orelse return 2;
    const input: check.Input = .{
        .spec_files = p.spec_files,
        .source_files = p.source_files,
        .platforms = p.config.platforms,
        .markdown_flavor = p.config.markdown_flavor,
    };
    const an = try check.analyze(ctx.arena, input, ctx.now);
    var pr: Printer = .{ .out = ctx.stdout };

    if (std.mem.findAny(u8, address, " \t") == null) {
        const path = try cli.argumentPath(ctx, address);
        const file = an.file(path) orelse {
            return missing(ctx, "there is no spec file {s}", .{path});
        };
        try writeAncestry(ctx.arena, &pr, an, p.config.spec_root, file);
        try writeOutline(&pr, file);
        return 0;
    }
    var form = switch (refs.parseForm(address, .optional)) {
        .err => |msg| return cli.usageError(
            ctx,
            "context",
            "'{s}' is not a section: {s}",
            .{ address, msg },
        ),
        .ok => |f| f,
    };
    form.path = try cli.argumentPath(ctx, form.path);
    const file = an.file(form.path) orelse {
        return missing(ctx, "there is no spec file {s}", .{form.path});
    };
    const index = for (file.sections, 0..) |s, i| {
        if (std.mem.eql(u8, s.number, form.number)) break i;
    } else return missing(ctx, "{s} has no § {s}", .{ form.path, form.number });
    const s = file.sections[index];
    if (form.title.len > 0 and !std.mem.eql(u8, form.title, s.title)) {
        return missing(
            ctx,
            "stale address {s} § {s} {s}: the section is now § {s} {s}",
            .{ form.path, form.number, form.title, s.number, s.title },
        );
    }
    try writeReading(ctx.arena, &pr, an, p.config.spec_root, .{ .file = file, .index = index });
    try writeDependencies(ctx.arena, &pr, an, file, index);
    try writeCells(ctx.arena, &pr, an, file, index);
    try writeVerifiers(ctx.arena, &pr, an, file, index);
    return 0;
}

/// The context of each ancestor file, outermost first, then the file's own.
fn writeAncestry(
    arena: Allocator,
    pr: *Printer,
    an: check.Analysis,
    spec_root: []const u8,
    file: *const spec.SpecFile,
) cli.Error!void {
    for (try files.ancestorFiles(arena, spec_root, file.path, &an.by_path)) |path| {
        const parent = an.file(path).?;
        try pr.piece(parent, parent.context);
    }
    try pr.piece(file, file.context);
}

/// A section: its spec file, and its index among the file's sections.
const At = struct {
    file: *const spec.SpecFile,
    index: usize,
};

/// What to read of the section `at`: the context of every spec file above
/// it and of its own, its ancestors, and the section.
fn writeReading(
    arena: Allocator,
    pr: *Printer,
    an: check.Analysis,
    spec_root: []const u8,
    at: At,
) cli.Error!void {
    try writeAncestry(arena, pr, an, spec_root, at.file);
    try writeSection(pr, at.file, at.index);
}

/// What `specrail context` prints of the section at `index` of `file`
/// before its dependencies, cells and tests, which the judge is shown.
pub fn reading(
    arena: Allocator,
    an: check.Analysis,
    spec_root: []const u8,
    file: *const spec.SpecFile,
    index: usize,
) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    var pr: Printer = .{ .out = &out.writer };
    // Writing to memory fails only for want of it.
    const at: At = .{ .file = file, .index = index };
    writeReading(arena, &pr, an, spec_root, at) catch return error.OutOfMemory;
    return out.written();
}

/// Every section heading in the file, without prose or metadata.
fn writeOutline(pr: *Printer, file: *const spec.SpecFile) Writer.Error!void {
    if (file.sections.len == 0) return;
    try pr.gap();
    try pr.out.print("<!-- {s}:{d} -->\n", .{ file.path, file.sections[0].line });
    for (file.sections) |s| {
        try pr.out.writeAll(file.lines[s.line - 1]);
        try pr.out.writeByte('\n');
    }
}

/// The section's ancestors, top-level first, each without its other children;
/// then the section with its whole subtree.
fn writeSection(pr: *Printer, file: *const spec.SpecFile, index: usize) Writer.Error!void {
    // Each parent is one level up, and there are six levels at most.
    var chain: [6]usize = undefined;
    var depth: usize = 0;
    var next = file.sections[index].parent;
    while (next) |i| : (next = file.sections[i].parent) {
        chain[depth] = i;
        depth += 1;
    }
    for (0..depth) |k| {
        const a = file.sections[chain[depth - 1 - k]];
        try pr.piece(file, .{ .start = a.line - 1, .end = a.own_end });
    }
    const s = file.sections[index];
    try pr.piece(file, .{ .start = s.line - 1, .end = s.subtree_end });
}

/// The dependency entries of the section and its ancestors, each with the
/// status of the section it names: its effective status, or for a section
/// with a scope, the status of each cell that is not done.
fn writeDependencies(
    arena: Allocator,
    pr: *Printer,
    an: check.Analysis,
    file: *const spec.SpecFile,
    index: usize,
) cli.Error!void {
    var listed = false;
    var next: ?usize = index;
    while (next) |i| : (next = file.sections[i].parent) {
        const m = file.sections[i].metadata orelse continue;
        for (m.dependencies) |dep| {
            if (!listed) {
                try pr.gap();
                try pr.out.writeAll("Dependencies:\n");
                listed = true;
            }
            const f = dep.form;
            const status = try statusOf(arena, an, f);
            try pr.out.print("- {s} § {s} {s} ({s})\n", .{ f.path, f.number, f.title, status });
        }
    }
}

/// The status, in words, of the section that `f` names; `stale` when its
/// title is not the section's, and `not found` when there is none.
fn statusOf(arena: Allocator, an: check.Analysis, f: refs.Form) Allocator.Error![]const u8 {
    const fi = an.by_path.get(f.path) orelse return "not found";
    const target = &an.specs[fi];
    const i = for (target.sections, 0..) |s, k| {
        if (std.mem.eql(u8, s.number, f.number)) break k;
    } else return "not found";
    if (!std.mem.eql(u8, target.sections[i].title, f.title)) return "stale";
    return platforms.describe(arena, target, i, an.scopes[fi][i], an.platforms);
}

/// For a section with a scope, the status of each of its cells, then each
/// platform excluded on it or above it, with the reason given.
fn writeCells(
    arena: Allocator,
    pr: *Printer,
    an: check.Analysis,
    file: *const spec.SpecFile,
    index: usize,
) cli.Error!void {
    const fi = an.by_path.get(file.path).?;
    const scope = an.scopes[fi][index] orelse return;
    try pr.gap();
    try pr.out.writeAll("Platforms:\n");
    var it = scope.iterator(.{});
    while (it.next()) |p| {
        const name = an.platforms[p].name;
        const status = platforms.cellStatus(file, index, name);
        try pr.out.print("- {s}: {s}\n", .{ name, status.name() });
    }
    for (try platforms.exclusions(arena, file, index)) |k| {
        try pr.out.print("- {s}: excluded: {s}\n", .{ k.platform, k.value.text });
    }
}

/// Whether `r` names the section numbered `number` in the spec file at
/// `path`, or a leaf below it.
fn inSubtree(r: check.Reference, path: []const u8, number: []const u8) bool {
    if (!std.mem.eql(u8, r.form.path, path)) return false;
    const n = r.form.number;
    const below = n.len > number.len and n[number.len] == '.' and
        std.mem.startsWith(u8, n, number);
    return below or std.mem.eql(u8, n, number);
}

fn byLocation(groups: []const check.Group, a: usize, b: usize) bool { // order: reads as a < b
    return switch (std.mem.order(u8, groups[a].path, groups[b].path)) {
        .lt => true,
        .gt => false,
        .eq => groups[a].line < groups[b].line,
    };
}

/// Where each test that verifies the section, or a leaf below it, starts:
/// the first line of its reference group. Under each, the leaves outside the
/// section that the same test also verifies.
fn writeVerifiers(
    arena: Allocator,
    pr: *Printer,
    an: check.Analysis,
    file: *const spec.SpecFile,
    index: usize,
) cli.Error!void {
    const number = file.sections[index].number;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(arena);
    for (an.references) |r| {
        if (!inSubtree(r, file.path, number)) continue;
        if (std.mem.findScalar(usize, found.items, r.group) == null) {
            try found.append(arena, r.group);
        }
    }
    if (found.items.len == 0) return;
    std.mem.sort(usize, found.items, an.groups, byLocation);
    try pr.gap();
    try pr.out.writeAll("Verified by:\n");
    for (found.items) |gi| {
        const g = an.groups[gi];
        try pr.out.print("- {s}:{d}", .{ g.path, g.line });
        try writeCovered(arena, pr, an, gi, .{ .path = file.path, .number = number });
        var also = false;
        others: for (an.references) |r| {
            if (r.group != gi or inSubtree(r, file.path, number)) continue :others;
            if (!also) try pr.out.writeAll(", which also verifies:");
            also = true;
            try pr.out.print("\n  - {s} § {s} {s}", .{ r.form.path, r.form.number, r.form.title });
        }
        try pr.out.writeByte('\n');
    }
}

/// The section a listing is about: its spec file and number.
const About = struct {
    path: []const u8,
    number: []const u8,
};

/// After the location of the reference group `gi`, the platforms whose
/// cells its references to the section `about`, or a leaf below it, cover;
/// nothing when none of them names a leaf with a scope.
fn writeCovered(
    arena: Allocator,
    pr: *Printer,
    an: check.Analysis,
    gi: usize,
    about: About,
) cli.Error!void {
    var covered: ?platforms.Set = null;
    for (an.references) |r| {
        if (r.group != gi or !inSubtree(r, about.path, about.number)) continue;
        const covers = r.covers orelse continue;
        if (covered) |*set| set.setUnion(covers) else covered = try covers.clone(arena);
    }
    const set = covered orelse return;
    if (set.count() == 0) return pr.out.writeAll(" (no platform)");
    try pr.out.print(" ({s})", .{try platforms.nameList(arena, set, an.platforms)});
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

/// A project with a root file, a parent file, and nested sections, for `context`.
fn contextProject(s: *sandbox.Sandbox) !void {
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/root.spec.md", "Root context.\n");
    try s.write("specs/auth.spec.md",
        \\Auth context.
        \\
        \\---
        \\
        \\# § 1 Auth wide
        \\
        \\Every endpoint MUST be rate limited.
        \\
    );
    try s.write("specs/auth/login.spec.md",
        \\Login context.
        \\
        \\---
        \\
        \\# § 1 Login
        \\```toml
        \\dependencies = ["specs/auth.spec.md § 1 Auth wide"]
        \\```
        \\
        \\Login parent prose.
        \\
        \\## § 1.1 Providers
        \\```toml
        \\x-owner = "identity team"
        \\```
        \\
        \\Providers prose.
        \\
        \\### § 1.1.1 Google
        \\
        \\It MUST accept Google.
        \\
        \\## § 1.2 Password
        \\
        \\It MUST accept a password.
        \\
    );
    try s.write("src/a_test.zig",
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\test "password" {}
        \\// specrail: verifies specs/auth/login.spec.md § 1.1.1 Google
        \\test "google" {}
        \\
    );
}

/// A project whose sections have a scope: three platforms, windows excluded
/// on § 1, § 1.1 Store planned on android, every cell of § 1.2 Cache done,
/// and § 1.3 Sync depending on both. shared/SyncTest.kt, which ios and
/// android include, verifies Sync and Store in one group.
fn clientsProject(s: *sandbox.Sandbox) !void {
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**", "shared/**"]
        \\
        \\[[platforms]]
        \\name    = "android"
        \\include = ["shared/**"]
        \\
        \\[[platforms]]
        \\name    = "windows"
        \\include = ["windows/**"]
        \\
    );
    try s.write("specs/clients.spec.md",
        \\# § 1 Clients
        \\```toml
        \\platforms        = ["ios", "android", "windows"]
        \\excluded_windows = "No sync on Windows"
        \\```
        \\## § 1.1 Store
        \\```toml
        \\status_android = "planned"
        \\```
        \\It MUST store.
        \\## § 1.2 Cache
        \\It MUST cache.
        \\## § 1.3 Sync
        \\```toml
        \\dependencies = ["specs/clients.spec.md § 1.1 Store", "specs/clients.spec.md § 1.2 Cache"]
        \\```
        \\It MUST sync.
        \\
    );
    try s.write("shared/SyncTest.kt",
        \\// specrail: verifies specs/clients.spec.md § 1.3 Sync
        \\// specrail: verifies specs/clients.spec.md § 1.1 Store
        \\
    );
}

// specrail: verifies specs/cli/context.spec.md § 2.6 Dependencies
test "context gives a dependency with a scope as done, or as its cells that are not done" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try clientsProject(&s);
    // Store is planned on android and done on ios; every cell of Cache is done.
    const sync = try s.runAtRoot(&.{ "context", "specs/clients.spec.md § 1.3" });
    try testing.expectEqual(@as(u8, 0), sync.code);
    try sandbox.expectContains(sync.stdout,
        \\It MUST sync.
        \\
        \\Dependencies:
        \\- specs/clients.spec.md § 1.1 Store (planned on android)
        \\- specs/clients.spec.md § 1.2 Cache (done)
        \\
        \\Platforms:
        \\
    );
    // Neither dependency's text is printed.
    try testing.expect(std.mem.find(u8, sync.stdout, "It MUST store.") == null);
    try testing.expect(std.mem.find(u8, sync.stdout, "It MUST cache.") == null);
}

// specrail: verifies specs/cli/context.spec.md § 2.9 Cells
test "context gives a section's cells, its exclusions, and the platforms each test covers" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try clientsProject(&s);
    // Windows is excluded on § 1, above both sections; shared/** is in ios and android.
    const sync = try s.runAtRoot(&.{ "context", "specs/clients.spec.md § 1.3" });
    try testing.expectEqual(@as(u8, 0), sync.code);
    try sandbox.expectContains(sync.stdout,
        \\Platforms:
        \\- ios: done
        \\- android: done
        \\- windows: excluded: No sync on Windows
        \\
        \\Verified by:
        \\- shared/SyncTest.kt:1 (ios, android), which also verifies:
        \\  - specs/clients.spec.md § 1.1 Store
        \\
    );
    const store = try s.runAtRoot(&.{ "context", "specs/clients.spec.md § 1.1" });
    try testing.expectEqual(@as(u8, 0), store.code);
    try sandbox.expectContains(store.stdout,
        \\Platforms:
        \\- ios: done
        \\- android: planned
        \\- windows: excluded: No sync on Windows
        \\
        \\Verified by:
        \\- shared/SyncTest.kt:1 (ios, android), which also verifies:
        \\  - specs/clients.spec.md § 1.3 Sync
        \\
    );
}

// specrail: verifies specs/cli/context.spec.md § 2.1 Ancestor files
test "context first prints the context of each ancestor file, outermost first" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    // The root file, then specs/auth.spec.md, the parent file of specs/auth/,
    // are the ancestor files of specs/auth/login.spec.md.
    const o = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.1" });
    try testing.expectEqual(@as(u8, 0), o.code);
    const first =
        \\<!-- specs/root.spec.md:1 -->
        \\Root context.
        \\
        \\<!-- specs/auth.spec.md:1 -->
        \\Auth context.
        \\
        \\<!-- specs/auth/login.spec.md:1 -->
        \\
    ;
    try testing.expectEqualStrings(first, o.stdout[0..@min(first.len, o.stdout.len)]);
}

// specrail: verifies specs/cli/context.spec.md § 2.2 File context
test "context prints the spec file's own context after its ancestor files' and before sections" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    // The context of specs/auth/login.spec.md is `Login context.`, and that of
    // its parent file, the last ancestor file, is `Auth context.`.
    const o = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.1" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(o.stdout,
        \\Auth context.
        \\
        \\<!-- specs/auth/login.spec.md:1 -->
        \\Login context.
        \\
        \\<!-- specs/auth/login.spec.md:5 -->
        \\# § 1 Login
        \\
    );
}

// specrail: verifies specs/cli/context.spec.md § 2.3 Ancestors
test "context then prints each ancestor section from the top down, without its other children" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    // § 1.1.1 Google is below § 1.1 Providers, which is below § 1 Login, whose
    // other child is § 1.2 Password.
    const o = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.1.1" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(o.stdout,
        \\Login context.
        \\
        \\<!-- specs/auth/login.spec.md:5 -->
        \\# § 1 Login
        \\```toml
        \\dependencies = ["specs/auth.spec.md § 1 Auth wide"]
        \\```
        \\
        \\Login parent prose.
        \\
        \\<!-- specs/auth/login.spec.md:12 -->
        \\## § 1.1 Providers
        \\```toml
        \\x-owner = "identity team"
        \\```
        \\
        \\Providers prose.
        \\
        \\<!-- specs/auth/login.spec.md:19 -->
        \\### § 1.1.1 Google
        \\
    );
    try testing.expect(std.mem.find(u8, o.stdout, "§ 1.2") == null);
    try testing.expect(std.mem.find(u8, o.stdout, "It MUST accept a password.") == null);
}

// specrail: verifies specs/cli/context.spec.md § 2.4 The section and its subtree
test "context then prints the section's heading, metadata and prose, and its whole subtree" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    // § 1.1 Providers has a metadata block and one child, § 1.1.1 Google.
    const providers = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.1" });
    try testing.expectEqual(@as(u8, 0), providers.code);
    try sandbox.expectContains(providers.stdout,
        \\Login parent prose.
        \\
        \\<!-- specs/auth/login.spec.md:12 -->
        \\## § 1.1 Providers
        \\```toml
        \\x-owner = "identity team"
        \\```
        \\
        \\Providers prose.
        \\
        \\### § 1.1.1 Google
        \\
        \\It MUST accept Google.
        \\
        \\Dependencies:
        \\
    );
    // The subtree of § 1 Login goes down to its grandchild and on to its last child.
    const login = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1" });
    try testing.expectEqual(@as(u8, 0), login.code);
    try sandbox.expectContains(login.stdout,
        \\<!-- specs/auth/login.spec.md:5 -->
        \\# § 1 Login
        \\```toml
        \\dependencies = ["specs/auth.spec.md § 1 Auth wide"]
        \\```
        \\
        \\Login parent prose.
        \\
        \\## § 1.1 Providers
        \\```toml
        \\x-owner = "identity team"
        \\```
        \\
        \\Providers prose.
        \\
        \\### § 1.1.1 Google
        \\
        \\It MUST accept Google.
        \\
        \\## § 1.2 Password
        \\
        \\It MUST accept a password.
        \\
        \\Dependencies:
        \\
    );
}

// specrail: verifies specs/cli/context.spec.md § 2.5 Source markers
test "context precedes each piece it prints with the file and the line the piece starts on" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const o = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\<!-- specs/root.spec.md:1 -->
        \\Root context.
        \\
        \\<!-- specs/auth.spec.md:1 -->
        \\Auth context.
        \\
        \\<!-- specs/auth/login.spec.md:1 -->
        \\Login context.
        \\
        \\<!-- specs/auth/login.spec.md:5 -->
        \\# § 1 Login
        \\```toml
        \\dependencies = ["specs/auth.spec.md § 1 Auth wide"]
        \\```
        \\
        \\Login parent prose.
        \\
        \\<!-- specs/auth/login.spec.md:23 -->
        \\## § 1.2 Password
        \\
        \\It MUST accept a password.
        \\
        \\Dependencies:
        \\- specs/auth.spec.md § 1 Auth wide (done)
        \\
        \\Verified by:
        \\- src/a_test.zig:1
        \\
    , o.stdout);
    // Each marker names the file, and the line of it that the next line printed is.
    var markers: usize = 0;
    var lines = std.mem.splitScalar(u8, o.stdout, '\n');
    while (lines.next()) |line| {
        const inner = std.mem.cutPrefix(u8, line, "<!-- ") orelse continue;
        const path, const number = std.mem.cutScalarLast(u8, inner[0 .. inner.len - 4], ':').?;
        var file = std.mem.splitScalar(u8, try s.read(path), '\n');
        for (1..try std.fmt.parseInt(usize, number, 10)) |_| _ = file.next();
        try testing.expectEqualStrings(file.next().?, lines.peek().?);
        markers += 1;
    }
    try testing.expectEqual(@as(usize, 5), markers);
}

// specrail: verifies specs/cli/context.spec.md § 2.6 Dependencies
test "context lists the dependencies of the section and its ancestors with their status" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/billing.spec.md",
        \\# § 1 Billing
        \\```toml
        \\dependencies = ["specs/ledger.spec.md § 1.1 Entries"]
        \\```
        \\## § 1.1 Invoices
        \\```toml
        \\dependencies = ["specs/mail.spec.md § 1 Mail"]
        \\```
        \\It MUST send invoices.
        \\
    );
    // Entries has no status of its own, so its effective status is its parent's.
    try s.write("specs/ledger.spec.md",
        \\# § 1 Ledger
        \\```toml
        \\status = "planned"
        \\```
        \\## § 1.1 Entries
        \\Each entry MUST balance.
        \\
    );
    try s.write("specs/mail.spec.md", "# § 1 Mail\n\nIt MUST send mail.\n");
    const o = try s.runAtRoot(&.{ "context", "specs/billing.spec.md § 1.1" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(o.stdout,
        \\It MUST send invoices.
        \\
        \\Dependencies:
        \\- specs/mail.spec.md § 1 Mail (done)
        \\- specs/ledger.spec.md § 1.1 Entries (planned)
        \\
    );
    // The dependencies' text is not printed.
    try testing.expect(std.mem.find(u8, o.stdout, "Each entry MUST balance.") == null);
    try testing.expect(std.mem.find(u8, o.stdout, "It MUST send mail.") == null);
}

// specrail: verifies specs/cli/context.spec.md § 2.7 Verifying tests
test "context ends with the first line of each reference group that verifies the section, once" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    // src/a_test.zig verifies § 1.2 Password at line 1 and § 1.1.1 Google at line 3.
    try s.write("src/b_test.zig",
        \\// specrail: verifies specs/auth/login.spec.md § 1.1.1 Google
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\test "google and password" {}
        \\
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\test "password twice" {}
        \\
    );
    // A citation is not a test that verifies the section.
    try s.write("src/c.zig", "// specrail: see specs/auth/login.spec.md § 1.2 Password\n");
    const leaf = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), leaf.code);
    const leaf_tests = std.mem.find(u8, leaf.stdout, "Verified by:\n") orelse leaf.stdout.len;
    try testing.expectEqualStrings(
        \\Verified by:
        \\- src/a_test.zig:1
        \\- src/b_test.zig:1, which also verifies:
        \\  - specs/auth/login.spec.md § 1.1.1 Google
        \\- src/b_test.zig:5
        \\
    , leaf.stdout[leaf_tests..]);
    // For a parent, the groups that verify the leaves below it, each once.
    const parent = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1" });
    try testing.expectEqual(@as(u8, 0), parent.code);
    const parent_tests = std.mem.find(u8, parent.stdout, "Verified by:\n") orelse parent.stdout.len;
    try testing.expectEqualStrings(
        \\Verified by:
        \\- src/a_test.zig:1
        \\- src/a_test.zig:3
        \\- src/b_test.zig:1
        \\- src/b_test.zig:5
        \\
    , parent.stdout[parent_tests..]);
}

// specrail: verifies specs/cli/context.spec.md § 1.1 Section address
test "context joins its arguments into a section in reference form, with or without its title" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const whole = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), whole.code);
    try sandbox.expectContains(whole.stdout, "## § 1.2 Password\n\nIt MUST accept a password.\n");
    const path = "specs/auth/login.spec.md";
    const words = try s.runAtRoot(&.{ "context", path, "§", "1.2", "Password" });
    try testing.expectEqual(@as(u8, 0), words.code);
    try testing.expectEqualStrings(whole.stdout, words.stdout);
    const untitled = try s.runAtRoot(&.{ "context", path, "§", "1.2" });
    try testing.expectEqual(@as(u8, 0), untitled.code);
    try testing.expectEqualStrings(whole.stdout, untitled.stdout);
    const one = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2" });
    try testing.expectEqual(@as(u8, 0), one.code);
    try testing.expectEqualStrings(whole.stdout, one.stdout);
    // A title of two words, given as two arguments, is joined with one space.
    const wide = try s.runAtRoot(&.{ "context", "specs/auth.spec.md", "§", "1", "Auth", "wide" });
    try testing.expectEqual(@as(u8, 0), wide.code);
    try sandbox.expectContains(wide.stdout, "# § 1 Auth wide\n\nEvery endpoint MUST be rate");
}

// specrail: verifies specs/format/spec-files.spec.md § 6.1 Alternate section sign
test "context takes % in place of § in a section address" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const sign = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), sign.code);
    const percent = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md % 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), percent.code);
    try testing.expectEqualStrings(sign.stdout, percent.stdout);
    const split = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md", "%", "1.2" });
    try testing.expectEqual(@as(u8, 0), split.code);
    try testing.expectEqualStrings(sign.stdout, split.stdout);
}

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "on Windows, context takes a path written with backslashes" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const slashed = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), slashed.code);
    const section = [_][]const u8{ "context", "specs\\auth\\login.spec.md § 1.2 Password" };
    const windows = try s.runIn("", &section, .{ .backslash_paths = true });
    try testing.expectEqual(@as(u8, 0), windows.code);
    try testing.expectEqualStrings(slashed.stdout, windows.stdout);
    const file = [_][]const u8{ "context", "specs\\auth\\login.spec.md" };
    const outline = try s.runIn("", &file, .{ .backslash_paths = true });
    try testing.expectEqual(@as(u8, 0), outline.code);
    // Elsewhere, a `\` is part of a file's name.
    const posix = try s.runIn("", &file, .{ .backslash_paths = false });
    try testing.expectEqual(@as(u8, 1), posix.code);
    try sandbox.expectContains(posix.stderr, "there is no spec file specs\\auth\\login.spec.md");
}

// specrail: verifies specs/cli.spec.md § 1.4 Sections pasted from a line
test "context takes a section pasted with its word" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const bare = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), bare.code);
    try sandbox.expectContains(bare.stdout, "## § 1.2 Password\n");
    for ([_][]const u8{ "verifies ", "see ", "verifies \t ", "see\t" }) |word| {
        const address = try std.mem.concat(testing.allocator, u8, &.{
            word,
            "specs/auth/login.spec.md § 1.2 Password",
        });
        defer testing.allocator.free(address);
        const pasted = try s.runAtRoot(&.{ "context", address });
        try testing.expectEqual(@as(u8, 0), pasted.code);
        try testing.expectEqualStrings(bare.stdout, pasted.stdout);
    }
    const file = try s.runAtRoot(&.{ "context", "see", "specs/auth/login.spec.md" });
    try testing.expectEqual(@as(u8, 0), file.code);
    try sandbox.expectContains(file.stdout, "## § 1.2 Password");
}

// specrail: verifies specs/cli/context.spec.md § 2.8 Shared tests
test "context follows a test with the leaves outside the section that the test also verifies" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    // src/a_test.zig verifies § 1.2 Password at line 1 and § 1.1.1 Google at line 3.
    try s.write("src/b_test.zig",
        \\// specrail: verifies specs/auth/login.spec.md § 1.1.1 Google
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\// specrail: verifies specs/auth.spec.md § 1 Auth wide
        \\test "google, password and rate limits" {}
        \\
    );
    const leaf = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), leaf.code);
    try sandbox.expectContains(leaf.stdout,
        \\Verified by:
        \\- src/a_test.zig:1
        \\- src/b_test.zig:1, which also verifies:
        \\  - specs/auth/login.spec.md § 1.1.1 Google
        \\  - specs/auth.spec.md § 1 Auth wide
        \\
    );
    // The leaves of the section itself are not repeated under a test.
    const parent = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1" });
    try testing.expectEqual(@as(u8, 0), parent.code);
    try sandbox.expectContains(parent.stdout,
        \\Verified by:
        \\- src/a_test.zig:1
        \\- src/a_test.zig:3
        \\- src/b_test.zig:1, which also verifies:
        \\  - specs/auth.spec.md § 1 Auth wide
        \\
    );
}

// specrail: verifies specs/cli/context.spec.md § 1.2 Title check
test "context refuses an address whose title has changed" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const o = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Passphrase" });
    try testing.expectEqual(@as(u8, 1), o.code);
    try testing.expectEqualStrings("", o.stdout);
    try sandbox.expectContains(o.stderr, "stale address");
    try sandbox.expectContains(o.stderr, "now § 1.2 Password");
}

// specrail: verifies specs/cli/context.spec.md § 1.3 Unknown section
test "context names an address that matches nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const no_file = try s.runAtRoot(&.{ "context", "specs/nope.spec.md § 1" });
    try testing.expectEqual(@as(u8, 1), no_file.code);
    try testing.expectEqualStrings("", no_file.stdout);
    try sandbox.expectContains(no_file.stderr, "there is no spec file specs/nope.spec.md");
    const no_section = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 9" });
    try testing.expectEqual(@as(u8, 1), no_section.code);
    try testing.expectEqualStrings("", no_section.stdout);
    try sandbox.expectContains(no_section.stderr, "specs/auth/login.spec.md has no § 9");
}

// specrail: verifies specs/format/spec-files.spec.md § 3.7 Title comparison
test "context matches a title byte for byte, after trimming the whitespace around it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const path = "specs/auth/login.spec.md";
    const exact = try s.runAtRoot(&.{ "context", path ++ " § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), exact.code);
    const trimmed = try s.runAtRoot(&.{ "context", path, "§", "1.2", " \tPassword  " });
    try testing.expectEqual(@as(u8, 0), trimmed.code);
    try testing.expectEqualStrings(exact.stdout, trimmed.stdout);
    const lower = try s.runAtRoot(&.{ "context", path ++ " § 1.2 password" });
    try testing.expectEqual(@as(u8, 1), lower.code);
    try testing.expectEqualStrings("", lower.stdout);
    try sandbox.expectContains(lower.stderr, "stale address specs/auth/login.spec.md § 1.2 " ++
        "password: the section is now § 1.2 Password");
}

// specrail: verifies specs/cli/context.spec.md § 1.4 Whole file
test "context on a spec file prints its context and an outline" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const o = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\<!-- specs/root.spec.md:1 -->
        \\Root context.
        \\
        \\<!-- specs/auth.spec.md:1 -->
        \\Auth context.
        \\
        \\<!-- specs/auth/login.spec.md:1 -->
        \\Login context.
        \\
        \\<!-- specs/auth/login.spec.md:5 -->
        \\# § 1 Login
        \\## § 1.1 Providers
        \\### § 1.1.1 Google
        \\## § 1.2 Password
        \\
    , o.stdout);
}

// specrail: verifies specs/format/links.spec.md § 7.2 Context
test "context prints each section link and file link without its target" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    const o = try s.runAtRoot(&.{ "context", "specs/a.spec.md § 1" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(o.stdout, "Context, see [specs/b.spec.md].");
    try sandbox.expectContains(o.stdout, "as [§ 2 Two] and [specs/b.spec.md § 2 Bee] say.");
    try testing.expect(std.mem.find(u8, o.stdout, "](") == null);
}
