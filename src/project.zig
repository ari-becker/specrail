//! Loading a project: root, configuration, and the contents of its files.

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const cli = @import("cli.zig");
const config = @import("config.zig");
const diag = @import("diag.zig");
const files = @import("files.zig");
const git = @import("git.zig");

/// The `specrail.toml` a commit holds in the project's directory.
pub const ConfigAt = union(enum) {
    /// The commit has none, so specrail does not manage its branches.
    absent,
    err: []const u8,
    ok: config.Config,
};

/// The `specrail.toml` that `commit` holds in `dir`, the project's
/// directory in the repository, or at its top when `dir` is empty.
pub fn configAt(
    ctx: *cli.Ctx,
    cwd: []const u8,
    commit: []const u8,
    dir: []const u8,
) Allocator.Error!ConfigAt {
    const object = if (dir.len == 0)
        try ctx.arena.print("{s}:{s}", .{ commit, config.file_name })
    else
        try ctx.arena.print("{s}:{s}/{s}", .{ commit, dir, config.file_name });
    const o = try git.run(ctx, cwd, &.{ "cat-file", "blob", object }, null);
    if (!o.success) return .absent;
    return switch (try config.parseText(ctx.arena, o.stdout)) {
        .ok => |cfg| .{ .ok = cfg },
        .err => |d| .{ .err = try diag.text(ctx.arena, d) },
    };
}

/// A project file and its contents.
pub const SourceFile = struct {
    /// Relative to the project root.
    path: []const u8,
    content: []const u8,
};

/// An opened project: its root, its configuration and its files.
pub const Project = struct {
    root: []const u8,
    config: config.Config,
    spec_files: []const SourceFile,
    /// Files scanned for references.
    source_files: []const SourceFile,
    /// The root of each nested project, whose files the project leaves out.
    nested: []const []const u8 = &.{},
};

/// Reads a project file; null when it no longer exists or is not a file.
fn readFile(arena: Allocator, io: Io, root: []const u8, path: []const u8) !?[]const u8 {
    const abs = try std.Io.Dir.path.join(arena, &.{ root, path });
    return Io.Dir.cwd().readFileAlloc(io, abs, arena, .unlimited) catch |e| switch (e) {
        error.FileNotFound, error.IsDir, error.NotDir => null,
        else => return e,
    };
}

/// The project root and its settings.
pub const Settings = struct {
    root: []const u8,
    config: config.Config,
};

/// Finds the project root and reads `specrail.toml`, without listing files.
/// When either fails, it prints the reason to stderr and returns null; the
/// command then exits with status 2.
pub fn openConfig(ctx: *cli.Ctx) cli.Error!?Settings {
    const arena = ctx.arena;
    const root = (try config.findProjectRoot(arena, ctx.io, ctx.cwd, ctx.root_ceiling)) orelse {
        try ctx.stderr.print(
            "specrail: no {s} in {s} or any parent directory; run 'specrail init' to create one\n",
            .{ config.file_name, ctx.cwd },
        );
        return null;
    };
    const toml_path = try std.Io.Dir.path.join(arena, &.{ root, config.file_name });
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, toml_path, arena, .unlimited) catch |e| {
        try ctx.stderr.print("specrail: cannot read {s}: {s}\n", .{ toml_path, @errorName(e) });
        return null;
    };
    const cfg = switch (try config.parse(arena, ctx.io, root, text)) {
        .ok => |c| c,
        .err => |d| {
            try diag.write(ctx.stderr, d, ctx.color_stderr);
            return null;
        },
    };
    return .{ .root = root, .config = cfg };
}

