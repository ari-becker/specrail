//! `specrail hook`: lets a git server forbid pushes to the claim branch in
//! general while letting claim commits through, and warns a client before it
//! pushes something the server would refuse. specrail only decides whether a
//! push consists of valid claim commits; the hook script decides when to ask.

const std = @import("std");
const Allocator = std.mem.Allocator;

const claims = @import("claims.zig");
const cli = @import("../cli.zig");
const config = @import("../config.zig");
const git = @import("../git.zig");
const project = @import("../project.zig");

/// Help text for `specrail hook --help`.
pub const usage =
    \\Usage: specrail hook pre-receive [--project <dir>]
    \\       specrail hook pre-push <remote> [<url>] [--project <dir>]
    \\
    \\Checks that updates to the claim branch consist only of claim commits:
    \\commits that only add, renew or remove assigned and assigned-until,
    \\without taking a section from someone who holds it. Pushes to other
    \\branches pass. Call it from your own hook scripts, which decide when to
    \\ask, such as only for agents, or not for the provider's own merges.
    \\
    \\  pre-receive   For a server's pre-receive hook. Reads git's
    \\                '<old> <new> <ref>' lines from stdin, and refuses the
    \\                push when an update to the claim branch is not valid.
    \\  pre-push      For a client's pre-push hook, with the arguments git
    \\                passes it. Refuses a push to the claim remote's claim
    \\                branch that the server would refuse.
    \\
    \\Options:
    \\  --project <dir>   The project's directory in the repository, when its
    \\                    specrail.toml is not at the top
    \\  --help            Show this help
    \\
;

const spec_suffix = ".spec.md";

/// What checking a push needs.
const Checker = struct {
    ctx: *cli.Ctx,
    /// Where git runs: the repository, bare or not.
    cwd: []const u8,
    cfg: config.Config,
    /// The project root's place in the repository, such as `tools/`, or "".
    prefix: []const u8,

    fn runGit(k: *const Checker, args: []const []const u8) Allocator.Error!git.Output {
        return git.run(k.ctx, k.cwd, args, null);
    }

    fn unreadable(k: *const Checker, o: git.Output) Allocator.Error![]const u8 {
        return k.ctx.arena.print("cannot be checked: {s}", .{o.reason()});
    }

    /// Why updating the claim branch from `old` to `new` is refused; null
    /// when it is allowed.
    fn checkUpdate(
        k: *const Checker,
        old: []const u8,
        new: []const u8,
    ) Allocator.Error!?[]const u8 {
        const arena = k.ctx.arena;
        if (git.isZero(old)) return "creates the claim branch, which grows only by claim commits";
        if (git.isZero(new)) return "deletes the claim branch";
        const ancestor = try k.runGit(&.{ "merge-base", "--is-ancestor", old, new });
        if (!ancestor.success) {
            if (ancestor.status == 1) return "is not a fast-forward";
            return try k.unreadable(ancestor);
        }
        const range = try arena.print("{s}..{s}", .{ old, new });
        const list = try k.runGit(&.{ "rev-list", "--reverse", range });
        if (!list.success) return try k.unreadable(list);
        var commits = std.mem.tokenizeAny(u8, list.stdout, " \r\n");
        while (commits.next()) |commit| {
            const why = (try k.checkCommit(commit)) orelse continue;
            return try arena.print("commit {s} {s}", .{ commit[0..@min(12, commit.len)], why });
        }
        return null;
    }

    /// Why `commit` is not a claim commit; null when it is one.
    fn checkCommit(k: *const Checker, commit: []const u8) Allocator.Error!?[]const u8 {
        const parents = try k.runGit(&.{ "rev-list", "--parents", "-n", "1", commit });
        if (!parents.success) return try k.unreadable(parents);
        var ids = std.mem.tokenizeScalar(u8, parents.text(), ' ');
        _ = ids.next();
        const parent = ids.next() orelse return "has no parent, and a claim commit has one";
        if (ids.next() != null) return "is a merge, and a claim commit has one parent";
        const args = [_][]const u8{
            "diff-tree", "--no-commit-id", "-r",   "--no-renames",
            "-z",        "--name-status",  parent, commit,
        };
        const diff = try k.runGit(&args);
        if (!diff.success) return try k.unreadable(diff);
        var fields = std.mem.splitScalar(u8, diff.stdout, 0);
        while (fields.next()) |status| {
            if (status.len == 0) continue;
            const path = fields.next() orelse break;
            if (try k.checkFile(parent, commit, status, path)) |why| return why;
        }
        return null;
    }

    /// Why the change to `path` from `parent` to `commit` is not one a
    /// claim commit may make; null when it is one.
    fn checkFile(
        k: *const Checker,
        parent: []const u8,
        commit: []const u8,
        status: []const u8,
        path: []const u8,
    ) Allocator.Error!?[]const u8 {
        const arena = k.ctx.arena;
        const spec_dir = if (k.cfg.spec_root.len == 0)
            k.prefix
        else
            try arena.print("{s}{s}/", .{ k.prefix, k.cfg.spec_root });
        const is_spec = std.mem.startsWith(u8, path, spec_dir) and
            std.mem.endsWith(u8, path, spec_suffix);
        if (!is_spec) return try arena.print("changes {s}, which is not a spec file", .{path});
        if (!std.mem.eql(u8, status, "M")) return try arena.print("adds or deletes {s}", .{path});
        const old_object = try arena.print("{s}:{s}", .{ parent, path });
        const before = try k.runGit(&.{ "cat-file", "blob", old_object });
        if (!before.success) return try k.unreadable(before);
        const new_object = try arena.print("{s}:{s}", .{ commit, path });
        const after = try k.runGit(&.{ "cat-file", "blob", new_object });
        if (!after.success) return try k.unreadable(after);
        const rules: claims.Rules = .{
            .now = k.ctx.now,
            .flavor = k.cfg.markdown_flavor,
            .hours_max = k.cfg.claim_max_hours,
            .platforms = k.cfg.platforms,
        };
        return claims.checkChange(arena, path[k.prefix.len..], before.stdout, after.stdout, rules);
    }
};

/// One line of the input git gives a hook: the words on it.
fn words(line: []const u8, out: [][]const u8) usize {
    var it = std.mem.tokenizeAny(u8, line, " \t\r");
    var n: usize = 0;
    while (it.next()) |w| {
        if (n == out.len) return out.len + 1;
        out[n] = w;
        n += 1;
    }
    return n;
}

