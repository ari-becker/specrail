//! Argument parsing, help, usage errors and color.

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ask = @import("judge/ask.zig");
const build_options = @import("build_options");
const check = @import("commands/check.zig");
const claim_command = @import("claims/claim.zig");
const config = @import("config.zig");
const context = @import("commands/context.zig");
const diff_command = @import("commands/diff.zig");
const fmt_command = @import("refactor/fmt.zig");
const hook_command = @import("claims/hook.zig");
const init_command = @import("commands/init.zig");
const judge_command = @import("judge/judge.zig");
const lsp = @import("lsp/lsp.zig");
const mv_command = @import("refactor/mv.zig");
const rm_command = @import("refactor/rm.zig");
const skill = @import("commands/skill.zig");
const swap_command = @import("refactor/swap.zig");

/// When diagnostics are colored, as chosen by `--color=<when>`.
pub const ColorMode = enum { always, auto, never };

/// What commands can fail with, besides the problems they report.
pub const Error = Allocator.Error || Io.Writer.Error;

/// Everything a command needs from the outside world.
pub const Ctx = struct {
    arena: Allocator,
    io: Io,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    stdout_is_tty: bool = false,
    stderr_is_tty: bool = false,
    /// The value of NO_COLOR, if set.
    no_color: ?[]const u8 = null,
    /// Absolute path of the working directory.
    cwd: []const u8,
    /// Seconds since the epoch.
    now: i64,
    /// Environment for git; null inherits ours.
    git_env: ?*const std.process.Environ.Map = null,
    /// Standard input, for the git hooks that read it.
    stdin: ?*Io.Reader = null,
    /// The value of SPECRAIL_ASSIGNEE, if set and not empty.
    assignee: ?[]const u8 = null,
    /// The process's environment, which judge reads its API key from; null
    /// reads as empty.
    environ: ?*const std.process.Environ.Map = null,
    /// Where judge sends its requests; null for the network. Tests stand in
    /// for the API here.
    transport: ?ask.Transport = null,
    /// Memory that is given back, for the language server, which runs for as
    /// long as the editor does.
    gpa: Allocator = std.heap.smp_allocator,
    /// Where the search for the project root stops; tests use it to stay
    /// inside their sandbox.
    root_ceiling: ?[]const u8 = null,
    /// Whether diagnostics on stdout are colored; set from --color.
    color: bool = false,
    /// Whether those on stderr are, which can go elsewhere.
    color_stderr: bool = false,
    /// Whether `\` separates directories in the project paths a command is
    /// given, as on Windows. Tests set it on any platform. A path relative to
    /// the working directory is resolved by the platform's own rules.
    backslash_paths: bool = builtin.os.tag == .windows,
};

