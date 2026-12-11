//! `specrail context`: prints what an agent should read before working on a
//! section, from the most general context down to the section itself.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const check = @import("check.zig");
const cli = @import("cli.zig");
const files = @import("files.zig");
const platforms = @import("platforms.zig");
const project = @import("project.zig");
const refs = @import("refs.zig");
const spec = @import("spec.zig");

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
        for (file.lines[start..end]) |line| {
            try pr.out.writeAll(line);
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

const sandbox = @import("sandbox.zig");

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

// specrail: verifies specs/cli/context.spec.md § 2.6 Dependencies
// specrail: verifies specs/cli/context.spec.md § 2.9 Cells
test "context gives a section's cells, its exclusions, and the platforms each test covers" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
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
        \\## § 1.2 Sync
        \\```toml
        \\dependencies = ["specs/clients.spec.md § 1.1 Store"]
        \\```
        \\It MUST sync.
        \\
    );
    try s.write("shared/SyncTest.kt",
        \\// specrail: verifies specs/clients.spec.md § 1.2 Sync
        \\// specrail: verifies specs/clients.spec.md § 1.1 Store
        \\
    );
    const sync = try s.runAtRoot(&.{ "context", "specs/clients.spec.md § 1.2" });
    try testing.expectEqual(@as(u8, 0), sync.code);
    try sandbox.expectContains(sync.stdout,
        \\Dependencies:
        \\- specs/clients.spec.md § 1.1 Store (planned on android)
        \\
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
    try sandbox.expectContains(store.stdout,
        \\Platforms:
        \\- ios: done
        \\- android: planned
        \\- windows: excluded: No sync on Windows
        \\
    );
}

// specrail: verifies specs/cli/context.spec.md § 2.1 Ancestor files
// specrail: verifies specs/cli/context.spec.md § 2.2 File context
// specrail: verifies specs/cli/context.spec.md § 2.3 Ancestors
// specrail: verifies specs/cli/context.spec.md § 2.4 The section and its subtree
// specrail: verifies specs/cli/context.spec.md § 2.5 Source markers
// specrail: verifies specs/cli/context.spec.md § 2.6 Dependencies
// specrail: verifies specs/cli/context.spec.md § 2.7 Verifying tests
test "context prints from the most general context down to the section" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const o = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md", "§", "1.1" });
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
        \\- specs/auth.spec.md § 1 Auth wide (done)
        \\
        \\Verified by:
        \\- src/a_test.zig:3
        \\
    , o.stdout);
}

// specrail: verifies specs/cli/context.spec.md § 1.1 Section address
// specrail: verifies specs/format/spec-files.spec.md § 6.1 Alternate section sign
test "context takes a section in reference form, with or without its title" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    const whole = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), whole.code);
    try sandbox.expectContains(whole.stdout, "It MUST accept a password.");
    const split = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md", "%", "1.2" });
    try testing.expectEqualStrings(whole.stdout, split.stdout);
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
// specrail: verifies specs/cli/context.spec.md § 2.7 Verifying tests
test "context takes a section pasted with its word, and lists only the tests that verify it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    try s.write("src/b.zig", "// specrail: see specs/auth/login.spec.md § 1.2 Password\n");
    const bare = try s.runAtRoot(&.{ "context", "specs/auth/login.spec.md § 1.2 Password" });
    try testing.expectEqual(@as(u8, 0), bare.code);
    try sandbox.expectContains(bare.stdout, "Verified by:\n- src/a_test.zig:1\n");
    try testing.expect(std.mem.find(u8, bare.stdout, "src/b.zig") == null);
    for ([_][]const u8{ "verifies", "see" }) |word| {
        const address = try std.mem.concat(testing.allocator, u8, &.{
            word,
            " specs/auth/login.spec.md § 1.2 Password",
        });
        defer testing.allocator.free(address);
        const pasted = try s.runAtRoot(&.{ "context", address });
        try testing.expectEqualStrings(bare.stdout, pasted.stdout);
    }
    const file = try s.runAtRoot(&.{ "context", "see", "specs/auth/login.spec.md" });
    try testing.expectEqual(@as(u8, 0), file.code);
    try sandbox.expectContains(file.stdout, "## § 1.2 Password");
}

// specrail: verifies specs/cli/context.spec.md § 2.7 Verifying tests
// specrail: verifies specs/cli/context.spec.md § 2.8 Shared tests
test "context lists each test once, with the sections outside it that the test also verifies" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try contextProject(&s);
    try s.write("src/b_test.zig",
        \\// specrail: verifies specs/auth/login.spec.md § 1.1.1 Google
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\// specrail: verifies specs/auth.spec.md § 1 Auth wide
        \\test "google, password and rate limits" {}
        \\
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\test "password twice" {}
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
        \\- src/b_test.zig:6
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
        \\- src/b_test.zig:6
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