fn readInput(ctx: *cli.Ctx) cli.Error![]const u8 {
    const in = ctx.stdin orelse return "";
    return in.allocRemaining(ctx.arena, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
}

/// `specrail hook pre-receive`: checks every update to the claim branch.
fn preReceive(ctx: *cli.Ctx, dir: []const u8) cli.Error!u8 {
    const input = try readInput(ctx);
    var rejected = false;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        var w: [3][]const u8 = .{ "", "", "" };
        const n = words(line, &w);
        if (n == 0) continue;
        if (n != 3) {
            try ctx.stderr.print("specrail: cannot read hook input '{s}'\n", .{line});
            rejected = true;
            continue;
        }
        const old, const new, const ref = w;
        // The claim branch is the one the ref's old tip names.
        const source = if (git.isZero(old)) new else old;
        const cfg = switch (try project.configAt(ctx, ctx.cwd, source, dir)) {
            .absent => continue,
            .err => |msg| {
                const unreadable = "specrail: rejecting {s}: specrail.toml: {s}\n";
                try ctx.stderr.print(unreadable, .{ ref, msg });
                rejected = true;
                continue;
            },
            .ok => |c| c,
        };
        if (!isBranch(ref, cfg.claim_branch)) continue;
        const prefix = if (dir.len == 0) "" else try ctx.arena.print("{s}/", .{dir});
        const k: Checker = .{ .ctx = ctx, .cwd = ctx.cwd, .cfg = cfg, .prefix = prefix };
        const why = (try k.checkUpdate(old, new)) orelse continue;
        try ctx.stderr.print("specrail: rejecting {s}: {s}\n", .{ ref, why });
        rejected = true;
    }
    return if (rejected) 1 else 0;
}

fn isBranch(ref: []const u8, branch: []const u8) bool {
    const prefix = "refs/heads/";
    return std.mem.startsWith(u8, ref, prefix) and std.mem.eql(u8, ref[prefix.len..], branch);
}

/// `specrail hook pre-push`: checks a push to the claim remote's claim branch
/// as the server will.
fn prePush(ctx: *cli.Ctx, args: []const []const u8, dir: []const u8) cli.Error!u8 {
    if (args.len == 0 or args.len > 2) {
        const msg = "pre-push takes the remote's name and URL, as git passes them";
        return cli.usageError(ctx, "hook", msg, .{});
    }
    // Read everything git sends, even when the push is not checked.
    const input = try readInput(ctx);
    const settings = (try projectAt(ctx, dir)) orelse return 2;
    const cfg = settings.config;
    if (!std.mem.eql(u8, args[0], cfg.claim_remote)) return 0;
    const prefix = try git.run(ctx, settings.root, &.{ "rev-parse", "--show-prefix" }, null);
    if (!prefix.success) {
        try ctx.stderr.print("specrail: git rev-parse failed: {s}\n", .{prefix.reason()});
        return 2;
    }
    const local_check: Checker = .{
        .ctx = ctx,
        .cwd = settings.root,
        .cfg = cfg,
        .prefix = prefix.text(),
    };
    var rejected = false;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        var w: [4][]const u8 = .{ "", "", "", "" };
        if (words(line, &w) != 4) continue;
        const local, const remote_ref, const remote = .{ w[1], w[2], w[3] };
        if (!isBranch(remote_ref, cfg.claim_branch)) continue;
        const why = (try unknownTip(ctx, &local_check, remote)) orelse
            (try checkAtTip(&local_check, remote, local)) orelse continue;
        try ctx.stderr.print("specrail: rejecting the push to {s}: {s}\n", .{ remote_ref, why });
        rejected = true;
    }
    return if (rejected) 1 else 0;
}

/// Why the push of `local` over `remote`, the remote's tip of the claim
/// branch, is refused, as the server will judge it: by the `specrail.toml`
/// of that tip, not the working tree's, which may be older or newer; null
/// when it is allowed.
fn checkAtTip(
    local_check: *const Checker,
    remote: []const u8,
    local: []const u8,
) Allocator.Error!?[]const u8 {
    const ctx = local_check.ctx;
    var k = local_check.*;
    if (!git.isZero(remote)) {
        const dir = std.mem.trimEnd(u8, k.prefix, "/");
        switch (try project.configAt(ctx, k.cwd, remote, dir)) {
            // The server checks only branches whose tip has a specrail.toml.
            .absent => return null,
            .err => |msg| return try ctx.arena.print("specrail.toml: {s}", .{msg}),
            .ok => |tip| k.cfg = tip,
        }
    }
    return k.checkUpdate(remote, local);
}

/// The project for pre-push: found from the working directory, or, when
/// `dir` names one, the one in `dir` under the top of the working tree.
fn projectAt(ctx: *cli.Ctx, dir: []const u8) cli.Error!?project.Settings {
    if (dir.len == 0) return project.openConfig(ctx);
    const top = try git.run(ctx, ctx.cwd, &.{ "rev-parse", "--show-toplevel" }, null);
    if (!top.success) {
        try ctx.stderr.print("specrail: git rev-parse failed: {s}\n", .{top.reason()});
        return null;
    }
    const root = try std.Io.Dir.path.join(ctx.arena, &.{ top.text(), dir });
    // The search starts and stops in the directory named, so that a
    // specrail.toml above it is never taken instead.
    var local = ctx.*;
    local.cwd = root;
    local.root_ceiling = root;
    return project.openConfig(&local);
}

/// Why the remote's tip cannot be checked against, when this repository does
/// not have it; null when it does, or when the branch is new.
fn unknownTip(ctx: *cli.Ctx, k: *const Checker, remote: []const u8) Allocator.Error!?[]const u8 {
    if (git.isZero(remote)) return null;
    const object = try ctx.arena.print("{s}^{{commit}}", .{remote});
    if ((try k.runGit(&.{ "cat-file", "-e", object })).success) return null;
    const msg = "the remote's tip, {s}, is not in this repository; fetch first";
    return try ctx.arena.print(msg, .{remote[0..@min(12, remote.len)]});
}

/// A hook's arguments: those git passes, and the project directory that
/// `--project` names, or "" for the root of the repository.
const Options = struct {
    positional: []const []const u8,
    dir: []const u8 = "",
};

/// Reads a hook's arguments; null once a usage error has been reported.
fn parseOptions(ctx: *cli.Ctx, args: []const []const u8) cli.Error!?Options {
    var positional: std.ArrayList([]const u8) = .empty;
    errdefer positional.deinit(ctx.arena);
    var dir: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!std.mem.startsWith(u8, a, "--")) {
            try positional.append(ctx.arena, a);
            continue;
        }
        const eq = std.mem.findScalar(u8, a, '=');
        if (!std.mem.eql(u8, a[0 .. eq orelse a.len], "--project")) {
            _ = try cli.usageError(ctx, "hook", "unknown option '{s}'", .{a});
            return null;
        }
        const value = if (eq) |at| a[at + 1 ..] else if (i + 1 < args.len) next: {
            i += 1;
            break :next args[i];
        } else {
            _ = try cli.usageError(ctx, "hook", "--project takes a directory", .{});
            return null;
        };
        dir = config.normalizeDir(try cli.argumentPath(ctx, value)) orelse {
            const msg = "'{s}' is not a directory inside the repository";
            _ = try cli.usageError(ctx, "hook", msg, .{value});
            return null;
        };
    }
    return .{ .positional = try positional.toOwnedSlice(ctx.arena), .dir = dir };
}