/// `path`, a project path given on the command line, as specrail writes
/// paths: with `/`, also where `\` separates directories.
pub fn argumentPath(ctx: *const Ctx, path: []const u8) Allocator.Error![]const u8 {
    if (!ctx.backslash_paths or std.mem.findScalar(u8, path, '\\') == null) return path;
    const out = try ctx.arena.dupe(u8, path);
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

/// Decides whether to color output. `auto` colors only a terminal, and only
/// when NO_COLOR is unset or empty.
pub fn useColor(mode: ColorMode, is_tty: bool, no_color: ?[]const u8) bool {
    return switch (mode) {
        .always => true,
        .never => false,
        .auto => is_tty and (no_color == null or no_color.?.len == 0),
    };
}

const Command = struct {
    name: []const u8,
    summary: []const u8,
};

/// Every command, as `specrail --help` lists them.
pub const commands = [_]Command{
    .{ .name = "init", .summary = "Set up a project: specrail.toml and the spec root" },
    .{ .name = "check", .summary = "Verify specs, references and coverage" },
    .{ .name = "context", .summary = "Print what to read before working on a section" },
    .{ .name = "fmt", .summary = "Renumber sections, rewrite references, normalize spec files" },
    .{ .name = "mv", .summary = "Move or retitle a section, spec file or directory" },
    .{ .name = "swap", .summary = "Exchange two sections" },
    .{ .name = "rm", .summary = "Remove a section, spec file or directory that nothing names" },
    .{ .name = "diff", .summary = "Show how the specs changed since a revision, by section" },
    .{ .name = "judge", .summary = "Ask a model whether the tests still check what the specs say" },
    .{ .name = "claim", .summary = "Take a section for a limited time" },
    .{ .name = "release", .summary = "Give up a claim early" },
    .{ .name = "hook", .summary = "Check pushes to the claim branch, from git hook scripts" },
    .{ .name = "lsp", .summary = "Run the language server on stdin and stdout" },
    .{ .name = "skill", .summary = "Print the agent skill" },
};

fn writeHelp(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(
        \\specrail keeps specs linked to the tests that prove them.
        \\
        \\Usage: specrail [--color=<when>] <command> [<args>]
        \\
        \\Commands:
        \\
    );
    for (commands) |c| try w.print("  {s:<8} {s}\n", .{ c.name, c.summary });
    try w.writeAll(
        \\
        \\Options:
        \\  --color=<when>   Color diagnostics: auto (default), always or never
        \\  --help           Show this help
        \\  --version        Show the version
        \\
        \\Run 'specrail <command> --help' for a command's usage.
        \\
    );
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

/// Prints a usage error with a hint, and returns exit status 2.
pub fn usageError(
    ctx: *Ctx,
    command: ?[]const u8,
    comptime fmt: []const u8,
    args: anytype,
) Io.Writer.Error!u8 {
    try ctx.stderr.print("specrail: " ++ fmt ++ "\n", args);
    if (command) |c| {
        try ctx.stderr.print("Run 'specrail {s} --help' for usage.\n", .{c});
    } else try ctx.stderr.writeAll("Run 'specrail --help' for usage.\n");
    return 2;
}

/// Runs specrail with `argv` (including the program name) and returns the
/// exit status.
pub fn run(ctx: *Ctx, argv: []const []const u8) u8 {
    return runArgs(ctx, if (argv.len > 0) argv[1..] else argv) catch |e| {
        // Reporting may fail too; the status is 2 either way.
        ctx.stderr.print("specrail: {s}\n", .{@errorName(e)}) catch return 2;
        return 2;
    };
}

fn runArgs(ctx: *Ctx, argv: []const []const u8) !u8 {
    var mode: ColorMode = .auto;
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(ctx.arena);
    for (argv) |a| {
        if (std.mem.eql(u8, a, "--color") or std.mem.startsWith(u8, a, "--color=")) {
            const value = if (a.len > "--color=".len) a["--color=".len..] else "";
            mode = std.meta.stringToEnum(ColorMode, value) orelse
                return usageError(
                    ctx,
                    null,
                    "--color takes auto, always or never, as in --color=never",
                    .{},
                );
        } else try args.append(ctx.arena, a);
    }
    ctx.color = useColor(mode, ctx.stdout_is_tty, ctx.no_color);
    ctx.color_stderr = useColor(mode, ctx.stderr_is_tty, ctx.no_color);
    // Without a command, specrail shows its help.
    const cmd = if (args.items.len > 0) args.items[0] else "--help";
    if (isHelp(cmd)) {
        try writeHelp(ctx.stdout);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "--version")) {
        try ctx.stdout.print("{s}\n", .{build_options.version});
        return 0;
    }
    if (std.mem.startsWith(u8, cmd, "-")) {
        return usageError(ctx, null, "unknown option '{s}'", .{cmd});
    }
    const rest = args.items[1..];
    if (std.mem.eql(u8, cmd, "check")) return runCheck(ctx, rest);
    if (std.mem.eql(u8, cmd, "context")) return runContext(ctx, rest);
    if (std.mem.eql(u8, cmd, "fmt")) return runFmt(ctx, rest);
    if (std.mem.eql(u8, cmd, "mv")) return runMv(ctx, rest);
    if (std.mem.eql(u8, cmd, "swap")) return runSwap(ctx, rest);
    if (std.mem.eql(u8, cmd, "rm")) return runRm(ctx, rest);
    if (std.mem.eql(u8, cmd, "diff")) return runDiff(ctx, rest);
    if (std.mem.eql(u8, cmd, "judge")) return runJudge(ctx, rest);
    if (std.mem.eql(u8, cmd, "claim")) return runClaim(ctx, .claim, rest);
    if (std.mem.eql(u8, cmd, "release")) return runClaim(ctx, .release, rest);
    if (std.mem.eql(u8, cmd, "hook")) return runHook(ctx, rest);
    if (std.mem.eql(u8, cmd, "lsp")) return runLsp(ctx, rest);
    if (std.mem.eql(u8, cmd, "init")) return runInit(ctx, rest);
    if (std.mem.eql(u8, cmd, "skill")) return runSkill(ctx, rest);
    return usageError(ctx, null, "unknown command '{s}'", .{cmd});
}

fn runInit(ctx: *Ctx, args: []const []const u8) !u8 {
    var opts: init_command.Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isHelp(a)) {
            try ctx.stdout.writeAll(init_command.usage);
            return 0;
        }
        if (std.mem.eql(u8, a, "--spec-root")) {
            i += 1;
            if (i == args.len) return usageError(ctx, "init", "--spec-root needs a directory", .{});
            opts.spec_root = args[i];
        } else if (std.mem.startsWith(u8, a, "--spec-root=")) {
            opts.spec_root = a["--spec-root=".len..];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return usageError(ctx, "init", "unknown option '{s}'", .{a});
        } else {
            return usageError(ctx, "init", "unexpected argument '{s}'", .{a});
        }
    }
    return init_command.run(ctx, opts);
}