/// Opens the project around the working directory. On failure, prints the
/// reason to stderr and returns null; the command then exits with status 2.
pub fn open(ctx: *cli.Ctx) cli.Error!?Project {
    const arena = ctx.arena;
    const settings = (try openConfig(ctx)) orelse return null;
    const root = settings.root;
    const cfg = settings.config;
    const listed = switch (try files.list(arena, ctx.io, root, ctx.git_env)) {
        .ok => |l| l,
        .err => |msg| {
            try ctx.stderr.print("specrail: {s}\n", .{msg});
            return null;
        },
    };
    const parts = try files.partition(arena, listed.paths, cfg);
    var specs: std.ArrayList(SourceFile) = .empty;
    errdefer specs.deinit(arena);
    var sources: std.ArrayList(SourceFile) = .empty;
    errdefer sources.deinit(arena);
    for (parts.spec_paths) |p| {
        const content = readFile(arena, ctx.io, root, p) catch |e| {
            try ctx.stderr.print("specrail: cannot read {s}: {s}\n", .{ p, @errorName(e) });
            return null;
        } orelse continue;
        try specs.append(arena, .{ .path = p, .content = content });
    }
    for (parts.source_paths) |p| {
        const content = readFile(arena, ctx.io, root, p) catch |e| {
            try ctx.stderr.print("specrail: cannot read {s}: {s}\n", .{ p, @errorName(e) });
            return null;
        } orelse continue;
        if (files.isBinary(content)) continue;
        try sources.append(arena, .{ .path = p, .content = content });
    }
    return .{
        .root = root,
        .config = cfg,
        .spec_files = try specs.toOwnedSlice(arena),
        .source_files = try sources.toOwnedSlice(arena),
        .nested = listed.nested,
    };
}

/// The spec files a command was given.
pub const Selection = union(enum) {
    /// Every spec file: the command was given no paths.
    all,
    /// A path named no spec file; the usage error has been printed.
    refused,
    /// The spec files at or under the paths the command was given.
    some: []const []const u8,
};

/// Resolves command-line paths, relative to the working directory, to the spec
/// files at them or under them.
pub fn selectSpecs(
    ctx: *cli.Ctx,
    p: Project,
    paths: []const []const u8,
    command: []const u8,
) cli.Error!Selection {
    if (paths.len == 0) return .all;
    var selected: std.ArrayList([]const u8) = .empty;
    errdefer selected.deinit(ctx.arena);
    for (paths) |arg| {
        const rel = (try projectPath(ctx.arena, ctx.cwd, p.root, arg)) orelse {
            _ = try cli.usageError(ctx, command, "'{s}' is outside the project", .{arg});
            return .refused;
        };
        var matched = false;
        specs: for (p.spec_files) |f| {
            if (!std.mem.eql(u8, f.path, rel) and !files.isUnder(f.path, rel)) continue :specs;
            matched = true;
            for (selected.items) |already| {
                if (std.mem.eql(u8, already, f.path)) break;
            } else try selected.append(ctx.arena, f.path);
        }
        if (!matched) {
            const msg = "'{s}' is not a spec file or a directory of spec files";
            _ = try cli.usageError(ctx, command, msg, .{arg});
            return .refused;
        }
    }
    return .{ .some = try selected.toOwnedSlice(ctx.arena) };
}

/// Turns a command-line path, relative to the working directory, into a path
/// relative to the project root; null when it is outside the project.
pub fn projectPath(
    arena: Allocator,
    cwd: []const u8,
    root: []const u8,
    arg: []const u8,
) Allocator.Error!?[]const u8 {
    const style: std.Io.Dir.path.PathType = if (builtin.os.tag == .windows) .windows else .posix;
    return projectPathAs(style, arena, cwd, root, arg);
}