/// Runs `specrail hook` and returns its exit status.
pub fn run(ctx: *cli.Ctx, args: []const []const u8) cli.Error!u8 {
    const sub = if (args.len > 0) args[0] else "";
    const options = (try parseOptions(ctx, if (args.len > 0) args[1..] else args)) orelse return 2;
    if (std.mem.eql(u8, sub, "pre-receive")) {
        if (options.positional.len != 0) {
            return cli.usageError(ctx, "hook", "pre-receive takes no arguments", .{});
        }
        return preReceive(ctx, options.dir);
    }
    if (std.mem.eql(u8, sub, "pre-push")) return prePush(ctx, options.positional, options.dir);
    return cli.usageError(ctx, "hook", "hook takes pre-receive or pre-push", .{});
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

const Sandbox = sandbox.Sandbox;
const fixture = claims.fixture;

const zero = "0000000000000000000000000000000000000000";

/// Runs `specrail hook pre-receive` in the remote's bare repository with
/// `lines` on stdin.
fn runPreReceive(remote: *Sandbox, lines: []const u8) !Sandbox.Output {
    return remote.runIn("r.git", &.{ "hook", "pre-receive" }, .{ .stdin = lines });
}

const main_ref = "refs/heads/main";

fn update(s: *Sandbox, old: []const u8, new: []const u8, ref: []const u8) ![]const u8 {
    return s.arena_state.allocator().print("{s} {s} {s}\n", .{ old, new, ref });
}

/// The pre-receive verdict on moving `ref` from `old` to `new`.
fn receive(
    s: *Sandbox,
    remote: *Sandbox,
    old: []const u8,
    new: []const u8,
    ref: []const u8,
) !Sandbox.Output {
    return runPreReceive(remote, try update(s, old, new, ref));
}

/// Runs `specrail hook pre-push` for a push to `remote_name` that moves `ref`
/// from `old` to `local`.
fn runPrePush(
    s: *Sandbox,
    remote_name: []const u8,
    local: []const u8,
    ref: []const u8,
    old: []const u8,
) !Sandbox.Output {
    const words_of = .{ main_ref, local, ref, old };
    const line = try s.arena_state.allocator().print("{s} {s} {s} {s}\n", words_of);
    return s.runIn("", &.{ "hook", "pre-push", remote_name, "url" }, .{ .stdin = line });
}

/// Pushes the current branch to the remote as `name`, so that the remote has
/// its commits without the claim branch moving.
fn offer(s: *Sandbox, name: []const u8) !void {
    const refspec = try s.arena_state.allocator().print("+HEAD:refs/heads/{s}", .{name});
    try s.git(&.{ "git", "push", "-q", "origin", refspec });
}

fn replaced(s: *Sandbox, old: []const u8, new: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, s.arena_state.allocator(), fixture.login, old, new);
}

/// The fixture's spec with a claim, written by hand, on § 1.2 Google.
fn googleHeldBy(s: *Sandbox, assignee: []const u8, until: []const u8) ![]const u8 {
    const block = try s.arena_state.allocator().print(
        "## § 1.2 Google\n```toml\nassigned = \"{s}\"\nassigned-until = {s}\n```\n",
        .{ assignee, until },
    );
    return replaced(s, "## § 1.2 Google\n", block);
}

/// The pre-receive verdict on a commit that claims § 1.2 Google on top of
/// `base`.
fn claimVerdict(
    s: *Sandbox,
    remote: *Sandbox,
    base: []const u8,
    assignee: []const u8,
    until: []const u8,
) !Sandbox.Output {
    return verdict(s, remote, base, try googleHeldBy(s, assignee, until));
}

/// Commits `content` as the spec on top of `base`, offers it as `name`, and
/// returns the commit.
fn offered(s: *Sandbox, base: []const u8, content: []const u8, name: []const u8) ![]const u8 {
    try s.git(&.{ "git", "reset", "-q", "--hard", base });
    const commit = try fixture.commitSpec(s, content);
    try offer(s, name);
    return commit;
}

/// Commits `content` as the spec on top of `base`, offers it, and returns the
/// pre-receive verdict on moving main from `base` to it.
fn verdict(s: *Sandbox, remote: *Sandbox, base: []const u8, content: []const u8) !Sandbox.Output {
    const commit = try offered(s, base, content, "candidate");
    return runPreReceive(remote, try update(s, base, commit, "refs/heads/main"));
}

// specrail: verifies specs/cli/hook.spec.md § 1.1.1 Changing claims
test "claims, renewals and releases are claim commits" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    _ = try fixture.commitSpec(&s, try googleHeldBy(&s, "agent-7", "2026-11-17T02:00:00Z"));
    _ = try fixture.commitSpec(&s, try googleHeldBy(&s, "agent-7", "2026-11-17T03:00:00Z"));
    const held = "status = \"planned\"\nassigned = \"agent-9\"\n" ++
        "assigned-until = 2026-11-17T01:00:00Z\n";
    _ = try fixture.commitSpec(&s, try replaced(&s, "status = \"planned\"\n", held));
    const released = try fixture.commitSpec(&s, fixture.login);
    try offer(&s, "claims");
    const o = try runPreReceive(&remote, try update(&s, base, released, "refs/heads/main"));
    try testing.expectEqualStrings("", o.stderr);
    try testing.expectEqual(@as(u8, 0), o.code);
}

// specrail: verifies specs/cli/hook.spec.md § 1.1.3 Nothing else changed
test "a claim commit changes no file but spec files, and adds or deletes none" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    // Each file is written, or with no content deleted, in a commit of its own.
    const Case = struct { path: []const u8, content: ?[]const u8, why: []const u8 };
    const cases = [_]Case{
        .{
            .path = "src/t.zig",
            .content = "// changed\n",
            .why = "changes src/t.zig, which is not a spec file",
        },
        .{
            .path = "docs/b.spec.md",
            .content = "# § 1 Outside the spec root\n",
            .why = "changes docs/b.spec.md, which is not a spec file",
        },
        .{
            .path = "specs/notes.md",
            .content = "Notes.\n",
            .why = "changes specs/notes.md, which is not a spec file",
        },
        .{
            .path = "specs/b.spec.md",
            .content = "# § 1 New\n",
            .why = "adds or deletes specs/b.spec.md",
        },
        .{
            .path = "specs/a.spec.md",
            .content = null,
            .why = "adds or deletes specs/a.spec.md",
        },
    };
    for (cases) |c| {
        try s.git(&.{ "git", "reset", "-q", "--hard", base });
        if (c.content) |text| {
            try s.write(c.path, text);
        } else try s.git(&.{ "git", "rm", "-q", c.path });
        try s.commitAll("not a claim");
        try offer(&s, "other");
        const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
        const o = try receive(&s, &remote, base, head, "refs/heads/main");
        try testing.expectEqual(@as(u8, 1), o.code);
        const line = "specrail: rejecting refs/heads/main: commit {s} {s}\n";
        try testing.expectEqualStrings(try arena.print(line, .{ head[0..12], c.why }), o.stderr);
    }
}