fn runFmt(ctx: *Ctx, args: []const []const u8) !u8 {
    var opts: fmt_command.Options = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(ctx.arena);
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(fmt_command.usage);
            return 0;
        }
        if (std.mem.eql(u8, a, "--check")) {
            opts.check = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return usageError(ctx, "fmt", "unknown option '{s}'", .{a});
        } else try paths.append(ctx.arena, a);
    }
    if (opts.json and !opts.check) return usageError(ctx, "fmt", "--json needs --check", .{});
    opts.paths = paths.items;
    return fmt_command.run(ctx, opts);
}

fn runMv(ctx: *Ctx, args: []const []const u8) !u8 {
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(mv_command.usage);
            return 0;
        }
    }
    // The mv command reads its own options, --before and --after.
    return mv_command.run(ctx, args);
}

fn runRm(ctx: *Ctx, args: []const []const u8) !u8 {
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(rm_command.usage);
            return 0;
        }
    }
    // The rm command reads its own option, -r.
    return rm_command.run(ctx, args);
}

fn runClaim(ctx: *Ctx, command: claim_command.Command, args: []const []const u8) !u8 {
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(switch (command) {
                .claim => claim_command.claim_usage,
                .release => claim_command.release_usage,
            });
            return 0;
        }
    }
    return claim_command.run(ctx, command, args);
}

fn runLsp(ctx: *Ctx, args: []const []const u8) !u8 {
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(lsp.usage);
            return 0;
        }
        // Editors that start servers over stdio often say so.
        if (!std.mem.eql(u8, a, "--stdio")) {
            return usageError(ctx, "lsp", "unknown argument '{s}'", .{a});
        }
    }
    return lsp.run(ctx);
}

fn runHook(ctx: *Ctx, args: []const []const u8) !u8 {
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(hook_command.usage);
            return 0;
        }
    }
    return hook_command.run(ctx, args);
}

fn runSwap(ctx: *Ctx, args: []const []const u8) !u8 {
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(swap_command.usage);
            return 0;
        }
    }
    // The swap command reads its own option, --drop-platforms, and refuses
    // any other.
    return swap_command.run(ctx, args);
}

fn runDiff(ctx: *Ctx, args: []const []const u8) !u8 {
    var json = false;
    var positional: std.ArrayList([]const u8) = .empty;
    defer positional.deinit(ctx.arena);
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(diff_command.usage);
            return 0;
        }
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return usageError(ctx, "diff", "unknown option '{s}'", .{a});
        } else try positional.append(ctx.arena, a);
    }
    if (positional.items.len == 0) return usageError(ctx, "diff", "missing a revision", .{});
    const items = positional.items;
    return diff_command.run(ctx, .{ .json = json, .revision = items[0], .paths = items[1..] });
}

fn runContext(ctx: *Ctx, args: []const []const u8) !u8 {
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(context.usage);
            return 0;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            return usageError(ctx, "context", "unknown option '{s}'", .{a});
        }
    }
    return context.run(ctx, args);
}

fn runSkill(ctx: *Ctx, args: []const []const u8) !u8 {
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(skill.usage);
            return 0;
        }
        return usageError(ctx, "skill", "unexpected argument '{s}'", .{a});
    }
    return skill.run(ctx);
}