/// `projectPath` by the path rules of `style`. On Windows, either slash
/// separates, case does not matter, and a path can name another drive.
fn projectPathAs(
    comptime style: std.Io.Dir.path.PathType,
    arena: Allocator,
    cwd: []const u8,
    root: []const u8,
    arg: []const u8,
) Allocator.Error!?[]const u8 {
    const path = std.Io.Dir.path;
    const rel = switch (style) {
        .windows => try path.relativeAllocWindows(arena, cwd, null, root, arg),
        .posix => try path.relativeAllocPosix(arena, cwd, root, arg),
        .uefi => @compileError("specrail does not run on UEFI"),
    };
    if (style == .windows) {
        // A path on another drive or share stays absolute.
        if (path.parsePathWindows(u8, rel).kind != .relative) return null;
        std.mem.replaceScalar(u8, rel, '\\', '/');
    }
    const first = rel[0 .. std.mem.findScalar(u8, rel, '/') orelse rel.len];
    return if (std.mem.eql(u8, first, "..")) null else rel;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("testing/sandbox.zig");

test "command-line paths become project paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { cwd: []const u8, root: []const u8, arg: []const u8, want: ?[]const u8 };
    const cases = [_]Case{
        .{ .cwd = "/p", .root = "/p", .arg = "specs/a.spec.md", .want = "specs/a.spec.md" },
        .{ .cwd = "/p/src", .root = "/p", .arg = "../specs/a.spec.md", .want = "specs/a.spec.md" },
        .{ .cwd = "/p", .root = "/p", .arg = "./specs/./a.spec.md", .want = "specs/a.spec.md" },
        .{ .cwd = "/p/specs", .root = "/p", .arg = "..", .want = "" },
        .{ .cwd = "/p", .root = "/p", .arg = "../q", .want = null },
        .{ .cwd = "/p", .root = "/p", .arg = "/px/a", .want = null },
        .{ .cwd = "/p", .root = "/p", .arg = "..a", .want = "..a" },
        .{ .cwd = "/", .root = "/", .arg = "a", .want = "a" },
    };
    for (cases) |c| {
        try testing.expectEqualDeep(c.want, try projectPathAs(.posix, arena, c.cwd, c.root, c.arg));
    }
}

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "command-line paths on Windows become project paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { cwd: []const u8, arg: []const u8, want: ?[]const u8 };
    const cases = [_]Case{
        .{ .cwd = "C:\\p", .arg = "specs\\a.spec.md", .want = "specs/a.spec.md" },
        .{ .cwd = "C:\\p", .arg = "specs/a.spec.md", .want = "specs/a.spec.md" },
        .{ .cwd = "C:\\p", .arg = "specs\\", .want = "specs" },
        .{ .cwd = "C:\\p", .arg = ".", .want = "" },
        .{ .cwd = "C:\\p\\specs", .arg = "..", .want = "" },
        .{ .cwd = "C:\\p\\src", .arg = "..\\specs\\.\\a.spec.md", .want = "specs/a.spec.md" },
        .{ .cwd = "C:\\x", .arg = "C:\\p\\specs\\a.spec.md", .want = "specs/a.spec.md" },
        // Windows names a directory without regard to case, so the root does too.
        .{ .cwd = "C:\\x", .arg = "c:\\P\\specs\\a.spec.md", .want = "specs/a.spec.md" },
        // A rooted path is on the working directory's drive.
        .{ .cwd = "C:\\x", .arg = "\\p\\specs\\a.spec.md", .want = "specs/a.spec.md" },
        .{ .cwd = "C:\\p", .arg = "..\\q", .want = null },
        .{ .cwd = "C:\\p", .arg = "C:\\px\\a", .want = null },
        .{ .cwd = "C:\\p", .arg = "D:\\p\\specs\\a.spec.md", .want = null },
        .{ .cwd = "C:\\p", .arg = "\\\\server\\share\\p", .want = null },
    };
    for (cases) |c| {
        const got = try projectPathAs(.windows, arena, c.cwd, "C:\\p", c.arg);
        try testing.expectEqualDeep(c.want, got);
    }
}

// specrail: verifies specs/config.spec.md § 1.2 No project root
test "without specrail.toml, commands exit 2 and suggest init" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "specrail init");
}

// specrail: verifies specs/config.spec.md § 1.2 No project root
test "without specrail.toml, every command that needs a project exits 2, and no other does" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.commitAll("no project");
    const one = "specs/a.spec.md § 1 One";
    const two = "specs/a.spec.md § 2 Two";
    const refused = [_][]const []const u8{
        &.{"check"},
        &.{ "context", one },
        &.{"fmt"},
        &.{ "mv", one, two },
        &.{ "swap", one, two },
        &.{ "rm", one },
        &.{ "diff", "HEAD" },
        &.{"judge"},
        &.{ "claim", one, "--for", "2h", "--as", "agent-7" },
        &.{ "release", one, "--as", "agent-7" },
        &.{ "hook", "pre-push", "origin", "url" },
    };
    for (refused) |args| {
        const o = try s.runAtRoot(args);
        try testing.expectEqual(@as(u8, 2), o.code);
        try testing.expectEqualStrings("", o.stdout);
        try testing.expect(std.mem.startsWith(u8, o.stderr, "specrail: no specrail.toml in "));
        try sandbox.expectContains(o.stderr, "run 'specrail init' to create one\n");
    }
    // The exceptions. init comes last, since it creates a specrail.toml.
    const tip = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    const push = try arena.print("{s} {s} refs/heads/main\n", .{ tip, tip });
    var session: std.ArrayList(u8) = .empty;
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"capabilities\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    }) |m| try session.print(arena, "Content-Length: {d}\r\n\r\n{s}", .{ m.len, m });
    const Exempt = struct { args: []const []const u8, stdin: []const u8 = "" };
    const exempt = [_]Exempt{
        .{ .args = &.{"--help"} },
        .{ .args = &.{"skill"} },
        .{ .args = &.{"lsp"}, .stdin = session.items },
        .{ .args = &.{ "hook", "pre-receive" }, .stdin = push },
        .{ .args = &.{"init"} },
    };
    for (cli.commands) |c| {
        const named = for (refused) |args| {
            if (std.mem.eql(u8, args[0], c.name)) break true;
        } else for (exempt) |e| {
            if (std.mem.eql(u8, e.args[0], c.name)) break true;
        } else false;
        try testing.expect(named);
        try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{ c.name, "--help" })).code);
    }
    for (exempt) |e| {
        const o = try s.runIn("", e.args, .{ .stdin = e.stdin });
        try testing.expectEqualStrings("", o.stderr);
        try testing.expectEqual(@as(u8, 0), o.code);
    }
}