// specrail: verifies specs/cli/hook.spec.md § 1.1.3 Nothing else changed
test "a claim commit changes nothing in a spec file but the claim keys of its blocks" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const before =
        \\# § 1 Sign-in
        \\
        \\## § 1.1 Password
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Google
        \\
        \\It MUST accept Google.
        \\
    ;
    const base = try fixture.commitSpec(&s, before);
    const block = "```toml\nstatus = \"planned\"\n```\n";
    const claim = "assigned = \"agent-7\"\nassigned-until = 2026-11-17T02:00:00Z\n";
    const Case = struct { old: []const u8, new: []const u8, line: usize };
    const cases = [_]Case{
        // Outside the blocks: prose changed, added and removed, and a title.
        .{ .old = "accept Google.", .new = "accept Google sign-in.", .line = 12 },
        .{ .old = "accept Google.\n", .new = "accept Google.\nAt once.\n", .line = 13 },
        .{ .old = "It MUST accept a password.\n", .new = "", .line = 8 },
        .{ .old = "§ 1.2 Google", .new = "§ 1.2 Gmail", .line = 10 },
        // In a block: a value changed, a key renamed, added and removed, the
        // last with a claim in its place.
        .{ .old = "\"planned\"", .new = "\"in-progress\"", .line = 4 },
        .{ .old = "status =", .new = "status_ios =", .line = 4 },
        .{ .old = "\"planned\"\n", .new = "\"planned\"\nunjudged = \"No\"\n", .line = 4 },
        .{ .old = "status = \"planned\"\n", .new = claim, .line = 8 },
        // A whole block that holds another key, removed, and added with a claim.
        .{ .old = block, .new = "", .line = 4 },
        .{
            .old = "## § 1.2 Google\n",
            .new = "## § 1.2 Google\n```toml\nstatus = \"planned\"\n" ++ claim ++ "```\n",
            .line = 11,
        },
    };
    for (cases) |c| {
        const after = try std.mem.replaceOwned(u8, arena, before, c.old, c.new);
        const o = try verdict(&s, &remote, base, after);
        try testing.expectEqual(@as(u8, 1), o.code);
        const why = "changes specs/a.spec.md:{d}, beyond assigned and assigned-until\n";
        try sandbox.expectContains(o.stderr, try arena.print(why, .{c.line}));
    }
    // A whole block that holds claim keys alone may be added, and removed, and
    // claim keys may join a block that holds another.
    const claimed = try std.mem.replaceOwned(u8, arena, before, "## § 1.2 Google\n", "## § 1.2 " ++
        "Google\n```toml\n" ++ claim ++ "```\n");
    const added = try verdict(&s, &remote, base, claimed);
    try testing.expectEqual(@as(u8, 0), added.code);
    const held = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    const removed = try verdict(&s, &remote, held, before);
    try testing.expectEqual(@as(u8, 0), removed.code);
    const joined = try std.mem.replaceOwned(u8, arena, before, "\"planned\"\n", "\"planned\"\n" ++
        claim);
    const beside = try verdict(&s, &remote, base, joined);
    try testing.expectEqual(@as(u8, 0), beside.code);
}

// specrail: verifies specs/cli/hook.spec.md § 1.1.2 One parent
test "a merge is not a claim commit" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    try s.git(&.{ "git", "checkout", "-q", "-b", "side" });
    _ = try fixture.commitSpec(&s, try googleHeldBy(&s, "agent-7", "2026-11-17T02:00:00Z"));
    try s.git(&.{ "git", "checkout", "-q", "main" });
    try s.git(&.{ "git", "commit", "-q", "--allow-empty", "-m", "nothing" });
    try s.git(&.{ "git", "merge", "-q", "--no-ff", "-m", "merge", "side" });
    try offer(&s, "merged");
    const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    const o = try runPreReceive(&remote, try update(&s, base, head, "refs/heads/main"));
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "is a merge");
}

// specrail: verifies specs/cli/hook.spec.md § 1.1.2 One parent
test "a commit without a parent is not a claim commit" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    // A history of its own, with the same files, that a merge brings in.
    const root = try s.gitOutput(&.{ "git", "commit-tree", "HEAD^{tree}", "-m", "root" });
    const merge = [_][]const u8{ "git", "merge", "-q", "--allow-unrelated-histories", "-m", "in" };
    try s.git(&merge ++ &[_][]const u8{root});
    try offer(&s, "unrelated");
    const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    const o = try runPreReceive(&remote, try update(&s, base, head, "refs/heads/main"));
    try testing.expectEqual(@as(u8, 1), o.code);
    const why = "commit {s} has no parent, and a claim commit has one\n";
    const arena = s.arena_state.allocator();
    try sandbox.expectContains(o.stderr, try arena.print(why, .{root[0..12]}));
}

// specrail: verifies specs/cli/hook.spec.md § 1.2 Valid expiry
test "a claim must expire in the future, within claim_max_hours" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\nclaim_max_hours = 4\n");
    const base = try fixture.remoteTip(&remote);
    const past = try claimVerdict(&s, &remote, base, "agent-7", "2026-11-16T23:00:00Z");
    try testing.expectEqual(@as(u8, 1), past.code);
    try sandbox.expectContains(past.stderr, "which has passed");
    const far = try claimVerdict(&s, &remote, base, "agent-7", "2026-11-17T05:00:00Z");
    try testing.expectEqual(@as(u8, 1), far.code);
    try sandbox.expectContains(far.stderr, "more than claim_max_hours (4) from now");
    const unlimited = "## § 1.2 Google\n```toml\nassigned = \"agent-7\"\n```\n";
    const open = try replaced(&s, "## § 1.2 Google\n", unlimited);
    const forever = try verdict(&s, &remote, base, open);
    try testing.expectEqual(@as(u8, 1), forever.code);
    try sandbox.expectContains(forever.stderr, "assigns agent-7 without assigned-until");
    const fine = try claimVerdict(&s, &remote, base, "agent-7", "2026-11-17T04:00:00Z");
    try testing.expectEqual(@as(u8, 0), fine.code);
}

// specrail: verifies specs/cli/hook.spec.md § 1.3 No takeovers
test "a claim commit takes no section, or section above or below one, from its holder" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const held_by_3 = try googleHeldBy(&s, "agent-3", "2026-11-17T05:00:00Z");
    const held = try fixture.commitSpec(&s, held_by_3);
    const takeover = try claimVerdict(&s, &remote, held, "agent-7", "2026-11-17T02:00:00Z");
    try testing.expectEqual(@as(u8, 1), takeover.code);
    try sandbox.expectContains(takeover.stderr, "takes it from agent-3 until 2026-11-17T05:00:00Z");
    const parent = "# § 1 Login\n```toml\nassigned = \"agent-7\"\n" ++
        "assigned-until = 2026-11-17T02:00:00Z\n```\n";
    const arena = s.arena_state.allocator();
    const both = try std.mem.replaceOwned(u8, arena, held_by_3, "# § 1 Login\n", parent);
    const above = try verdict(&s, &remote, held, both);
    try testing.expectEqual(@as(u8, 1), above.code);
    try sandbox.expectContains(above.stderr, "while § 1.2 Google is held by agent-3");
    const lapsed_claim = try googleHeldBy(&s, "agent-3", "2026-11-16T23:00:00Z");
    const lapsed = try fixture.commitSpec(&s, lapsed_claim);
    const after = try claimVerdict(&s, &remote, lapsed, "agent-7", "2026-11-17T02:00:00Z");
    try testing.expectEqual(@as(u8, 0), after.code);
}

