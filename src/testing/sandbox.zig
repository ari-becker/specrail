//! Test helpers: a throwaway git repository holding a specrail project, and a
//! way to run specrail in it in-process, as the command line would.

const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;

const ask = @import("../judge/ask.zig");
const cli = @import("../cli.zig");
const diag = @import("../diag.zig");

const Dir = std.Io.Dir;
const Environ = std.process.Environ;
/// What running git in a sandbox can fail with.
pub const GitError = std.process.RunError || error{GitFailed};
/// What writing a file in a sandbox can fail with.
pub const WriteError = Dir.CreateDirPathError || Dir.WriteFileError;

/// A throwaway git repository with a specrail project in it.
pub const Sandbox = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    /// The environment git runs with: no global or system configuration, so
    /// that tests never use the developer's settings, such as commit signing.
    env: std.process.Environ.Map,

    /// A fresh sandbox: an empty git repository in a temporary directory, with
    /// a committer identity of its own.
    pub fn init() (Dir.RealPathFileAllocError || Environ.CreateMapError || GitError)!Sandbox {
        var s: Sandbox = .{
            .tmp = testing.tmpDir(.{}),
            .arena_state = .init(testing.allocator),
            .root = undefined,
            .env = undefined,
        };
        const arena = s.arena_state.allocator();
        s.root = try s.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        s.env = .init(arena);
        const outside = try testing.environ.createMap(arena);
        try s.env.put("PATH", outside.get("PATH") orelse "/usr/bin:/bin");
        // Programs on Windows expect these, and git takes no settings from them.
        if (builtin.os.tag == .windows) for ([_][]const u8{ "SystemRoot", "TEMP", "TMP" }) |key| {
            if (outside.get(key)) |value| try s.env.put(key, value);
        };
        try s.env.put("HOME", "/nonexistent/specrail-sandbox");
        try s.env.put("GIT_CONFIG_NOSYSTEM", "1");
        try s.env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try s.git(&.{ "git", "init", "-q", "-b", "main" });
        try s.git(&.{ "git", "config", "user.name", "Sandbox" });
        try s.git(&.{ "git", "config", "user.email", "sandbox@example.invalid" });
        return s;
    }

    /// Removes the sandbox and everything in it.
    pub fn deinit(s: *Sandbox) void {
        s.tmp.cleanup();
        s.arena_state.deinit();
    }

    /// Runs a git command in the sandbox, failing on a non-zero exit.
    pub fn git(s: *Sandbox, argv: []const []const u8) GitError!void {
        _ = try s.gitOutput(argv);
    }

    /// Runs a git command in the sandbox and returns what it printed, without
    /// surrounding whitespace, failing on a non-zero exit.
    pub fn gitOutput(s: *Sandbox, argv: []const []const u8) GitError![]const u8 {
        return std.mem.trim(u8, try s.gitRaw(argv), " \t\r\n");
    }

    /// Runs a git command in the sandbox and returns what it printed, byte for
    /// byte, failing on a non-zero exit.
    pub fn gitRaw(s: *Sandbox, argv: []const []const u8) GitError![]const u8 {
        const r = try std.process.run(
            s.arena_state.allocator(),
            testing.io,
            .{ .argv = argv, .cwd = .{ .path = s.root }, .environ_map = &s.env },
        );
        if (!r.term.success()) {
            std.debug.print("{s} failed: {s}\n", .{ argv[1], r.stderr });
            return error.GitFailed;
        }
        return r.stdout;
    }

    /// Commits everything in the sandbox.
    pub fn commitAll(s: *Sandbox, message: []const u8) GitError!void {
        try s.git(&.{ "git", "add", "-A" });
        try s.git(&.{ "git", "commit", "-q", "-m", message });
    }

    /// Writes a file, creating the directories it needs.
    pub fn write(s: *Sandbox, path: []const u8, data: []const u8) WriteError!void {
        if (std.Io.Dir.path.dirname(path)) |dir| try s.tmp.dir.createDirPath(testing.io, dir);
        try s.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    /// Creates a symbolic link at `path` that points to `target`, creating the
    /// directories it needs.
    pub fn symlink(
        s: *Sandbox,
        target: []const u8,
        path: []const u8,
    ) (WriteError || Dir.SymLinkError)!void {
        if (std.Io.Dir.path.dirname(path)) |dir| try s.tmp.dir.createDirPath(testing.io, dir);
        // Windows links to a directory differently from how it links to a file.
        const st = s.tmp.dir.statFile(testing.io, target, .{}) catch null;
        const is_directory = if (st) |found| found.kind == .directory else false;
        try s.tmp.dir.symLink(testing.io, target, path, .{ .is_directory = is_directory });
    }

    /// Lets a script be run, as a git hook or as a program git calls. Windows
    /// has no executable bit: git there runs any file that starts with `#!`.
    pub fn makeExecutable(s: *Sandbox, path: []const u8) Dir.SetFilePermissionsError!void {
        if (builtin.os.tag == .windows) return;
        try s.tmp.dir.setFilePermissions(testing.io, path, .fromMode(0o755), .{});
    }

    /// Reads a file.
    pub fn read(s: *Sandbox, path: []const u8) Dir.ReadFileAllocError![]const u8 {
        return s.tmp.dir.readFileAlloc(testing.io, path, s.arena_state.allocator(), .unlimited);
    }

    /// Whether a file or directory exists.
    pub fn exists(s: *Sandbox, path: []const u8) bool {
        return if (s.tmp.dir.access(testing.io, path, .{})) |_| true else |_| false;
    }

    /// What one run of specrail printed, and its exit status.
    pub const Output = struct {
        code: u8,
        stdout: []const u8,
        stderr: []const u8,
    };

    /// Runs specrail in a subdirectory of the sandbox, as the command line would.
    pub fn runIn(s: *Sandbox, sub: []const u8, args: []const []const u8, options: struct {
        /// Whether stdout is a terminal.
        tty: bool = false,
        /// Whether stderr is one.
        stderr_tty: bool = false,
        no_color: ?[]const u8 = null,
        /// Replaces the sandbox's own git environment.
        git_env: ?*const std.process.Environ.Map = null,
        stdin: []const u8 = "",
        assignee: ?[]const u8 = null,
        /// The environment that judge reads its API key from.
        environ: ?*const std.process.Environ.Map = null,
        /// Where judge sends its requests, in place of the network.
        transport: ?ask.Transport = null,
        /// Seconds since the epoch; by default 2026-11-17T00:00:00Z.
        now: i64 = 20774 * 86400,
        /// Whether `\` separates directories in project paths, as on
        /// Windows; null keeps the platform's own rule.
        backslash_paths: ?bool = null,
    }) std.mem.Allocator.Error!Output {
        const arena = s.arena_state.allocator();
        var out: std.Io.Writer.Allocating = .init(arena);
        var err: std.Io.Writer.Allocating = .init(arena);
        var in: std.Io.Reader = .fixed(options.stdin);
        var ctx: cli.Ctx = .{
            .arena = arena,
            .io = testing.io,
            .stdout = &out.writer,
            .stderr = &err.writer,
            .stdout_is_tty = options.tty,
            .stderr_is_tty = options.stderr_tty,
            .no_color = options.no_color,
            .cwd = try std.Io.Dir.path.join(arena, &.{ s.root, sub }),
            .now = options.now,
            .git_env = options.git_env orelse &s.env,
            .root_ceiling = s.root,
            .stdin = &in,
            .assignee = options.assignee,
            .environ = options.environ,
            .transport = options.transport,
            .gpa = testing.allocator,
        };
        if (options.backslash_paths) |b| ctx.backslash_paths = b;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(arena);
        try argv.append(arena, "specrail");
        try argv.appendSlice(arena, args);
        const code = cli.run(&ctx, argv.items);
        return .{ .code = code, .stdout = out.written(), .stderr = err.written() };
    }

    /// Runs specrail at the sandbox's root.
    pub fn runAtRoot(s: *Sandbox, args: []const []const u8) std.mem.Allocator.Error!Output {
        return s.runIn("", args, .{});
    }

    /// A small project whose two spec files link to each other, by sections
    /// and by paths, that passes check.
    pub fn linking(s: *Sandbox) WriteError!void {
        try s.write("specrail.toml", "spec_root = \"specs\"\n");
        try s.write("specs/a.spec.md",
            \\Context, see [specs/b.spec.md](b.spec.md).
            \\
            \\---
            \\
            \\# § 1 One
            \\
            \\It MUST hold, as [§ 2 Two](#-2-two) and [specs/b.spec.md § 2 Bee](b.spec.md#-2-bee) say.
            \\
            \\# § 2 Two
            \\
            \\It MUST also hold, unlike [§ 1 One](#-1-one).
            \\
        );
        try s.write("specs/b.spec.md",
            \\# § 1 Wasp
            \\
            \\It MUST sting.
            \\
            \\# § 2 Bee
            \\
            \\It MUST buzz, after [specs/a.spec.md § 2 Two](a.spec.md#-2-two).
            \\
        );
        try s.write("src/t.zig",
            \\// specrail: verifies specs/a.spec.md § 1 One
            \\test {}
            \\// specrail: verifies specs/a.spec.md § 2 Two
            \\test {}
            \\// specrail: verifies specs/b.spec.md § 1 Wasp
            \\test {}
            \\// specrail: verifies specs/b.spec.md § 2 Bee
            \\test {}
            \\
        );
    }

    /// The project `linking` writes, with its links in reasons, whose
    /// sections it passes check with.
    pub fn reasoning(s: *Sandbox) WriteError!void {
        try s.linking();
        try s.write("specs/a.spec.md",
            \\# § 1 One
            \\```toml
            \\unjudged = "[§ 2 Two] and [specs/b.spec.md § 2 Bee] cover it, as [specs/b.spec.md] says"
            \\```
            \\
            \\It MUST hold.
            \\
            \\# § 2 Two
            \\```toml
            \\unjudged = "unlike [§ 1 One]"
            \\```
            \\
            \\It MUST also hold.
            \\
        );
        try s.write("specs/b.spec.md",
            \\# § 1 Wasp
            \\
            \\It MUST sting.
            \\
            \\# § 2 Bee
            \\```toml
            \\unjudged = 'after [specs/a.spec.md § 2 Two]'
            \\```
            \\
            \\It MUST buzz.
            \\
        );
    }

    /// A small project that passes check.
    pub fn passing(s: *Sandbox) WriteError!void {
        try s.write("specrail.toml", "spec_root = \"specs\"\n");
        try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
        try s.write("src/a_test.zig", "// specrail: verifies specs/a.spec.md § 1 One\n");
    }
};

/// Fails the test unless `haystack` contains `needle`.
pub fn expectContains(haystack: []const u8, needle: []const u8) error{TestUnexpectedResult}!void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("expected '{s}' in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

/// A problem a test makes, and how specrail reports it.
pub const Coded = struct {
    code: diag.Code,
    severity: diag.Severity = .err,
    /// Where the diagnostic line starts: a path and a line, such as
    /// `specs/a.spec.md:3`.
    where: []const u8,
};

/// Fails the test unless `output` holds a diagnostic line at `want.where`,
/// of its severity, that ends with its code in square brackets.
pub fn expectCoded(output: []const u8, want: Coded) error{TestUnexpectedResult}!void {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, want.where)) continue;
        // The column, then the severity between `: ` and `: `.
        const rest = line[want.where.len..];
        if (rest.len == 0 or rest[0] != ':') continue;
        const at = std.mem.find(u8, rest, want.severity.name()) orelse continue;
        const after = at + want.severity.name().len;
        const framed = at >= 2 and std.mem.eql(u8, rest[at - 2 .. at], ": ") and
            std.mem.startsWith(u8, rest[after..], ": ");
        if (!framed) continue;
        const name = want.code.name();
        const ends = std.mem.endsWith(u8, line, "]") and
            std.mem.endsWith(u8, line[0 .. line.len - 1], name) and
            std.mem.endsWith(u8, line[0 .. line.len - 1 - name.len], " [");
        if (ends) return;
    }
    std.debug.print("expected {s}: {s} [{s}] in:\n{s}\n", .{
        want.where,
        want.severity.name(),
        want.code.name(),
        output,
    });
    return error.TestUnexpectedResult;
}