// specrail: verifies specs/config.spec.md § 2.7 Maximum claim duration
test "with a claim_max_hours that is not a positive integer, commands exit 2 and say why" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.passing();
    // A positive integer is a cap that commands accept.
    try s.write("specrail.toml", "spec_root = \"specs\"\nclaim_max_hours = 8\n");
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
    for ([_][]const u8{ "0", "-1", "\"8\"", "[8]" }) |value| {
        const text = "spec_root = \"specs\"\nclaim_max_hours = {s}\n";
        try s.write("specrail.toml", try arena.print(text, .{value}));
        for ([_][]const u8{ "check", "fmt" }) |command| {
            const o = try s.runAtRoot(&.{command});
            try testing.expectEqual(@as(u8, 2), o.code);
            const says = "'claim_max_hours' must be a positive integer";
            try sandbox.expectContains(o.stderr, says);
        }
    }
}

// specrail: verifies specs/config.spec.md § 2.8 Maximum references per test
test "with a max_verifies_per_test that is not a positive integer, commands exit 2 and say why" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.passing();
    // A positive integer is a cap that commands accept.
    try s.write("specrail.toml", "spec_root = \"specs\"\nmax_verifies_per_test = 1\n");
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
    for ([_][]const u8{ "0", "-1", "\"3\"", "[3]" }) |value| {
        const text = "spec_root = \"specs\"\nmax_verifies_per_test = {s}\n";
        try s.write("specrail.toml", try arena.print(text, .{value}));
        for ([_][]const u8{ "check", "fmt" }) |command| {
            const o = try s.runAtRoot(&.{command});
            try testing.expectEqual(@as(u8, 2), o.code);
            const says = "'max_verifies_per_test' must be a positive integer";
            try sandbox.expectContains(o.stderr, says);
        }
    }
}

// specrail: verifies specs/config.spec.md § 2.9.2 Platform names
test "with a platform name of other characters, or declared twice, commands exit 2 and say why" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    // Lowercase ASCII letters, digits and '-' make a name.
    const tv = "spec_root = \"specs\"\n[[platforms]]\nname = \"apple-tv2\"\ninclude = []\n";
    try s.write("specrail.toml", tv);
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
    const Case = struct { text: []const u8, says: []const u8 };
    const ios = "[[platforms]]\nname = \"ios\"\ninclude = []\n";
    const cases = [_]Case{
        .{
            .text = "spec_root = \"specs\"\n[[platforms]]\nname = \"mac_os\"\ninclude = []\n",
            .says = "'mac_os' is not a platform name; use lowercase letters, digits and '-'",
        },
        .{
            .text = "spec_root = \"specs\"\n[[platforms]]\nname = \"iOS\"\ninclude = []\n",
            .says = "'iOS' is not a platform name",
        },
        .{
            .text = "spec_root = \"specs\"\n[[platforms]]\nname = \"\"\ninclude = []\n",
            .says = "'' is not a platform name",
        },
        .{
            .text = "spec_root = \"specs\"\n" ++ ios ++ ios,
            .says = "'ios' is declared twice",
        },
    };
    for (cases) |c| {
        try s.write("specrail.toml", c.text);
        for ([_][]const u8{ "check", "fmt" }) |command| {
            const o = try s.runAtRoot(&.{command});
            try testing.expectEqual(@as(u8, 2), o.code);
            try sandbox.expectContains(o.stderr, c.says);
        }
    }
}

// specrail: verifies specs/config.spec.md § 1.1 Finding the project root
test "commands find the project root from a subdirectory" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    const o = try s.runIn("src", &.{ "check", "../specs/a.spec.md" }, .{});
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(o.stdout, "1/1 done leaves covered");
}