// specrail: verifies specs/cli/hook.spec.md § 1.3 No takeovers
test "a claim commit claims nothing that another holds, or holds above or below it" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const free =
        \\# § 1 Login
        \\
        \\## § 1.1 Google
        \\
        \\### § 1.1.1 Work accounts
        \\
        \\It MUST accept work accounts.
        \\
    ;
    const Hold = struct { holder: []const u8, until: []const u8, says: []const u8 };
    const holds = [_]Hold{
        .{
            .holder = "agent-3",
            .until = "assigned-until = 2026-11-17T05:00:00Z\n",
            .says = "agent-3 until 2026-11-17T05:00:00Z",
        },
        .{ .holder = "Dana", .until = "", .says = "Dana, with no expiry" },
    };
    const google = "## § 1.1 Google\n";
    const places = [_]struct { heading: []const u8, why: []const u8 }{
        .{ .heading = "# § 1 Login\n", .why = "claims it while § 1 Login is held by" },
        .{ .heading = google, .why = "takes it from" },
        .{
            .heading = "### § 1.1.1 Work accounts\n",
            .why = "claims it while § 1.1.1 Work accounts is held by",
        },
    };
    for (places) |place| for (holds) |h| {
        const hold = "{s}```toml\nassigned = \"{s}\"\n{s}```\n";
        const block = try arena.print(hold, .{ place.heading, h.holder, h.until });
        const held = try std.mem.replaceOwned(u8, arena, free, place.heading, block);
        const base = try fixture.commitSpec(&s, held);
        // § 1.1 Google claimed on top of that, by another and by the holder.
        for ([_][]const u8{ "agent-7", h.holder }) |claimant| {
            const until = "assigned-until = 2026-11-17T02:00:00Z\n";
            const claim = try arena.print(hold, .{ google, claimant, until });
            const on_google = std.mem.eql(u8, place.heading, google);
            const old = if (on_google) block else google;
            const claimed = try std.mem.replaceOwned(u8, arena, held, old, claim);
            const o = try verdict(&s, &remote, base, claimed);
            if (std.mem.eql(u8, claimant, h.holder)) {
                try testing.expectEqualStrings("", o.stderr);
                try testing.expectEqual(@as(u8, 0), o.code);
            } else {
                try testing.expectEqual(@as(u8, 1), o.code);
                const why = try arena.print("§ 1.1 Google: {s} {s}\n", .{ place.why, h.says });
                try sandbox.expectContains(o.stderr, why);
            }
        }
    };
}

// specrail: verifies specs/cli/hook.spec.md § 2.1 Input
test "pre-receive reads every update on stdin, and checks only the claim branch's" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    try s.write("src/t.zig", "// changed\n");
    try s.commitAll("not a claim");
    try offer(&s, "feature");
    const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    // The same commit, which is not a claim commit, on a branch and a tag
    // that are not the claim branch, main.
    const elsewhere = try std.mem.concat(arena, u8, &.{
        try update(&s, base, head, "refs/heads/feature"),
        try update(&s, zero, head, "refs/tags/v1"),
    });
    const unchecked = try runPreReceive(&remote, elsewhere);
    try testing.expectEqualStrings("", unchecked.stderr);
    try testing.expectEqual(@as(u8, 0), unchecked.code);
    // Read among them, the update to main is checked, and it alone refused.
    const among = try std.mem.concat(arena, u8, &.{
        try update(&s, base, head, "refs/heads/feature"),
        try update(&s, base, head, main_ref),
        try update(&s, zero, head, "refs/tags/v1"),
    });
    const checked = try runPreReceive(&remote, among);
    try testing.expectEqual(@as(u8, 1), checked.code);
    try testing.expect(std.mem.startsWith(u8, checked.stderr, "specrail: rejecting " ++ main_ref));
    try testing.expectEqual(@as(usize, 1), std.mem.countScalar(u8, checked.stderr, '\n'));
}

// specrail: verifies specs/cli/hook.spec.md § 2.4 Without a working tree
test "pre-receive reads a bare repository's objects, and the claim branch from the old tip" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    // The hook runs in r.git, which has no working tree, and so no
    // specrail.toml or spec file on disk.
    const bare = try fixture.remoteGit(&remote, &.{ "rev-parse", "--is-bare-repository" });
    try testing.expectEqualStrings("true", bare);
    const base = try fixture.remoteTip(&remote);
    const claim = try claimVerdict(&s, &remote, base, "agent-7", "2026-11-17T02:00:00Z");
    try testing.expectEqual(@as(u8, 0), claim.code);
    const not_claim = try verdict(&s, &remote, base, "# § 1 Login\n\nIt MUST log in.\n");
    try testing.expectEqual(@as(u8, 1), not_claim.code);
    // `named` names claims as the claim branch, and `later`, back on main by
    // default, changes specrail.toml, which is not a claim commit.
    try s.git(&.{ "git", "reset", "-q", "--hard", base });
    try s.write("specrail.toml", "spec_root = \"specs\"\nclaim_branch = \"claims\"\n");
    try s.commitAll("claims go elsewhere");
    try offer(&s, "elsewhere");
    const named = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.commitAll("claims come back to main");
    try offer(&s, "back");
    const later = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    // The old tip, `named`, decides: main is not checked, and claims is.
    try testing.expectEqual(@as(u8, 0), (try receive(&s, &remote, named, later, main_ref)).code);
    const claims_ref = "refs/heads/claims";
    try testing.expectEqual(@as(u8, 1), (try receive(&s, &remote, named, later, claims_ref)).code);
    // An update that creates a ref has no old tip, and the new tip decides.
    try testing.expectEqual(@as(u8, 0), (try receive(&s, &remote, zero, named, main_ref)).code);
    const created = try receive(&s, &remote, zero, later, main_ref);
    try testing.expectEqual(@as(u8, 1), created.code);
    try sandbox.expectContains(created.stderr, "creates the claim branch");
}

// specrail: verifies specs/cli/hook.spec.md § 2.2 Fast-forward only
test "the claim branch is never created, deleted or rewound" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    const claimed = try googleHeldBy(&s, "agent-7", "2026-11-17T02:00:00Z");
    const claim = try fixture.commitSpec(&s, claimed);
    try offer(&s, "claim");
    const created = try runPreReceive(&remote, try update(&s, zero, claim, "refs/heads/main"));
    try testing.expectEqual(@as(u8, 1), created.code);
    try sandbox.expectContains(created.stderr, "creates the claim branch");
    const deleted = try runPreReceive(&remote, try update(&s, base, zero, "refs/heads/main"));
    try testing.expectEqual(@as(u8, 1), deleted.code);
    try sandbox.expectContains(deleted.stderr, "deletes the claim branch");
    const rewound = try runPreReceive(&remote, try update(&s, claim, base, "refs/heads/main"));
    try testing.expectEqual(@as(u8, 1), rewound.code);
    try sandbox.expectContains(rewound.stderr, "is not a fast-forward");
}