fn runJudge(ctx: *Ctx, args: []const []const u8) !u8 {
    var opts: judge_command.Options = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(ctx.arena);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isHelp(a)) {
            try ctx.stdout.writeAll(judge_command.usage);
            return 0;
        }
        const name = a[0 .. std.mem.findScalar(u8, a, '=') orelse a.len];
        const option: ?*?[]const u8 = if (std.mem.eql(u8, name, "--accept"))
            &opts.accept
        else if (std.mem.eql(u8, name, "--platform"))
            &opts.platform
        else
            null;
        if (std.mem.eql(u8, a, "--wording")) {
            opts.wording = true;
        } else if (std.mem.eql(u8, name, "--jobs")) {
            const value = if (name.len < a.len) a[name.len + 1 ..] else value: {
                i += 1;
                if (i == args.len) return usageError(ctx, "judge", "--jobs needs a number", .{});
                break :value args[i];
            };
            const jobs = std.fmt.parseInt(usize, value, 10) catch 0;
            if (jobs < 1 or jobs > config.concurrency_max) {
                const msg = "--jobs takes a number from 1 to {d}, not '{s}'";
                return usageError(ctx, "judge", msg, .{ config.concurrency_max, value });
            }
            opts.jobs = jobs;
        } else if (option) |o| {
            if (name.len < a.len) {
                o.* = a[name.len + 1 ..];
            } else {
                i += 1;
                if (i == args.len) return usageError(ctx, "judge", "{s} needs a value", .{name});
                o.* = args[i];
            }
        } else if (std.mem.startsWith(u8, a, "-")) {
            return usageError(ctx, "judge", "unknown option '{s}'", .{a});
        } else try paths.append(ctx.arena, a);
    }
    if (opts.platform != null and opts.accept == null) {
        return usageError(ctx, "judge", "--platform goes with --accept", .{});
    }
    if (opts.accept != null and paths.items.len > 0) {
        return usageError(ctx, "judge", "--accept takes one section, and no paths", .{});
    }
    if (opts.wording and (opts.accept != null or paths.items.len > 0)) {
        return usageError(ctx, "judge", "--wording takes no paths and no --accept", .{});
    }
    opts.paths = paths.items;
    return judge_command.run(ctx, opts);
}

fn runCheck(ctx: *Ctx, args: []const []const u8) !u8 {
    var opts: check.Options = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(ctx.arena);
    for (args) |a| {
        if (isHelp(a)) {
            try ctx.stdout.writeAll(check.usage);
            return 0;
        }
        if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, a, "--warnings-as-errors")) {
            opts.warnings_as_errors = true;
        } else if (std.mem.eql(u8, a, "--errors-only")) {
            opts.errors_only = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return usageError(ctx, "check", "unknown option '{s}'", .{a});
        } else try paths.append(ctx.arena, a);
    }
    opts.paths = paths.items;
    return check.run(ctx, opts);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("testing/sandbox.zig");

// specrail: verifies specs/cli.spec.md § 1.1 Help
test "help lists every command and each command has usage" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const top = try s.runAtRoot(&.{"--help"});
    try testing.expectEqual(@as(u8, 0), top.code);
    for (commands) |c| try sandbox.expectContains(top.stdout, c.name);
    for (commands) |c| {
        const one = try s.runAtRoot(&.{ c.name, "--help" });
        try testing.expectEqual(@as(u8, 0), one.code);
        try sandbox.expectContains(one.stdout, "Usage: specrail ");
    }
}

// specrail: verifies specs/cli.spec.md § 1.1 Help
test "without a command, specrail does what specrail --help does" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // No project is needed, as none is for --help.
    try testing.expect(!s.exists("specrail.toml"));
    const help = try s.runAtRoot(&.{"--help"});
    try testing.expectEqual(@as(u8, 0), help.code);
    try sandbox.expectContains(help.stdout, "Usage: specrail ");
    const bare = [_][]const []const u8{ &.{}, &.{"--color=never"}, &.{"--color=always"} };
    for (bare) |args| {
        const o = try s.runAtRoot(args);
        try testing.expectEqual(@as(u8, 0), o.code);
        try testing.expectEqualStrings(help.stdout, o.stdout);
        try testing.expectEqualStrings("", o.stderr);
    }
}