// specrail: verifies specs/config.spec.md § 3.1 Listed files
test "only files git lists are scanned" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n# § 2 Two\n\nIt MUST work.\n");
    try s.write(".gitignore", "ignored/\n");
    try s.write("tracked.zig", "// specrail: verifies specs/a.spec.md § 1 One\n");
    try s.git(&.{ "git", "add", "tracked.zig" });
    try s.write("ignored/t.zig", "// specrail: verifies specs/a.spec.md § 2 Two\n");
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stdout, "§ 2 Two is not covered");
    try sandbox.expectContains(o.stdout, "1/2 done leaves covered");
}

// specrail: verifies specs/config.spec.md § 3.1 Listed files
test "tracked files on disk and untracked files that are not ignored are scanned, and no other" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // The project root is app/, below the top of the repository.
    try s.write("app/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("app/specs/a.spec.md",
        \\# § 1 Tracked
        \\
        \\It MUST count.
        \\
        \\# § 2 Tracked and ignored
        \\
        \\It MUST count.
        \\
        \\# § 3 Untracked
        \\
        \\It MUST count.
        \\
        \\# § 4 Ignored
        \\
        \\It MUST NOT count.
        \\
        \\# § 5 Excluded in the repository
        \\
        \\It MUST NOT count.
        \\
        \\# § 6 Deleted
        \\
        \\It MUST NOT count.
        \\
        \\# § 7 Outside the project root
        \\
        \\It MUST NOT count.
        \\
    );
    const reference = "// specrail: verifies specs/a.spec.md § ";
    try s.write("app/tracked.zig", reference ++ "1 Tracked\n");
    try s.write("app/build/tracked.zig", reference ++ "2 Tracked and ignored\n");
    try s.write("app/deleted.zig", reference ++ "6 Deleted\n");
    try s.write("app/specs/deleted.spec.md", "# § 1 Deleted\n\nIt MUST NOT count.\n");
    try s.write("outside.zig", reference ++ "7 Outside the project root\n");
    try s.commitAll("tracked");
    try s.tmp.dir.deleteFile(testing.io, "app/deleted.zig");
    try s.tmp.dir.deleteFile(testing.io, "app/specs/deleted.spec.md");
    try s.write(".gitignore", "build/\n");
    try s.write(".git/info/exclude", "local.zig\n");
    try s.write("app/untracked.zig", reference ++ "3 Untracked\n");
    try s.write("app/build/ignored.zig", reference ++ "4 Ignored\n");
    try s.write("app/local.zig", reference ++ "5 Excluded in the repository\n");
    const o = try s.runIn("app", &.{"check"}, .{});
    try testing.expectEqual(@as(u8, 1), o.code);
    try testing.expectEqualStrings(
        "specs/a.spec.md:13:1: error: § 4 Ignored is not covered: no test references it " ++
            "[uncovered-leaf]\n" ++
            "specs/a.spec.md:17:1: error: § 5 Excluded in the repository is not covered: " ++
            "no test references it [uncovered-leaf]\n" ++
            "specs/a.spec.md:21:1: error: § 6 Deleted is not covered: no test references it " ++
            "[uncovered-leaf]\n" ++
            "specs/a.spec.md:25:1: error: § 7 Outside the project root is not covered: " ++
            "no test references it [uncovered-leaf]\n" ++
            "check: 4 errors, 0 warnings; 3/7 done leaves covered; 0 planned, 0 in progress, " ++
            "0 unverified\n",
        o.stdout,
    );
}

// specrail: verifies specs/config.spec.md § 3.2 Nested projects
test "check leaves out a nested project, which checks itself" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    try s.write("lib/pkg/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("lib/pkg/specs/inner.spec.md", "# § 1 Inner\n\nIt MUST work.\n");
    try s.write("lib/pkg/src/t.zig", "// specrail: verifies specs/inner.spec.md § 1 Inner\n");
    try s.write("specs/vendor/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/vendor/specs/v.spec.md", "# § 1 Uncovered\n\nIt MUST work.\n");
    const outer = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), outer.code);
    try testing.expectEqualStrings(
        "check: 0 errors, 0 warnings; 1/1 done leaves covered; 0 planned, 0 in progress, " ++
            "0 unverified\n",
        outer.stdout,
    );
    const inner = try s.runIn("lib/pkg", &.{"check"}, .{});
    try testing.expectEqual(@as(u8, 0), inner.code);
    try sandbox.expectContains(inner.stdout, "1/1 done leaves covered");
}