// specrail: verifies specs/cli/hook.spec.md § 2.3 Only claim commits
test "one commit that is not a claim commit, or breaks the rules, refuses the update" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    const by_7 = try googleHeldBy(&s, "agent-7", "2026-11-17T02:00:00Z");
    const claim = try offered(&s, base, by_7, "claim");
    try testing.expectEqual(@as(u8, 0), (try receive(&s, &remote, base, claim, main_ref)).code);
    // Each update below holds the claim commit, then one more commit.
    try s.write("src/t.zig", "// changed\n");
    try s.commitAll("not a claim");
    try offer(&s, "mixed");
    const mixed = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    const not_claim = try receive(&s, &remote, base, mixed, main_ref);
    try testing.expectEqual(@as(u8, 1), not_claim.code);
    try sandbox.expectContains(not_claim.stderr, "changes src/t.zig, which is not a spec file");
    const past = try googleHeldBy(&s, "agent-7", "2026-11-16T23:00:00Z");
    const expired = try offered(&s, claim, past, "expired");
    const expiry = try receive(&s, &remote, base, expired, main_ref);
    try testing.expectEqual(@as(u8, 1), expiry.code);
    const passed = "claims it until 2026-11-16T23:00:00Z, which has passed";
    try sandbox.expectContains(expiry.stderr, passed);
    const by_3 = try googleHeldBy(&s, "agent-3", "2026-11-17T03:00:00Z");
    const taken = try offered(&s, claim, by_3, "taken");
    const takeover = try receive(&s, &remote, base, taken, main_ref);
    try testing.expectEqual(@as(u8, 1), takeover.code);
    try sandbox.expectContains(takeover.stderr, "takes it from agent-7 until 2026-11-17T02:00:00Z");
}

// specrail: verifies specs/cli/hook.spec.md § 2.5 Rejection messages
test "each refused update gets one line naming its first offending commit, and exit status 1" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    const by_7 = try googleHeldBy(&s, "agent-7", "2026-11-17T02:00:00Z");
    const claim = try offered(&s, base, by_7, "claim");
    // Two commits that are not claim commits follow the claim commit.
    try s.write("src/t.zig", "// changed\n");
    try s.commitAll("not a claim");
    const first = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    try s.write("src/u.zig", "// added\n");
    try s.commitAll("not a claim either");
    try offer(&s, "mixed");
    const mixed = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    const past = try googleHeldBy(&s, "agent-7", "2026-11-16T23:00:00Z");
    const expired = try offered(&s, base, past, "expired");
    // Both updates are refused, each on a line of its own.
    const both = try std.mem.concat(arena, u8, &.{
        try update(&s, base, mixed, main_ref),
        try update(&s, base, expired, main_ref),
    });
    const refused = try runPreReceive(&remote, both);
    try testing.expectEqual(@as(u8, 1), refused.code);
    const lines = try arena.print(
        "specrail: rejecting refs/heads/main: commit {s} changes src/t.zig, " ++
            "which is not a spec file\n" ++
            "specrail: rejecting refs/heads/main: commit {s} specs/a.spec.md § 1.2 Google: " ++
            "claims it until 2026-11-16T23:00:00Z, which has passed\n",
        .{ first[0..12], expired[0..12] },
    );
    try testing.expectEqualStrings(lines, refused.stderr);
    // With nothing refused, nothing is printed, and the status is 0.
    const accepted = try receive(&s, &remote, base, claim, main_ref);
    try testing.expectEqualStrings("", accepted.stderr);
    try testing.expectEqual(@as(u8, 0), accepted.code);
}

/// Sets up the fixture with `mobile_login`, whose sections are for mobile
/// clients, on the remote's main, and returns its id.
fn setUpMobile(s: *Sandbox, remote: *Sandbox) ![]const u8 {
    try fixture.setUp(s, remote, fixture.platforms_toml);
    _ = try fixture.commitSpec(s, fixture.mobile_login);
    try s.git(&.{ "git", "push", "-q", "origin", "HEAD:main" });
    return fixture.remoteTip(remote);
}

/// `mobile_login` with the block `block` on § 1.2 Google.
fn mobileGoogle(s: *Sandbox, block: []const u8) ![]const u8 {
    const arena = s.arena_state.allocator();
    const with = try std.mem.concat(arena, u8, &.{ "## § 1.2 Google\n```toml\n", block, "```\n" });
    return std.mem.replaceOwned(u8, arena, fixture.mobile_login, "## § 1.2 Google\n", with);
}

/// The claim keys that hold § 1.2 Google on iOS for agent-7.
const ios_by_7 = "assigned_ios = \"agent-7\"\nassigned-until_ios = 2026-11-17T02:00:00Z\n";

/// The claim keys that hold § 1.2 Google on Android for agent-3.
const android_by_3 = "assigned_android = \"agent-3\"\n" ++
    "assigned-until_android = 2026-11-17T05:00:00Z\n";

// specrail: verifies specs/cli/hook.spec.md § 1.1.4 Blocks of claim keys
test "a block that holds only a platform's claim keys is added, and removed, by claim commits" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const base = try setUpMobile(&s, &remote);
    // Google has no metadata block until the claim adds one of iOS's keys.
    const added = try verdict(&s, &remote, base, try mobileGoogle(&s, ios_by_7));
    try testing.expectEqualStrings("", added.stderr);
    try testing.expectEqual(@as(u8, 0), added.code);
    const claimed = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    // The release removes the whole block again.
    const removed = try verdict(&s, &remote, claimed, fixture.mobile_login);
    try testing.expectEqualStrings("", removed.stderr);
    try testing.expectEqual(@as(u8, 0), removed.code);
}

// specrail: verifies specs/cli/hook.spec.md § 1.1.1 Changing claims
test "a platform's claim keys set in a block that holds another's make a claim commit" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const base = try setUpMobile(&s, &remote);
    // iOS's claim keys join a block that holds Android's.
    const held = try offered(&s, base, try mobileGoogle(&s, android_by_3), "held");
    const both = try mobileGoogle(&s, android_by_3 ++ ios_by_7);
    const beside = try verdict(&s, &remote, held, both);
    try testing.expectEqualStrings("", beside.stderr);
    try testing.expectEqual(@as(u8, 0), beside.code);
}