// specrail: verifies specs/cli.spec.md § 1.2 Usage errors
test "usage errors go to stderr with a hint and exit with status 2" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const Case = struct { args: []const []const u8, stderr: []const u8 };
    const cases = [_]Case{
        // Without a command that specrail knows, the hint is specrail's own help.
        .{
            .args = &.{"frobnicate"},
            .stderr = "specrail: unknown command 'frobnicate'\n" ++
                "Run 'specrail --help' for usage.\n",
        },
        // An empty command, as an unset variable in quotes gives, is unknown.
        .{
            .args = &.{""},
            .stderr = "specrail: unknown command ''\nRun 'specrail --help' for usage.\n",
        },
        .{
            .args = &.{"--frob"},
            .stderr = "specrail: unknown option '--frob'\nRun 'specrail --help' for usage.\n",
        },
        .{
            .args = &.{"--color=sometimes"},
            .stderr = "specrail: --color takes auto, always or never, as in --color=never\n" ++
                "Run 'specrail --help' for usage.\n",
        },
        // An unknown option of a command.
        .{
            .args = &.{ "check", "--frob" },
            .stderr = "specrail: unknown option '--frob'\n" ++
                "Run 'specrail check --help' for usage.\n",
        },
        .{
            .args = &.{ "swap", "--frob", "a.spec.md § 1 A", "b.spec.md § 1 B" },
            .stderr = "specrail: unknown option '--frob'\n" ++
                "Run 'specrail swap --help' for usage.\n",
        },
        // A missing argument.
        .{
            .args = &.{"diff"},
            .stderr = "specrail: missing a revision\nRun 'specrail diff --help' for usage.\n",
        },
        .{
            .args = &.{ "init", "--spec-root" },
            .stderr = "specrail: --spec-root needs a directory\n" ++
                "Run 'specrail init --help' for usage.\n",
        },
        // A malformed one.
        .{
            .args = &.{ "judge", "--jobs", "many" },
            .stderr = "specrail: --jobs takes a number from 1 to 128, not 'many'\n" ++
                "Run 'specrail judge --help' for usage.\n",
        },
        .{
            .args = &.{ "hook", "pre-receive", "--project", "../tools" },
            .stderr = "specrail: '../tools' is not a directory inside the repository\n" ++
                "Run 'specrail hook --help' for usage.\n",
        },
    };
    for (cases) |case| {
        const o = try s.runAtRoot(case.args);
        try testing.expectEqual(@as(u8, 2), o.code);
        try testing.expectEqualStrings("", o.stdout);
        try testing.expectEqualStrings(case.stderr, o.stderr);
    }
}

// specrail: verifies specs/cli.spec.md § 1.2 Usage errors
test "every command refuses an argument it does not know, and points to its own help" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.passing();
    for (commands) |c| {
        const o = try s.runAtRoot(&.{ c.name, "--frob" });
        try testing.expectEqual(@as(u8, 2), o.code);
        try testing.expectEqualStrings("", o.stdout);
        // The problem on one line, and the hint on the next.
        const hint = "Run 'specrail {s} --help' for usage.";
        var lines = std.mem.splitScalar(u8, o.stderr, '\n');
        try testing.expect(std.mem.startsWith(u8, lines.first(), "specrail: "));
        try testing.expectEqualStrings(try arena.print(hint, .{c.name}), lines.next().?);
        try testing.expectEqualStrings("", lines.rest());
    }
}

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "on Windows, swap and rm take paths with either separator, and write them with /" {
    for ([_][]const u8{ "\\", "/" }) |separator| {
        var s = try sandbox.Sandbox.init();
        defer s.deinit();
        const arena = s.arena_state.allocator();
        try s.write("specrail.toml", "spec_root = \"specs\"\n");
        try s.write("specs/x/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
        try s.write("specs/x/b.spec.md", "# § 1 Bee\n\nIt MUST buzz.\n\n# § 2 Gone\n\nBye.\n");
        try s.write("src/t.zig", "// specrail: verifies specs/x/a.spec.md § 1 One\n");
        const dir = try arena.print("specs{s}x{s}", .{ separator, separator });
        const a = try arena.print("{s}a.spec.md § 1 One", .{dir});
        const b = try arena.print("{s}b.spec.md § 1 Bee", .{dir});
        const swapped = try s.runIn("", &.{ "swap", a, b }, .{ .backslash_paths = true });
        try testing.expectEqual(@as(u8, 0), swapped.code);
        try testing.expect(std.mem.findScalar(u8, swapped.stdout, '\\') == null);
        try sandbox.expectContains(swapped.stdout, "specs/x/a.spec.md\n");
        const reference = "// specrail: verifies specs/x/b.spec.md § 1 One\n";
        try testing.expectEqualStrings(reference, try s.read("src/t.zig"));
        const gone = try arena.print("{s}b.spec.md § 2 Gone", .{dir});
        const removed = try s.runIn("", &.{ "rm", gone }, .{ .backslash_paths = true });
        try testing.expectEqual(@as(u8, 0), removed.code);
        try testing.expectEqualStrings("specs/x/b.spec.md\n", removed.stdout);
    }
}

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "on Windows, judge --accept takes a path with either separator, and prints it with /" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    try s.write("specrail.toml",
        \\spec_root      = "specs"
        \\judge_provider = "gemini"
        \\judge_model    = "gemini-decision-1"
        \\
    );
    for ([_][]const u8{ "specs\\a.spec.md § 1 One", "specs/a.spec.md § 1 One" }) |section| {
        const args = [_][]const u8{ "judge", "--accept", section };
        const o = try s.runIn("", &args, .{ .backslash_paths = true });
        try testing.expectEqualStrings("specrail: § 1 One has no verdict to accept: run " ++
            "specrail judge\n", o.stderr);
    }
    const nope = [_][]const u8{ "judge", "--accept", "specs\\nope.spec.md § 1 One" };
    const o = try s.runIn("", &nope, .{ .backslash_paths = true });
    try sandbox.expectContains(o.stderr, "there is no spec file specs/nope.spec.md\n");
}