// specrail: verifies specs/config.spec.md § 3.2 Nested projects
test "a nested project's test does not cover the outer section it collides with" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("lib/pkg/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("lib/pkg/specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("lib/pkg/t.zig", "// specrail: verifies specs/a.spec.md § 1 One\n");
    const outer = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), outer.code);
    try sandbox.expectContains(outer.stdout, "specs/a.spec.md:1:1: error: § 1 One is not covered");
    const inner = try s.runIn("lib/pkg", &.{"check"}, .{});
    try testing.expectEqual(@as(u8, 0), inner.code);
}

// specrail: verifies specs/config.spec.md § 3.3 Without git
test "outside a git work tree, commands exit 2 with git's reason" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("GIT_DIR", "/nonexistent/specrail-test");
    const o = try s.runIn("", &.{"check"}, .{ .git_env = &env });
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "not a git repository");
}

// specrail: verifies specs/config.spec.md § 2.3 Include patterns
test "with include, one markdown file of docs counts as proof and the others do not" {
    // The pilot's case: docs/manual-qa.md records manual tests, and the rest
    // of docs/ only mentions sections.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\include   = ["src/**", "docs/manual-qa.md"]
        \\
    );
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST work.\n");
    try s.write("src/a_test.zig", "// specrail: verifies specs/a.spec.md § 1 One\n");
    try s.write("docs/manual-qa.md", "<!-- specrail: verifies specs/a.spec.md § 2 Two -->\n");
    try s.write("docs/other.md", "<!-- specrail: verifies specs/nope.spec.md § 9 Gone -->\n");
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(o.stdout, "2/2 done leaves covered");
    try s.write("specrail.toml", "spec_root = \"specs\"\ninclude = [\"src/**\"]\n");
    const narrower = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), narrower.code);
    try sandbox.expectContains(narrower.stdout, "§ 2 Two is not covered");
}

// specrail: verifies specs/format/references.spec.md § 2.1 Scanned files
test "check scans each listed file but those in the spec root, left out by patterns, or binary" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\include   = ["*.zig", "*.txt", "*.bin", "docs/**", "specs/**"]
        \\exclude   = ["docs/**"]
        \\
    );
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST work.\n\n" ++
        "# § 3 Three\n\nIt MUST work.\n");
    // Scanned: files outside the spec root that the patterns leave, of any
    // kind.
    try s.write("t.zig", "// specrail: verifies specs/a.spec.md § 1 One\n");
    try s.write("notes.txt", "specrail: verifies specs/a.spec.md § 2 Two\n");
    // Not scanned, so none of them covers § 3 Three: a file under the spec
    // root, which include names, one that exclude leaves out, one that
    // include leaves out, and a binary file.
    const three = "// specrail: verifies specs/a.spec.md § 3 Three\n";
    try s.write("specs/helpers/three_test.zig", three);
    try s.write("docs/three.md", three);
    try s.write("lib/three_test.zig", three);
    try s.write("three.bin", "\x00" ++ three);
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), o.code);
    const uncovered = "specs/a.spec.md:9:1: error: § 3 Three is not covered: no test references it";
    try sandbox.expectContains(o.stdout, uncovered);
    try sandbox.expectContains(o.stdout, "check: 1 error, 0 warnings; 2/3 done leaves covered;");
}

// specrail: verifies specs/format/references.spec.md § 2.2 Binary files
test "a file with a NUL byte in its first 8000 bytes is binary, and its references do not count" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST work.\n");
    const one = "// specrail: verifies specs/a.spec.md § 1 One\n";
    const two = "// specrail: verifies specs/a.spec.md § 2 Two\n";
    // The NUL is the 8000th byte: the file is binary, and is not scanned.
    const at_8000 = one ++ @as([8000 - one.len - 1]u8, @splat('a')) ++ "\x00";
    try s.write("at_8000.dat", at_8000);
    // The NUL is the 8001st byte: the file is text, and is scanned.
    const after_8000 = two ++ @as([8000 - two.len]u8, @splat('a')) ++ "\x00";
    try s.write("after_8000.dat", after_8000);
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), o.code);
    const uncovered = "specs/a.spec.md:1:1: error: § 1 One is not covered: no test references it";
    try sandbox.expectContains(o.stdout, uncovered);
    try sandbox.expectContains(o.stdout, "check: 1 error, 0 warnings; 1/2 done leaves covered;");
}