// specrail: verifies specs/cli/hook.spec.md § 1.4 Claims on platforms
test "a claim on a platform names a declared platform in scope, and takes nothing from its holder" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const base = try setUpMobile(&s, &remote);
    const in_scope = try verdict(&s, &remote, base, try mobileGoogle(&s, ios_by_7));
    try testing.expectEqual(@as(u8, 0), in_scope.code);
    const windows = "assigned_windows = \"agent-7\"\n" ++
        "assigned-until_windows = 2026-11-17T02:00:00Z\n";
    const undeclared = try verdict(&s, &remote, base, try mobileGoogle(&s, windows));
    try testing.expectEqual(@as(u8, 1), undeclared.code);
    try sandbox.expectContains(undeclared.stderr, "claims it on windows, which " ++
        "specrail.toml does not declare");
    const mobile = "assigned_mobile = \"agent-7\"\n" ++
        "assigned-until_mobile = 2026-11-17T02:00:00Z\n";
    const group = try verdict(&s, &remote, base, try mobileGoogle(&s, mobile));
    try testing.expectEqual(@as(u8, 1), group.code);
    try sandbox.expectContains(group.stderr, "claims it on mobile, a group");
    const no_passwords = "excluded_android = \"No passwords on Android\"\n";
    const claimed = no_passwords ++ "assigned_android = \"agent-7\"\n" ++
        "assigned-until_android = 2026-11-17T02:00:00Z\n";
    const login = fixture.mobile_login;
    const password = try std.mem.replaceOwned(u8, arena, login, no_passwords, claimed);
    const outside = try verdict(&s, &remote, base, password);
    try testing.expectEqual(@as(u8, 1), outside.code);
    try sandbox.expectContains(outside.stderr, "claims it on android, which is not in its scope");
    // agent-3 holds Google on Android.
    const held = try offered(&s, base, try mobileGoogle(&s, android_by_3), "held");
    const by_7 = "assigned_android = \"agent-7\"\n" ++
        "assigned-until_android = 2026-11-17T02:00:00Z\n";
    const takeover = try verdict(&s, &remote, held, try mobileGoogle(&s, by_7));
    try testing.expectEqual(@as(u8, 1), takeover.code);
    try sandbox.expectContains(takeover.stderr, "takes it on android from agent-3 until " ++
        "2026-11-17T05:00:00Z");
    const whole = "assigned = \"agent-7\"\nassigned-until = 2026-11-17T02:00:00Z\n" ++ android_by_3;
    const kept_off = try verdict(&s, &remote, held, try mobileGoogle(&s, whole));
    try testing.expectEqual(@as(u8, 1), kept_off.code);
    try sandbox.expectContains(kept_off.stderr, "claims it while § 1.2 Google is held by " ++
        "agent-3 on android until 2026-11-17T05:00:00Z");
    // A claim on another platform is not kept off.
    const both = try mobileGoogle(&s, android_by_3 ++ ios_by_7);
    try testing.expectEqual(@as(u8, 0), (try verdict(&s, &remote, held, both)).code);
}

// specrail: verifies specs/cli/hook.spec.md § 1.4 Claims on platforms
test "a claim on a platform, added or renewed, needs a declared platform in the section's scope" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote,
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
        \\name    = "mobile"
        \\members = ["ios", "android"]
        \\
    );
    const free = "# § 1 Login\n```toml\nplatforms = [\"ios\"]\n```\n\nIt MUST log in.\n";
    const claimed = "# § 1 Login\n```toml\nplatforms = [\"ios\"]\nassigned_{s} = \"agent-7\"\n" ++
        "assigned-until_{s} = 2026-11-17T0{d}:00:00Z\n```\n\nIt MUST log in.\n";
    const cases = [_]struct { platform: []const u8, why: ?[]const u8 }{
        .{ .platform = "ios", .why = null },
        .{ .platform = "windows", .why = "on windows, which specrail.toml does not declare" },
        .{ .platform = "mobile", .why = "on mobile, a group" },
        .{ .platform = "android", .why = "on android, which is not in its scope" },
    };
    for (cases) |c| {
        const unclaimed = try fixture.commitSpec(&s, free);
        const until_1 = try arena.print(claimed, .{ c.platform, c.platform, 1 });
        const added = try verdict(&s, &remote, unclaimed, until_1);
        const held = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
        const until_2 = try arena.print(claimed, .{ c.platform, c.platform, 2 });
        const renewed = try verdict(&s, &remote, held, until_2);
        for ([_]Sandbox.Output{ added, renewed }) |o| if (c.why) |why| {
            try testing.expectEqual(@as(u8, 1), o.code);
            try sandbox.expectContains(o.stderr, why);
        } else {
            try testing.expectEqualStrings("", o.stderr);
            try testing.expectEqual(@as(u8, 0), o.code);
        };
    }
}

// specrail: verifies specs/cli/hook.spec.md § 3.4 The remote's configuration
test "pre-push judges a push by the specrail.toml of the remote's tip" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const base = try setUpMobile(&s, &remote);
    const ios = "assigned_ios = \"agent-7\"\nassigned-until_ios = 2026-11-17T02:00:00Z\n";
    const claim = try fixture.commitSpec(&s, try mobileGoogle(&s, ios));
    // The working tree's specrail.toml declares no platforms; the remote's
    // tip does, and the claim is valid there.
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const ok = try runPrePush(&s, "origin", claim, main_ref, base);
    try testing.expectEqualStrings("", ok.stderr);
    try testing.expectEqual(@as(u8, 0), ok.code);
    // A remote tip without a specrail.toml is not checked, as the server
    // does not check it.
    try s.git(&.{ "git", "reset", "-q", "--hard", base });
    try s.git(&.{ "git", "rm", "-q", "specrail.toml" });
    try s.commitAll("no project");
    try s.git(&.{ "git", "push", "-q", "origin", "HEAD:main" });
    const bare = try fixture.remoteTip(&remote);
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("src/t.zig", "// changed\n");
    try s.git(&.{ "git", "add", "src/t.zig" });
    try s.git(&.{ "git", "commit", "-q", "-m", "not a claim" });
    const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    const unchecked = try runPrePush(&s, "origin", head, main_ref, bare);
    try testing.expectEqual(@as(u8, 0), unchecked.code);
}

// specrail: verifies specs/cli/hook.spec.md § 3.1 Input
test "pre-push checks pushes to the claim remote's claim branch" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    const claimed = try googleHeldBy(&s, "agent-7", "2026-11-17T02:00:00Z");
    const claim = try fixture.commitSpec(&s, claimed);
    try s.write("src/t.zig", "// changed\n");
    try s.commitAll("not a claim");
    const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    // To main on origin, the claim branch on the claim remote, the
    // server's checks apply.
    const ok = try runPrePush(&s, "origin", claim, main_ref, base);
    try testing.expectEqual(@as(u8, 0), ok.code);
    const bad = try runPrePush(&s, "origin", head, main_ref, base);
    try testing.expectEqual(@as(u8, 1), bad.code);
    try sandbox.expectContains(bad.stderr, "rejecting the push to refs/heads/main: commit");
    // To another remote, or to another branch, they do not.
    const other = try runPrePush(&s, "upstream", head, main_ref, base);
    try testing.expectEqual(@as(u8, 0), other.code);
    const branch = try runPrePush(&s, "origin", head, "refs/heads/feature", base);
    try testing.expectEqual(@as(u8, 0), branch.code);
}

// specrail: verifies specs/cli/hook.spec.md § 3.2 Unknown remote tip
test "pre-push refuses a push over a remote tip this repository lacks, and says to fetch" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\n");
    const base = try fixture.remoteTip(&remote);
    const claimed = try googleHeldBy(&s, "agent-7", "2026-11-17T02:00:00Z");
    const claim = try fixture.commitSpec(&s, claimed);
    // The claim commit itself is valid, over the tip this repository has.
    const known = try runPrePush(&s, "origin", claim, main_ref, base);
    try testing.expectEqual(@as(u8, 0), known.code);
    const unknown = "1234567890abcdef1234567890abcdef12345678";
    const stale = try runPrePush(&s, "origin", claim, main_ref, unknown);
    try testing.expectEqual(@as(u8, 1), stale.code);
    try sandbox.expectContains(stale.stderr, "the remote's tip, 1234567890ab, is not in " ++
        "this repository; fetch first");
}