// specrail: verifies specs/cli.spec.md § 1.3 Version
test "--version prints the version build.zig.zon names, alone on a line" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try testing.expect(build_options.version.len > 0);
    for ([_][]const []const u8{ &.{"--version"}, &.{ "--color=never", "--version" } }) |args| {
        const o = try s.runAtRoot(args);
        try testing.expectEqual(@as(u8, 0), o.code);
        try testing.expectEqualStrings(build_options.version ++ "\n", o.stdout);
        try testing.expectEqualStrings("", o.stderr);
    }
}

/// Writes into `s` a project with one leaf that no test covers, so that
/// check prints an error, which color makes red.
fn writeUncovered(s: *sandbox.Sandbox) sandbox.WriteError!void {
    try s.passing();
    try s.write("specs/b.spec.md", "# § 1 Uncovered\n\nIt MUST be reported.\n");
}

// specrail: verifies specs/cli.spec.md § 2.2 Color option
test "every command accepts --color=auto, --color=always and --color=never" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try writeUncovered(&s);
    const whens = [_][]const u8{ "--color=auto", "--color=always", "--color=never" };
    // Before the command's name, and after it.
    for (commands) |c| for (whens) |when| {
        const before = try s.runAtRoot(&.{ when, c.name, "--help" });
        try testing.expectEqual(@as(u8, 0), before.code);
        try sandbox.expectContains(before.stdout, "Usage: specrail ");
        const after = try s.runAtRoot(&.{ c.name, when, "--help" });
        try testing.expectEqual(@as(u8, 0), after.code);
        try sandbox.expectContains(after.stdout, "Usage: specrail ");
    };
    // Each value has its effect, here on a terminal.
    const red = "\x1b[31merror";
    const auto = try s.runIn("", &.{ "check", "--color=auto" }, .{ .tty = true });
    try sandbox.expectContains(auto.stdout, red);
    const always = try s.runIn("", &.{ "check", "--color=always" }, .{ .tty = true });
    try sandbox.expectContains(always.stdout, red);
    const never = try s.runIn("", &.{ "check", "--color=never" }, .{ .tty = true });
    try testing.expect(std.mem.find(u8, never.stdout, "\x1b[") == null);
}

// specrail: verifies specs/cli.spec.md § 2.4 Forced color
test "--color=always colors output that is not a terminal, and despite NO_COLOR" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try writeUncovered(&s);
    const red = "\x1b[31merror";
    const piped = try s.runIn("", &.{ "--color=always", "check" }, .{});
    try sandbox.expectContains(piped.stdout, red);
    const asked_not = try s.runIn("", &.{ "--color=always", "check" }, .{
        .tty = true,
        .no_color = "1",
    });
    try sandbox.expectContains(asked_not.stdout, red);
    const both = try s.runIn("", &.{ "check", "--color=always" }, .{ .no_color = "1" });
    try sandbox.expectContains(both.stdout, red);
}

