//! The entry point: connects the process's arguments, environment, clock and
//! standard streams to `cli.run`.

const std = @import("std");

const cli = @import("cli.zig");

/// Runs specrail and returns its exit status.
pub fn main(init: std.process.Init) u8 {
    var out_buf: [16 * 1024]u8 = undefined;
    var err_buf: [4 * 1024]u8 = undefined;
    // Streaming, not positional: output appends to whatever stdout already
    // holds, such as a file opened with `>>`.
    var out: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &out_buf);
    var err: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &err_buf);
    var in_buf: [16 * 1024]u8 = undefined;
    var in: std.Io.File.Reader = .initStreaming(.stdin(), init.io, &in_buf);
    const streams: Streams = .{
        .stdin = &in.interface,
        .stdout = &out.interface,
        .stderr = &err.interface,
    };
    const code: u8 = run(init, streams) catch |e| failed: {
        err.interface.print("specrail: {s}\n", .{@errorName(e)}) catch break :failed 2;
        break :failed 2;
    };
    // Output that cannot be delivered means the command did not run properly.
    out.interface.flush() catch return 2;
    err.interface.flush() catch return 2;
    return code;
}

/// `value`, unless it is empty.
fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len > 0) v else null;
}

/// The process's standard streams.
const Streams = struct {
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
};

fn run(init: std.process.Init, streams: Streams) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const raw = try init.minimal.args.toSlice(arena);
    const argv = try arena.alloc([]const u8, raw.len);
    for (raw, 0..) |a, i| argv[i] = a;
    var ctx: cli.Ctx = .{
        .arena = arena,
        .io = io,
        .stdout = streams.stdout,
        .stderr = streams.stderr,
        .stdin = streams.stdin,
        .stdout_is_tty = std.Io.File.stdout().isTty(io) catch false,
        .stderr_is_tty = std.Io.File.stderr().isTty(io) catch false,
        .no_color = init.environ_map.get("NO_COLOR"),
        .assignee = nonEmpty(init.environ_map.get("SPECRAIL_ASSIGNEE")),
        .environ = init.environ_map,
        // Passed explicitly so that commands can add to it, as claim does.
        .git_env = init.environ_map,
        .cwd = try std.process.currentPathAlloc(io, arena),
        .now = @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s)),
    };
    return cli.run(&ctx, argv);
}

test {
    _ = @import("cli.zig");
    _ = @import("config.zig");
    _ = @import("diag.zig");
    _ = @import("files.zig");
    _ = @import("git.zig");
    _ = @import("project.zig");
    _ = @import("project_windows.zig");
    _ = @import("claims/claim.zig");
    _ = @import("claims/claims.zig");
    _ = @import("claims/hook.zig");
    _ = @import("commands/check.zig");
    _ = @import("commands/context.zig");
    _ = @import("commands/diff.zig");
    _ = @import("commands/init.zig");
    _ = @import("commands/skill.zig");
    _ = @import("judge/ask.zig");
    _ = @import("judge/certificates_posix.zig");
    _ = @import("judge/certificates_windows.zig");
    _ = @import("judge/gemini.zig");
    _ = @import("judge/judge.zig");
    _ = @import("judge/providers.zig");
    _ = @import("judge/replies.zig");
    _ = @import("judge/typesafe.zig");
    _ = @import("judge/verdicts.zig");
    _ = @import("judge/wiping.zig");
    _ = @import("judge/wording.zig");
    _ = @import("lsp/complete.zig");
    _ = @import("lsp/edit.zig");
    _ = @import("lsp/lsp.zig");
    _ = @import("lsp/nav.zig");
    _ = @import("lsp/text.zig");
    _ = @import("markdown/blocks.zig");
    _ = @import("markdown/entities.zig");
    _ = @import("markdown/flavors.zig");
    _ = @import("markdown/github.zig");
    _ = @import("markdown/gitlab.zig");
    _ = @import("markdown/inline.zig");
    _ = @import("markdown/markdown.zig");
    _ = @import("markdown/ucd.zig");
    _ = @import("markdown/unicode.zig");
    _ = @import("refactor/changes.zig");
    _ = @import("refactor/edit.zig");
    _ = @import("refactor/fmt.zig");
    _ = @import("refactor/mv.zig");
    _ = @import("refactor/rm.zig");
    _ = @import("refactor/swap.zig");
    _ = @import("refactor/targets.zig");
    _ = @import("spec/blocks.zig");
    _ = @import("spec/date.zig");
    _ = @import("spec/links.zig");
    _ = @import("spec/platforms.zig");
    _ = @import("spec/refs.zig");
    _ = @import("spec/rewrite.zig");
    _ = @import("spec/spec.zig");
    _ = @import("spec/toml.zig");
    _ = @import("testing/blns.zig");
}