/// Makes `s` a repository whose project is in `tools/`, with nothing at its
/// top but a README, and pushes it to the bare repository `r.git` in
/// `remote`.
fn nestedProject(s: *Sandbox, remote: *Sandbox) !void {
    try remote.git(&.{ "git", "init", "-q", "--bare", "-b", "main", "r.git" });
    try s.write("tools/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("tools/specs/a.spec.md", fixture.login);
    try s.write("tools/src/t.zig", "// specrail: verifies specs/a.spec.md § 1.2 Google\n");
    try s.write("README.md", "The project is in tools/.\n");
    try s.commitAll("init");
    const url = try std.Io.Dir.path.join(s.arena_state.allocator(), &.{ remote.root, "r.git" });
    try s.git(&.{ "git", "remote", "add", "origin", url });
    try s.git(&.{ "git", "push", "-q", "origin", "main" });
}

/// Commits a claim on § 1.2 Google in the nested project, and then a change
/// to a test, and returns both commits.
fn nestedCommits(s: *Sandbox) !struct { []const u8, []const u8 } {
    try s.write("tools/specs/a.spec.md", try googleHeldBy(s, "agent-7", "2026-11-17T02:00:00Z"));
    try s.commitAll("claim");
    const claim = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    try s.write("tools/src/t.zig", "// changed\n");
    try s.commitAll("not a claim");
    const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    try offer(s, "nested");
    return .{ claim, head };
}

// specrail: verifies specs/cli/hook.spec.md § 2.6 Project directory
test "with --project, pre-receive reads the project from that directory" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try nestedProject(&s, &remote);
    const base = try fixture.remoteTip(&remote);
    const claim, const head = try nestedCommits(&s);
    const run_in = struct {
        fn hook(r: *Sandbox, args: []const []const u8, lines: []const u8) !Sandbox.Output {
            return r.runIn("r.git", args, .{ .stdin = lines });
        }
    }.hook;
    const plain = [_][]const u8{ "hook", "pre-receive" };
    const nested = [_][]const u8{ "hook", "pre-receive", "--project", "tools" };
    // Without --project, nothing at the top says the repository has claims.
    const unmanaged = try run_in(&remote, &plain, try update(&s, base, head, main_ref));
    try testing.expectEqual(@as(u8, 0), unmanaged.code);
    const claimed = try run_in(&remote, &nested, try update(&s, base, claim, main_ref));
    try testing.expectEqual(@as(u8, 0), claimed.code);
    const mixed = try run_in(&remote, &nested, try update(&s, base, head, main_ref));
    try testing.expectEqual(@as(u8, 1), mixed.code);
    try sandbox.expectContains(mixed.stderr, "changes tools/src/t.zig, which is not a spec file");
    for ([_][]const u8{ "../tools", "/tools" }) |dir| {
        const args = [_][]const u8{ "hook", "pre-receive", "--project", dir };
        try testing.expectEqual(@as(u8, 2), (try run_in(&remote, &args, "")).code);
    }
}

// specrail: verifies specs/cli/hook.spec.md § 2.6 Project directory
test "with --project, the specrail.toml and spec root at the top of the repository do not count" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    // At the top, specrail.toml has another claim branch and spec root than
    // in tools/, and there is a directory with the name of each spec root.
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\nclaim_branch = \"claims\"\n");
    const free = "# § 1 One\n\nIt MUST work.\n";
    try s.write("docs/a.spec.md", free);
    try s.write("tools/specrail.toml", "spec_root = \"docs\"\nclaim_branch = \"main\"\n");
    try s.write("tools/docs/a.spec.md", free);
    try s.write("tools/specs/a.spec.md", free);
    try s.write("specs/a.spec.md", free);
    try s.commitAll("a project in tools");
    const base = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    const claimed = "# § 1 One\n```toml\nassigned = \"agent-7\"\n" ++
        "assigned-until = 2026-11-17T02:00:00Z\n```\n\nIt MUST work.\n";
    const cases = [_]struct { path: []const u8, code: u8 }{
        .{ .path = "tools/docs/a.spec.md", .code = 0 },
        .{ .path = "tools/specs/a.spec.md", .code = 1 },
        .{ .path = "docs/a.spec.md", .code = 1 },
        .{ .path = "specs/a.spec.md", .code = 1 },
    };
    for (cases) |c| {
        try s.git(&.{ "git", "reset", "-q", "--hard", base });
        try s.write(c.path, claimed);
        try s.commitAll("claim");
        try offer(&s, "candidate");
        const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
        const args = [_][]const u8{ "hook", "pre-receive", "--project", "tools" };
        const lines = try update(&s, base, head, "refs/heads/main");
        const o = try remote.runIn("r.git", &args, .{ .stdin = lines });
        try testing.expectEqual(c.code, o.code);
        if (c.code == 0) continue;
        const why = "changes {s}, which is not a spec file\n";
        try sandbox.expectContains(o.stderr, try s.arena_state.allocator().print(why, .{c.path}));
    }
}

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "on Windows, --project takes a directory written with a backslash" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try nestedProject(&s, &remote);
    const base = try fixture.remoteTip(&remote);
    _, const head = try nestedCommits(&s);
    // A shell completes a directory's name with a separator after it.
    const args = [_][]const u8{ "hook", "pre-receive", "--project", "tools\\" };
    const lines = try update(&s, base, head, main_ref);
    const o = try remote.runIn("r.git", &args, .{ .stdin = lines, .backslash_paths = true });
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "changes tools/src/t.zig, which is not a spec file");
}

// specrail: verifies specs/cli/hook.spec.md § 3.3 Project directory
test "with --project, pre-push uses the project in that directory" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try nestedProject(&s, &remote);
    const base = try fixture.remoteTip(&remote);
    const claim, const head = try nestedCommits(&s);
    const arena = s.arena_state.allocator();
    const of_claim = try arena.print("refs/heads/main {s} refs/heads/main {s}\n", .{ claim, base });
    const of_head = try arena.print("refs/heads/main {s} refs/heads/main {s}\n", .{ head, base });
    const plain = [_][]const u8{ "hook", "pre-push", "origin", "url" };
    const nested = [_][]const u8{ "hook", "pre-push", "origin", "url", "--project=tools" };
    // From the top of the working tree, the search finds no project.
    const lost = try s.runIn("", &plain, .{ .stdin = of_claim });
    try testing.expectEqual(@as(u8, 2), lost.code);
    try testing.expectEqual(@as(u8, 0), (try s.runIn("", &nested, .{ .stdin = of_claim })).code);
    const refused = try s.runIn("", &nested, .{ .stdin = of_head });
    try testing.expectEqual(@as(u8, 1), refused.code);
    try sandbox.expectContains(refused.stderr, "changes tools/src/t.zig, which is not a spec file");
    const empty = [_][]const u8{ "hook", "pre-push", "origin", "url", "--project", "tools/src" };
    try testing.expectEqual(@as(u8, 2), (try s.runIn("", &empty, .{ .stdin = of_claim })).code);
}