// specrail: verifies specs/cli.spec.md § 2.5 No color
test "--color=never turns color off, even on a terminal without NO_COLOR" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try writeUncovered(&s);
    // Without the option, this terminal gets color.
    const colored = try s.runIn("", &.{"check"}, .{ .tty = true });
    try sandbox.expectContains(colored.stdout, "\x1b[31merror");
    for ([_][]const []const u8{
        &.{ "--color=never", "check" },
        &.{ "check", "--color=never" },
    }) |args| {
        const never = try s.runIn("", args, .{ .tty = true });
        try sandbox.expectContains(never.stdout, "error: § 1 Uncovered is not covered");
        try testing.expect(std.mem.find(u8, never.stdout, "\x1b[") == null);
    }
}

// specrail: verifies specs/cli.spec.md § 2.3 Automatic color
test "by default and with --color=auto, color is on only for a terminal without NO_COLOR" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // A leaf that no test covers, for check to print an error about.
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 Uncovered\n\nIt MUST be reported.\n");
    const Case = struct { tty: bool, no_color: ?[]const u8, colored: bool };
    const cases = [_]Case{
        .{ .tty = true, .no_color = null, .colored = true },
        .{ .tty = true, .no_color = "", .colored = true },
        .{ .tty = true, .no_color = "1", .colored = false },
        .{ .tty = true, .no_color = "0", .colored = false },
        .{ .tty = false, .no_color = null, .colored = false },
        .{ .tty = false, .no_color = "", .colored = false },
        .{ .tty = false, .no_color = "1", .colored = false },
    };
    const by_default = [_][]const u8{"check"};
    const auto = [_][]const u8{ "check", "--color=auto" };
    for (cases) |c| for ([_][]const []const u8{ &by_default, &auto }) |args| {
        const o = try s.runIn("", args, .{ .tty = c.tty, .no_color = c.no_color });
        if (c.colored) {
            try sandbox.expectContains(o.stdout, "\x1b[31merror");
        } else {
            try sandbox.expectContains(o.stdout, "specs/a.spec.md:1:1: error: § 1 Uncovered");
            try testing.expect(std.mem.find(u8, o.stdout, "\x1b[") == null);
        }
    };
}

// specrail: verifies specs/cli.spec.md § 2.3 Automatic color
test "each output stream is colored only when it is itself a terminal" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 One\n```toml\nstatus = \n```\nIt MUST work.\n");
    try s.write("specs/b.spec.md", "# § 1 Bee\n\nIt MUST buzz.\n");
    const plain = "specs/a.spec.md:3:10: error: invalid metadata: expected a value " ++
        "[invalid-toml]\n";
    const colored = "\x1b[1mspecs/a.spec.md:3:10:\x1b[0m \x1b[31merror\x1b[0m: invalid " ++
        "metadata: expected a value [invalid-toml]\n";
    // The command check prints its diagnostics to stdout, and mv to stderr.
    const move = [_][]const u8{ "mv", "specs/b.spec.md § 1 Bee", "specs/a.spec.md § 2 Bee" };
    const Case = struct { tty: bool, stderr_tty: bool, no_color: ?[]const u8 = null };
    for ([_]Case{
        .{ .tty = true, .stderr_tty = false },
        .{ .tty = false, .stderr_tty = true },
        .{ .tty = true, .stderr_tty = true },
        .{ .tty = false, .stderr_tty = false },
        .{ .tty = true, .stderr_tty = true, .no_color = "1" },
    }) |c| {
        errdefer std.debug.print("{any}\n", .{c});
        const asked_not = c.no_color != null;
        const checked = try s.runIn("", &.{"check"}, .{
            .tty = c.tty,
            .stderr_tty = c.stderr_tty,
            .no_color = c.no_color,
        });
        try sandbox.expectContains(checked.stdout, if (c.tty and !asked_not) colored else plain);
        const moved = try s.runIn("", &move, .{
            .tty = c.tty,
            .stderr_tty = c.stderr_tty,
            .no_color = c.no_color,
        });
        try testing.expectEqual(@as(u8, 1), moved.code);
        const want = if (c.stderr_tty and !asked_not) colored else plain;
        try sandbox.expectContains(moved.stderr, want);
    }
}
