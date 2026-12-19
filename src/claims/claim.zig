//! `specrail claim` and `specrail release`: taking a section for a limited
//! time, and giving it up, by pushing a commit that changes only the
//! section's `assigned` and `assigned-until` straight to the claim branch.
//! The commit is built on the fetched tip of that branch with git's plumbing,
//! so the working tree, the index and the current branch stay as they are.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const claims = @import("claims.zig");
const cli = @import("../cli.zig");
const config = @import("../config.zig");
const date = @import("../spec/date.zig");
const diag = @import("../diag.zig");
const files = @import("../files.zig");
const git = @import("../git.zig");
const platforms = @import("../spec/platforms.zig");
const project = @import("../project.zig");
const refs = @import("../spec/refs.zig");
const spec = @import("../spec/spec.zig");

/// Help text for `specrail claim --help`.
pub const claim_usage =
    \\Usage: specrail claim <section> --for <duration> [--as <name>]
    \\
    \\Take a section for a limited time, so that agents working in parallel do
    \\not build the same thing twice. claim pushes a commit to the claim branch
    \\that sets the section's assigned and assigned-until, and prints that
    \\commit's id and the claim's expiry. Start your work branch from that
    \\commit, and remove the claim in the change that finishes the work.
    \\
    \\  specrail claim 'specs/auth/login.spec.md § 1.2 Google' --for 2h --as agent-7
    \\
    \\Claiming again before the claim expires renews it. With --platform, the claim
    \\is on that platform of the section alone, set in assigned_<platform> and
    \\assigned-until_<platform>; claims on other platforms do not keep it off.
    \\
    \\Options:
    \\  --for <duration>    How long the claim lasts: minutes or hours, such as 90m or 2h
    \\  --platform <name>   Claim the section on this platform alone
    \\  --as <name>         Who claims; by default, the SPECRAIL_ASSIGNEE environment variable
    \\  --help              Show this help
    \\
;

/// Help text for `specrail release --help`.
pub const release_usage =
    \\Usage: specrail release <section> [--as <name>]
    \\
    \\Give up a claim before it expires, by pushing a commit to the claim branch
    \\that removes the section's assigned and assigned-until. Finished work
    \\removes its claim in the change that finishes it instead. Without
    \\--platform, release gives up every claim you hold on the section, on any
    \\platform.
    \\
    \\Options:
    \\  --platform <name>   Give up only the claim on this platform
    \\  --as <name>         Who holds the claim; by default, the SPECRAIL_ASSIGNEE environment variable
    \\  --help              Show this help
    \\
;

/// Which of the two commands runs.
pub const Command = enum { claim, release };

/// How many times claim fetches, commits and pushes before it gives up on a
/// claim branch that keeps moving.
const attempts_max = 5;

/// What the command line asked for.
const Request = struct {
    section: []const u8 = "",
    duration: ?[]const u8 = null,
    assignee: ?[]const u8 = null,
    platform: ?[]const u8 = null,
};

/// Reads the arguments; null once a usage error has been reported.
fn parse(ctx: *cli.Ctx, command: Command, args: []const []const u8) cli.Error!?Request {
    const name = @tagName(command);
    var r: Request = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!std.mem.startsWith(u8, a, "--")) {
            if (r.section.len > 0) {
                _ = try cli.usageError(ctx, name, "{s} takes one section", .{name});
                return null;
            }
            r.section = a;
            continue;
        }
        const eq = std.mem.findScalar(u8, a, '=');
        const option = a[0 .. eq orelse a.len];
        const as = std.mem.eql(u8, option, "--as");
        const for_ = command == .claim and std.mem.eql(u8, option, "--for");
        const on = std.mem.eql(u8, option, "--platform");
        if (!as and !for_ and !on) {
            _ = try cli.usageError(ctx, name, "unknown option '{s}'", .{a});
            return null;
        }
        const value = if (eq) |at| a[at + 1 ..] else if (i + 1 < args.len) next: {
            i += 1;
            break :next args[i];
        } else {
            _ = try cli.usageError(ctx, name, "{s} takes a value", .{option});
            return null;
        };
        if (as) {
            r.assignee = value;
        } else if (on) {
            r.platform = value;
        } else r.duration = value;
    }
    if (r.section.len == 0) {
        _ = try cli.usageError(ctx, name, "{s} takes a section in reference form", .{name});
        return null;
    }
    if (command == .claim and r.duration == null) {
        _ = try cli.usageError(ctx, name, "claim takes --for <duration>, such as --for 2h", .{});
        return null;
    }
    return r;
}

/// The seconds in a duration such as `90m` or `2h`: a positive whole number
/// of minutes or hours. Null when `text` is not one.
fn parseDuration(text: []const u8) ?i64 {
    if (text.len < 2 or text.len > 7) return null;
    const unit: i64 = switch (text[text.len - 1]) {
        'h' => 3600,
        'm' => 60,
        else => return null,
    };
    const number = text[0 .. text.len - 1];
    for (number) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    const n = std.fmt.parseInt(i64, number, 10) catch return null;
    if (n == 0) return null;
    return n * unit;
}

/// Why a step stopped the command, with its exit status kept in
/// `Claimer.status`.
const Error = cli.Error || error{Stopped};

/// How one attempt to claim or release ended.
const Attempt = enum {
    /// The commit is pushed, or there was nothing to push.
    done,
    /// The claim branch moved before the push landed; try again.
    lost,
};

/// The commit an attempt makes: the spec file's new content and the message.
const Change = struct {
    content: []const u8,
    subject: []const u8,
    body: []const u8,
    /// The claim's expiry, printed after the commit's id; empty for release.
    until: []const u8 = "",
};

/// One run of claim or release.
const Claimer = struct {
    ctx: *cli.Ctx,
    command: Command,
    settings: project.Settings,
    form: refs.Form,
    assignee: []const u8,
    /// How long a claim lasts, in seconds; null for release.
    seconds: ?i64,
    /// The platform the command is on alone; null for the whole section.
    platform: claims.Target = null,
    /// The project root's place in the repository, such as `tools/`, or "".
    prefix: []const u8 = "",
    status: u8 = 0,

    fn stop(c: *Claimer, status: u8, comptime format: []const u8, args: anytype) Error {
        c.ctx.stderr.print("specrail: " ++ format ++ "\n", args) catch |err| return err;
        c.status = status;
        return error.Stopped;
    }

    fn runGit(c: *Claimer, args: []const []const u8) Allocator.Error!git.Output {
        return git.run(c.ctx, c.settings.root, args, null);
    }

    /// Runs git, and stops with status 2 when it fails.
    fn runGitOk(
        c: *Claimer,
        args: []const []const u8,
        env: ?*const std.process.Environ.Map,
    ) Error!git.Output {
        const o = try git.run(c.ctx, c.settings.root, args, env);
        if (!o.success) return c.stop(2, "git {s} failed: {s}", .{ args[0], o.reason() });
        return o;
    }

    fn name(c: *const Claimer) Allocator.Error![]const u8 {
        const f = c.form;
        const parts = .{ f.path, refs.section_sign, f.number, f.title };
        return c.ctx.arena.print("{s} {s} {s} {s}", parts);
    }

    /// Fetches the claim branch, and returns the id of its tip.
    fn fetch(c: *Claimer) Error![]const u8 {
        const cfg = c.settings.config;
        const branch = try c.ctx.arena.print("refs/heads/{s}", .{cfg.claim_branch});
        const f = try c.runGit(&.{ "fetch", "--quiet", "--no-tags", cfg.claim_remote, branch });
        if (!f.success) {
            const msg = "cannot fetch {s} from {s}: {s}";
            return c.stop(2, msg, .{ cfg.claim_branch, cfg.claim_remote, f.reason() });
        }
        return (try c.runGitOk(&.{ "rev-parse", "--verify", "FETCH_HEAD^{commit}" }, null)).text();
    }

    /// Fetches, checks, commits and pushes once.
    fn attempt(c: *Claimer) Error!Attempt {
        const arena = c.ctx.arena;
        const cfg = c.settings.config;
        const tip = try c.fetch();
        const tree_path = try std.mem.concat(arena, u8, &.{ c.prefix, c.form.path });
        const listed = (try c.runGitOk(&.{ "ls-tree", tip, "--", tree_path }, null)).text();
        if (listed.len == 0) {
            const msg = "dangling section: {s} on {s} has no spec file {s}";
            return c.stop(1, msg, .{ cfg.claim_branch, cfg.claim_remote, c.form.path });
        }
        const mode = listed[0 .. std.mem.findScalar(u8, listed, ' ') orelse listed.len];
        const object = try arena.print("{s}:{s}", .{ tip, tree_path });
        const content = (try c.runGitOk(&.{ "cat-file", "blob", object }, null)).stdout;
        var found: diag.List = .empty;
        defer found.deinit(arena);
        const file = try spec.parse(arena, c.form.path, content, cfg.markdown_flavor, &found);
        if (file.broken or file.duplicate) return c.refuse(found.items);
        const index = try c.find(&file);
        if (c.platform) |p| try c.inScope(tip, &file, index, p);
        const change = (try c.plan(&file, content, index)) orelse return .done;
        const commit = try c.makeCommit(tip, tree_path, mode, change);
        return c.push(commit, change);
    }

    /// Reports the errors that keep the spec file from being rewritten, and
    /// stops with status 1.
    fn refuse(c: *Claimer, found: []diag.Diagnostic) Error {
        const intro = "specrail: {s} has errors that keep {s} from rewriting it:\n";
        c.ctx.stderr.print(intro, .{ c.form.path, @tagName(c.command) }) catch |err| return err;
        diag.sort(found);
        for (found) |d| {
            if (d.severity != .err) continue;
            diag.write(c.ctx.stderr, d, c.ctx.color_stderr) catch |err| return err;
        }
        c.status = 1;
        return error.Stopped;
    }

    /// Stops with status 1 unless `p` is a platform that the `specrail.toml`
    /// of `tip` declares, and in the scope of the section at `index` of
    /// `file`, read from `tip`.
    fn inScope(
        c: *Claimer,
        tip: []const u8,
        file: *const spec.SpecFile,
        index: usize,
        p: []const u8,
    ) Error!void {
        const arena = c.ctx.arena;
        const dir = std.mem.trimEnd(u8, c.prefix, "/");
        const cfg = switch (try project.configAt(c.ctx, c.settings.root, tip, dir)) {
            .ok => |cfg| cfg,
            .absent => return c.stop(2, "the claim branch has no {s}", .{config.file_name}),
            .err => |msg| return c.stop(2, "{s}", .{msg}),
        };
        var found: diag.List = .empty;
        defer found.deinit(arena);
        const scopes = try platforms.resolve(arena, file, cfg.platforms, &found);
        const rules: claims.Rules = .{ .now = c.ctx.now, .platforms = cfg.platforms };
        const at: claims.At = .{
            .file = file,
            .index = index,
            .target = p,
            .scope = scopes[index],
        };
        const why = (try claims.outOfScope(arena, at, p, rules)) orelse return;
        return c.stop(1, "{s}: {s}", .{ try c.name(), why });
    }

    /// The index of the section the command names, which must match a
    /// heading exactly.
    fn find(c: *Claimer, file: *const spec.SpecFile) Error!usize {
        const f = c.form;
        for (file.sections, 0..) |s, i| {
            const same_number = std.mem.eql(u8, s.number, f.number);
            if (same_number and std.mem.eql(u8, s.title, f.title)) return i;
        }
        for (file.sections, 0..) |s, i| {
            const same_number = std.mem.eql(u8, s.number, f.number);
            // As check does: a title under another parent is another section.
            const same_title = std.mem.eql(u8, s.title, f.title) and
                spec.underParentOf(file.sections, i, f.number);
            if (!same_number and !same_title) continue;
            const msg = "stale section § {s} {s}: {s} has § {s} {s}";
            return c.stop(1, msg, .{ f.number, f.title, f.path, s.number, s.title });
        }
        const missing = try spec.missingSection(c.ctx.arena, f.path, f.number, f.title);
        return c.stop(1, "dangling section: {s}", .{missing});
    }

    /// The change to commit; null when there is nothing to do, as when
    /// releasing a section that has no claim.
    fn plan(
        c: *Claimer,
        file: *const spec.SpecFile,
        content: []const u8,
        index: usize,
    ) Error!?Change {
        const arena = c.ctx.arena;
        const section = try c.name();
        const on = if (c.platform) |p| try arena.print(" --platform {s}", .{p}) else "";
        switch (c.command) {
            .claim => {
                const by: claims.ClaimBy = .{ .assignee = c.assignee, .target = c.platform };
                if (claims.conflict(file, index, by, c.ctx.now)) |x| {
                    const s = file.sections[x.index];
                    const held = try x.describe(arena);
                    return c.stop(1, "§ {s} {s} is held by {s}", .{ s.number, s.title, held });
                }
                var buf: [20]u8 = undefined;
                const expiry = date.formatDateTime(&buf, c.ctx.now + c.seconds.?);
                const until = try arena.dupe(u8, expiry);
                const claim: claims.Claim = .{
                    .assignee = c.assignee,
                    .until = until,
                    .platform = c.platform,
                };
                const edit: claims.Edit = .{ .claim = claim };
                const new = (try claims.withClaim(arena, file, content, index, edit)) orelse
                    return c.stop(1, "the metadata block of {s} cannot be read", .{section});
                const where = if (c.platform) |p| try arena.print(" on {s}", .{p}) else "";
                return .{
                    .content = new,
                    .subject = try arena.print("specrail claim {s}{s}", .{ section, on }),
                    .body = try arena.print("{s} holds it{s} until {s}.", .{
                        c.assignee,
                        where,
                        until,
                    }),
                    .until = until,
                };
            },
            .release => {
                const released = (try c.releasable(file.sections[index], section)) orelse
                    return null;
                const edit: claims.Edit = .{ .release = released };
                const new = (try claims.withClaim(arena, file, content, index, edit)) orelse
                    return c.stop(1, "the metadata block of {s} cannot be read", .{section});
                return .{
                    .content = new,
                    .subject = try arena.print("specrail release {s}{s}", .{ section, on }),
                    .body = try arena.print("{s} gives it up.", .{c.assignee}),
                };
            },
        }
    }

    /// What release takes out of the section `s`, named `section`: the claim
    /// on its platform, or without one, every claim the assignee holds on
    /// it. Null, once said, when there is none; stops with status 1 when
    /// only someone else holds one.
    fn releasable(c: *Claimer, s: spec.Section, section: []const u8) Error!?[]const claims.Target {
        const arena = c.ctx.arena;
        var targets: std.ArrayList(claims.Target) = .empty;
        errdefer targets.deinit(arena);
        try targets.append(arena, c.platform);
        if (c.platform == null) {
            if (s.metadata) |m| for (m.platform_keys) |k| {
                if (k.base == .assigned) try targets.append(arena, k.platform);
            };
        }
        var mine: std.ArrayList(claims.Target) = .empty;
        errdefer mine.deinit(arena);
        var other: ?claims.Held = null;
        for (targets.items) |t| {
            const hold = claims.holdOf(s, t) orelse continue;
            if (std.mem.eql(u8, hold.assignee, c.assignee)) {
                try mine.append(arena, t);
            } else if (other == null) other = .{ .target = t, .hold = hold };
        }
        if (mine.items.len > 0) return try mine.toOwnedSlice(arena);
        const held = other orelse {
            const on = if (c.platform) |p| try arena.print(" on {s}", .{p}) else "";
            const msg = "specrail: {s} has no claim{s}; nothing to release\n";
            try c.ctx.stderr.print(msg, .{ section, on });
            return null;
        };
        const x: claims.Conflict = .{ .index = 0, .held = held };
        const msg = "{s} is held by {s}, not by {s}";
        return c.stop(1, msg, .{ section, try x.describe(arena), c.assignee });
    }

    /// Commits `change` on top of `tip`, without touching the working tree,
    /// the index or any branch, and returns the commit's id.
    fn makeCommit(
        c: *Claimer,
        tip: []const u8,
        tree_path: []const u8,
        mode: []const u8,
        change: Change,
    ) Error![]const u8 {
        const arena = c.ctx.arena;
        const git_dir = (try c.runGitOk(&.{ "rev-parse", "--absolute-git-dir" }, null)).text();
        const stamp = std.Io.Timestamp.now(c.ctx.io, .real).nanoseconds;
        const blob_path = try arena.print("{s}/specrail-{d}.blob", .{ git_dir, stamp });
        const index_path = try arena.print("{s}/specrail-{d}.index", .{ git_dir, stamp });
        const made = c.build(.{
            .tip = tip,
            .tree_path = tree_path,
            .mode = mode,
            .change = change,
            .blob_path = blob_path,
            .index_path = index_path,
        });
        try c.removeTemporary(blob_path);
        try c.removeTemporary(index_path);
        return made;
    }

    /// What a claim commit is made from.
    const Parts = struct {
        tip: []const u8,
        tree_path: []const u8,
        mode: []const u8,
        change: Change,
        /// Temporary files for the new content and for an index.
        blob_path: []const u8,
        index_path: []const u8,
    };

    fn build(c: *Claimer, p: Parts) Error![]const u8 {
        const arena = c.ctx.arena;
        const tip = p.tip;
        const change = p.change;
        const blob_path = p.blob_path;
        const blob_file: Io.Dir.WriteFileOptions = .{
            .sub_path = blob_path,
            .data = change.content,
        };
        Io.Dir.cwd().writeFile(c.ctx.io, blob_file) catch |err| {
            return c.stop(2, "cannot write {s}: {s}", .{ blob_path, @errorName(err) });
        };
        const hash_args = [_][]const u8{ "hash-object", "-w", "--no-filters", blob_path };
        const blob = (try c.runGitOk(&hash_args, null)).text();
        // A temporary index, so that the repository's own stays as it is.
        const env = try git.withVariable(c.ctx, "GIT_INDEX_FILE", p.index_path);
        _ = try c.runGitOk(&.{ "read-tree", tip }, env);
        const entry = try arena.print("{s},{s},{s}", .{ p.mode, blob, p.tree_path });
        _ = try c.runGitOk(&.{ "update-index", "--cacheinfo", entry }, env);
        const tree = (try c.runGitOk(&.{"write-tree"}, env)).text();
        // Unlike git commit, commit-tree signs only when told to, so it is told
        // to when commit.gpgsign is set.
        const sign = try c.runGit(&.{ "config", "--type=bool", "--get", "commit.gpgsign" });
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(arena);
        try args.appendSlice(arena, &.{ "commit-tree", tree, "-p", tip });
        if (sign.success and std.mem.eql(u8, sign.text(), "true")) try args.append(arena, "-S");
        try args.appendSlice(arena, &.{ "-m", change.subject, "-m", change.body });
        return (try c.runGitOk(args.items, null)).text();
    }

    fn removeTemporary(c: *Claimer, path: []const u8) Error!void {
        Io.Dir.cwd().deleteFile(c.ctx.io, path) catch |err| {
            if (err != error.FileNotFound) {
                const msg = "specrail: cannot remove {s}: {s}\n";
                try c.ctx.stderr.print(msg, .{ path, @errorName(err) });
            }
        };
    }

    /// Pushes `commit` to the claim branch. A push that loses a race with
    /// another is reported as lost, so that the caller tries again.
    fn push(c: *Claimer, commit: []const u8, change: Change) Error!Attempt {
        const cfg = c.settings.config;
        const refspec = try c.ctx.arena.print("{s}:refs/heads/{s}", .{ commit, cfg.claim_branch });
        const o = try c.runGit(&.{ "push", "--porcelain", cfg.claim_remote, refspec });
        if (o.success) {
            if (change.until.len > 0) {
                try c.ctx.stdout.print("{s} {s}\n", .{ commit, change.until });
            } else {
                try c.ctx.stdout.print("{s}\n", .{commit});
            }
            return .done;
        }
        if (lostRace(o.stdout) or lostRace(o.stderr)) return .lost;
        const msg = "cannot push to {s} on {s}: {s}";
        return c.stop(2, msg, .{ cfg.claim_branch, cfg.claim_remote, o.reason() });
    }

    /// Runs the attempts, and returns the exit status.
    fn run(c: *Claimer) cli.Error!u8 {
        c.prepare() catch |err| return c.statusOf(err);
        for (0..attempts_max) |_| {
            const outcome = c.attempt() catch |err| return c.statusOf(err);
            if (outcome == .done) return 0;
        }
        const cfg = c.settings.config;
        const msg = "specrail: gave up after {d} attempts: {s} on {s} kept moving\n";
        try c.ctx.stderr.print(msg, .{ attempts_max, cfg.claim_branch, cfg.claim_remote });
        return 1;
    }

    fn prepare(c: *Claimer) Error!void {
        c.prefix = (try c.runGitOk(&.{ "rev-parse", "--show-prefix" }, null)).text();
    }

    fn statusOf(c: *const Claimer, err: Error) cli.Error!u8 {
        switch (err) {
            error.Stopped => return c.status,
            else => |other| return other,
        }
    }
};

/// Whether what `git push` printed shows that the claim branch moved before
/// the push landed: rejected as not a fast-forward, or refused by the remote
/// because the ref was no longer where the push expected it. A hook that
/// refuses the push is not a race.
fn lostRace(output: []const u8) bool {
    const moved = [_][]const u8{
        "[rejected]", "cannot lock ref", "failed to update ref", "stale info", "fetch first",
    };
    for (moved) |m| {
        if (std.mem.find(u8, output, m) != null) return true;
    }
    return false;
}

/// Runs `specrail claim` or `specrail release` and returns its exit status.
pub fn run(ctx: *cli.Ctx, command: Command, args: []const []const u8) cli.Error!u8 {
    const name = @tagName(command);
    const r = (try parse(ctx, command, args)) orelse return 2;
    const assignee = r.assignee orelse ctx.assignee orelse "";
    if (assignee.len == 0) {
        const msg = "say who claims: give --as <name> or set SPECRAIL_ASSIGNEE";
        return cli.usageError(ctx, name, msg, .{});
    }
    const settings = (try project.openConfig(ctx)) orelse return 2;
    var seconds: ?i64 = null;
    if (command == .claim) {
        seconds = parseDuration(r.duration.?) orelse {
            const msg = "'{s}' is not a duration: give whole minutes or hours, such as 90m or 2h";
            return cli.usageError(ctx, name, msg, .{r.duration.?});
        };
        if (settings.config.claim_max_hours) |max| {
            if (seconds.? > max * 3600) {
                const msg = "specrail: claims last at most {d} hours here (claim_max_hours)\n";
                try ctx.stderr.print(msg, .{max});
                return 2;
            }
        }
    }
    var form = switch (refs.parseArgument(r.section, .required)) {
        .ok => |f| f,
        .err => |msg| {
            const what = "'{s}' is not a section: {s}";
            return cli.usageError(ctx, name, what, .{ r.section, msg });
        },
    };
    const root = settings.config.spec_root;
    const path = config.normalizeDir(try cli.argumentPath(ctx, form.path)) orelse "";
    if (path.len == 0 or !files.isUnder(path, root) or std.mem.eql(u8, path, root)) {
        return cli.usageError(ctx, name, "'{s}' is not a path below the spec root", .{form.path});
    }
    form.path = path;
    var c: Claimer = .{
        .ctx = ctx,
        .command = command,
        .settings = settings,
        .form = form,
        .assignee = assignee,
        .seconds = seconds,
        .platform = r.platform,
    };
    return c.run();
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

const Sandbox = sandbox.Sandbox;
const fixture = claims.fixture;

const google = "specs/a.spec.md § 1.2 Google";
const password = "specs/a.spec.md § 1.1 Password";
const config_toml = "spec_root = \"specs\"\n";

fn runClaim(s: *Sandbox, args: []const []const u8, assignee: ?[]const u8) !Sandbox.Output {
    return s.runIn("", args, .{ .assignee = assignee });
}

/// Runs claim or release as agent-7, and expects it to succeed.
fn succeed(s: *Sandbox, args: []const []const u8) !void {
    const o = try runClaim(s, args, "agent-7");
    if (o.code != 0) std.debug.print("{s}", .{o.stderr});
    try testing.expectEqual(@as(u8, 0), o.code);
}

/// Claims `section` for two hours as agent-7.
fn claimTwoHours(s: *Sandbox, section: []const u8) !Sandbox.Output {
    return runClaim(s, &.{ "claim", section, "--for", "2h" }, "agent-7");
}

const planned_line = "status = \"planned\"\n";

/// The fixture's spec with a claim on § 1.2 Google.
fn googleClaimed(arena: Allocator, assignee: []const u8, until: []const u8) ![]const u8 {
    const block = try arena.print(
        "## § 1.2 Google\n```toml\nassigned       = \"{s}\"\nassigned-until = {s}\n```\n",
        .{ assignee, until },
    );
    return std.mem.replaceOwned(u8, arena, fixture.login, "## § 1.2 Google\n", block);
}

/// Pushes the spec with `content` to the remote's main.
fn pushSpec(s: *Sandbox, content: []const u8) !void {
    _ = try fixture.commitSpec(s, content);
    try s.git(&.{ "git", "push", "-q", "origin", "HEAD:main" });
}

/// Moves the remote's main on by a commit that this repository has never
/// seen, as another agent's push would, and returns its id.
fn moveRemoteOn(remote: *Sandbox) ![]const u8 {
    const args = [_][]const u8{
        "-c",          "user.name=Other", "-c", "user.email=other@example.invalid",
        "commit-tree", "main^{tree}",     "-p", "main",
        "-m",          "elsewhere",
    };
    const commit = try fixture.remoteGit(remote, &args);
    _ = try fixture.remoteGit(remote, &.{ "update-ref", "refs/heads/main", commit });
    return commit;
}

// specrail: verifies specs/cli/claim.spec.md § 1.1 Claim commit
test "claim pushes a commit to the claim branch that sets only assigned and assigned-until" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    const base = try fixture.remoteTip(&remote);
    const before = try fixture.remoteSpec(&remote);
    // 2026-11-17T00:30:00Z, in seconds since the epoch.
    const now: i64 = 20774 * 86400 + 30 * 60;
    const args = [_][]const u8{ "claim", google, "--for", "2h" };
    const o = try s.runIn("", &args, .{ .assignee = "agent-7", .now = now });
    try testing.expectEqual(@as(u8, 0), o.code);
    // One commit, pushed to main on origin: the claim branch and the claim
    // remote, as specrail.toml names neither.
    const parent = try fixture.remoteGit(&remote, &.{ "rev-parse", "main^" });
    try testing.expectEqualStrings(base, parent);
    const diff_args = [_][]const u8{ "diff-tree", "--no-commit-id", "-r", "--name-only", "main" };
    const changed = try fixture.remoteGit(&remote, &diff_args);
    try testing.expectEqualStrings(fixture.path, changed);
    // The spec file as it was, with only a block added that sets § 1.2
    // Google's assigned to the claimant and its assigned-until to 00:30 plus
    // the two hours.
    const claimed = try std.mem.replaceOwned(u8, arena, before, "## § 1.2 Google\n",
        \\## § 1.2 Google
        \\```toml
        \\assigned       = "agent-7"
        \\assigned-until = 2026-11-17T02:30:00Z
        \\```
        \\
    );
    try testing.expectEqualStrings(claimed, try fixture.remoteSpec(&remote));
}

// specrail: verifies specs/cli/claim.spec.md § 1.4 Built on the remote branch
test "claim builds on the fetched tip, and leaves the working tree, index and branch alone" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    const base = try moveRemoteOn(&remote);
    // This repository has a commit of its own, not pushed, that retitles
    // § 1.2 Google, a change in its index, and another on top of it.
    const retitled = try std.mem.replaceOwned(u8, arena, fixture.login, "1.2 Google", "1.2 Gmail");
    const head = try fixture.commitSpec(&s, retitled);
    try s.write("src/t.zig", "// staged\n");
    try s.git(&.{ "git", "add", "src/t.zig" });
    try s.write("src/t.zig", "// work in progress\n");
    const branch = try s.gitOutput(&.{ "git", "symbolic-ref", "HEAD" });
    const index = try s.gitOutput(&.{ "git", "ls-files", "--stage" });
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    // The commit's parent is the fetched tip, and § 1.2 Google is read from
    // it, not from this repository's commit, which has no such section.
    const parent = try fixture.remoteGit(&remote, &.{ "rev-parse", "main^" });
    try testing.expectEqualStrings(base, parent);
    const claimed = try fixture.remoteSpec(&remote);
    const block = "## § 1.2 Google\n```toml\nassigned       = \"agent-7\"\n";
    try sandbox.expectContains(claimed, block);
    try testing.expect(std.mem.find(u8, claimed, "Gmail") == null);
    // The current branch, the index and the working tree are as they were.
    try testing.expectEqualStrings(branch, try s.gitOutput(&.{ "git", "symbolic-ref", "HEAD" }));
    try testing.expectEqualStrings(head, try s.gitOutput(&.{ "git", "rev-parse", "HEAD" }));
    try testing.expectEqualStrings(index, try s.gitOutput(&.{ "git", "ls-files", "--stage" }));
    try testing.expectEqualStrings("// work in progress\n", try s.read("src/t.zig"));
    try testing.expectEqualStrings(retitled, try s.read(fixture.path));
}

// specrail: verifies specs/cli/claim.spec.md § 1.10 Commit message
test "a claim commit's subject names the section in reference form, for git log --grep" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    // Written with %, which claim reads as §.
    try succeed(&s, &.{ "claim", "specs/a.spec.md % 1.2 Google", "--for", "2h" });
    const first = try fixture.remoteTip(&remote);
    const subject = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main" });
    try testing.expectEqualStrings("specrail claim specs/a.spec.md § 1.2 Google", subject);
    try succeed(&s, &.{ "claim", google, "--for", "3h" });
    const second = try fixture.remoteTip(&remote);
    try succeed(&s, &.{ "claim", password, "--for", "2h" });
    // A search with git log --grep finds both claims of § 1.2 Google, and
    // not the claim of § 1.1 Password.
    const grep = [_][]const u8{
        "log",
        "--fixed-strings",
        "--grep=specrail claim specs/a.spec.md § 1.2 Google",
        "--format=%H",
        "main",
    };
    const found = try fixture.remoteGit(&remote, &grep);
    try testing.expectEqualStrings(try arena.print("{s}\n{s}", .{ second, first }), found);
}

// specrail: verifies specs/cli/claim.spec.md § 1.2 Duration syntax
test "a claim lasts a whole number of minutes or hours" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    const base = try fixture.remoteTip(&remote);
    for ([_][]const u8{ "0h", "2d", "h", "-1h", "1.5h", "2", "+2h", "2 h" }) |d| {
        const o = try runClaim(&s, &.{ "claim", google, "--for", d }, "agent-7");
        try testing.expectEqual(@as(u8, 2), o.code);
    }
    try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
    const o = try runClaim(&s, &.{ "claim", google, "--for=90m" }, "agent-7");
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expect(std.mem.endsWith(u8, o.stdout, " 2026-11-17T01:30:00Z\n"));
}

// specrail: verifies specs/cli/claim.spec.md § 1.3 Claimant
test "the claimant comes from --as, or else from SPECRAIL_ASSIGNEE" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    const nobody = try runClaim(&s, &.{ "claim", google, "--for", "2h" }, null);
    try testing.expectEqual(@as(u8, 2), nobody.code);
    try sandbox.expectContains(nobody.stderr, "give --as <name> or set SPECRAIL_ASSIGNEE");
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    try sandbox.expectContains(try fixture.remoteSpec(&remote), "assigned       = \"agent-7\"");
    const as_args = [_][]const u8{ "claim", password, "--for", "2h", "--as", "agent-9" };
    const as = try runClaim(&s, &as_args, "agent-7");
    try testing.expectEqual(@as(u8, 0), as.code);
    try sandbox.expectContains(try fixture.remoteSpec(&remote), "assigned       = \"agent-9\"");
}

// specrail: verifies specs/cli/claim.spec.md § 1.12 Output
test "claim prints the pushed commit and its expiry to stdout, and each of its errors to stderr" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    // § 1.1 Password is held by another agent.
    const held = planned_line ++ "assigned = \"agent-3\"\n" ++
        "assigned-until = 2026-11-17T05:00:00Z\n";
    try pushSpec(&s, try std.mem.replaceOwned(u8, arena, fixture.login, planned_line, held));
    const Case = struct {
        args: []const []const u8,
        claimant: ?[]const u8,
        code: u8,
        says: []const u8,
    };
    const cases = [_]Case{
        .{
            .args = &.{ "claim", google, "--for", "2h" },
            .claimant = null,
            .code = 2,
            .says = "give --as <name> or set SPECRAIL_ASSIGNEE",
        },
        .{
            .args = &.{ "claim", google, "--for", "2d" },
            .claimant = "agent-7",
            .code = 2,
            .says = "'2d' is not a duration",
        },
        .{
            .args = &.{ "claim", "specs/a.spec.md § 1.2 Gogle", "--for", "2h" },
            .claimant = "agent-7",
            .code = 1,
            .says = "stale section § 1.2 Gogle",
        },
        .{
            .args = &.{ "claim", "specs/a.spec.md § 7 Nope", "--for", "2h" },
            .claimant = "agent-7",
            .code = 1,
            .says = "dangling section",
        },
        .{
            .args = &.{ "claim", password, "--for", "2h" },
            .claimant = "agent-7",
            .code = 1,
            .says = "§ 1.1 Password is held by agent-3 until 2026-11-17T05:00:00Z",
        },
    };
    for (cases) |c| {
        const o = try runClaim(&s, c.args, c.claimant);
        try testing.expectEqual(c.code, o.code);
        try sandbox.expectContains(o.stderr, c.says);
        try testing.expectEqualStrings("", o.stdout);
    }
    // A claim that succeeds prints one line to stdout, the commit it pushed
    // and when the claim expires, and nothing to stderr.
    const ok = try runClaim(&s, &.{ "claim", google, "--for", "2h" }, "agent-7");
    try testing.expectEqual(@as(u8, 0), ok.code);
    const pushed = try fixture.remoteTip(&remote);
    const line = try arena.print("{s} 2026-11-17T02:00:00Z\n", .{pushed});
    try testing.expectEqualStrings(line, ok.stdout);
    try testing.expectEqualStrings("", ok.stderr);
}

// specrail: verifies specs/cli/claim.spec.md § 1.5 Unknown section
test "a stale or dangling section changes nothing" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    const base = try fixture.remoteTip(&remote);
    const stale = try claimTwoHours(&s, "specs/a.spec.md § 1.2 Gogle");
    try testing.expectEqual(@as(u8, 1), stale.code);
    try sandbox.expectContains(stale.stderr, "stale section § 1.2 Gogle");
    try testing.expectEqualStrings("", stale.stdout);
    const dangling = try claimTwoHours(&s, "specs/a.spec.md § 7 Nope");
    try testing.expectEqual(@as(u8, 1), dangling.code);
    try sandbox.expectContains(dangling.stderr, "dangling section");
    // § 1.2 Google is not top-level, so not the § 2 it meant.
    const elsewhere = try claimTwoHours(&s, "specs/a.spec.md § 2 Google");
    try testing.expectEqual(@as(u8, 1), elsewhere.code);
    try sandbox.expectContains(elsewhere.stderr, "dangling section: specs/a.spec.md has no § 2 " ++
        "and no top-level section titled 'Google'");
    const drifted = try claimTwoHours(&s, "specs/a.spec.md § 1.7 Google");
    try testing.expectEqual(@as(u8, 1), drifted.code);
    try sandbox.expectContains(drifted.stderr, "stale section § 1.7 Google: specs/a.spec.md " ++
        "has § 1.2 Google");
    const missing = try claimTwoHours(&s, "specs/b.spec.md § 1 One");
    try testing.expectEqual(@as(u8, 1), missing.code);
    try sandbox.expectContains(missing.stderr, "has no spec file specs/b.spec.md");
    try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
}

// specrail: verifies specs/cli/claim.spec.md § 1.16 Unparseable files
test "claim changes nothing in a spec file with errors on the fetched tip, and prints them" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    const broken = [_]struct { spec: []const u8, says: []const u8 }{
        .{
            .spec = try std.mem.concat(arena, u8, &.{ fixture.login, "\n## § 1.2 Google\n" }),
            .says = "error: duplicate section § 1.2 Google",
        },
        .{
            .spec = try std.mem.replaceOwned(u8, arena, fixture.login, planned_line, "# why\n" ++
                planned_line),
            .says = "specs/a.spec.md:5:1: error: comments are not allowed in metadata blocks",
        },
    };
    for (broken) |b| {
        try pushSpec(&s, b.spec);
        const base = try fixture.remoteTip(&remote);
        const refused = try claimTwoHours(&s, password);
        try testing.expectEqual(@as(u8, 1), refused.code);
        try sandbox.expectContains(refused.stderr, "specrail: specs/a.spec.md has errors that " ++
            "keep claim from rewriting it:\n");
        try sandbox.expectContains(refused.stderr, b.says);
        try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
    }
}

// specrail: verifies specs/cli/claim.spec.md § 2.5 Unparseable files
test "release changes nothing in a spec file with errors on the fetched tip, and prints them" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    // The claim is on the remote's main; another commit there repeats a
    // section.
    try s.git(&.{ "git", "fetch", "-q", "origin" });
    try s.git(&.{ "git", "reset", "-q", "--hard", "origin/main" });
    const claimed = try s.read("specs/a.spec.md");
    const end = std.mem.count(u8, claimed, "\n");
    // A section repeated, a comment in a metadata block, and a heading that
    // skips a level, which leaves no section tree to build.
    const broken = [_]struct { spec: []const u8, says: []const u8 }{
        .{
            .spec = try std.mem.concat(arena, u8, &.{ claimed, "\n## § 1.2 Google\n" }),
            .says = try arena.print(
                "specs/a.spec.md:{d}:1: error: duplicate section § 1.2 Google; references " ++
                    "cannot tell the two apart [duplicate-section]\n",
                .{end + 2},
            ),
        },
        .{
            .spec = try std.mem.replaceOwned(u8, arena, claimed, planned_line, "# why\n" ++
                planned_line),
            .says = "specs/a.spec.md:5:1: error: comments are not allowed in metadata blocks",
        },
        .{
            .spec = try std.mem.concat(arena, u8, &.{ claimed, "\n#### § 1.2.1.1 Deep\n" }),
            .says = try arena.print(
                "specs/a.spec.md:{d}:1: error: heading jumps from level 2 to level 4",
                .{end + 2},
            ),
        },
    };
    for (broken) |b| {
        try pushSpec(&s, b.spec);
        const base = try fixture.remoteTip(&remote);
        const refused = try runClaim(&s, &.{ "release", google }, "agent-7");
        try testing.expectEqual(@as(u8, 1), refused.code);
        try testing.expect(std.mem.startsWith(u8, refused.stderr, "specrail: specs/a.spec.md " ++
            "has errors that keep release from rewriting it:\n"));
        try sandbox.expectContains(refused.stderr, b.says);
        try testing.expectEqualStrings("", refused.stdout);
        try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
    }
}

// specrail: verifies specs/cli/claim.spec.md § 1.6 Conflicting claims
test "a section held by someone else, or above or below one, cannot be claimed" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    const held = planned_line ++ "assigned = \"agent-3\"\n" ++
        "assigned-until = 2026-11-17T05:00:00Z\n";
    try pushSpec(&s, try std.mem.replaceOwned(u8, arena, fixture.login, planned_line, held));
    const same = try runClaim(&s, &.{ "claim", password, "--for", "2h" }, "agent-7");
    try testing.expectEqual(@as(u8, 1), same.code);
    const holder = "§ 1.1 Password is held by agent-3 until 2026-11-17T05:00:00Z";
    try sandbox.expectContains(same.stderr, holder);
    const above = try claimTwoHours(&s, "specs/a.spec.md § 1 Login");
    try testing.expectEqual(@as(u8, 1), above.code);
    const person = "# § 1 Login\n```toml\nassigned = \"Dana\"\n```\n";
    try pushSpec(&s, try std.mem.replaceOwned(u8, arena, fixture.login, "# § 1 Login\n", person));
    const below = try runClaim(&s, &.{ "claim", google, "--for", "2h" }, "agent-7");
    try testing.expectEqual(@as(u8, 1), below.code);
    try sandbox.expectContains(below.stderr, "held by Dana, with no expiry");
    const lapsed = planned_line ++ "assigned = \"agent-3\"\n" ++
        "assigned-until = 2026-11-16T23:00:00Z\n";
    try pushSpec(&s, try std.mem.replaceOwned(u8, arena, fixture.login, planned_line, lapsed));
    try succeed(&s, &.{ "claim", password, "--for", "2h" });
}

/// `content` with a metadata block of `keys` under `heading`.
fn withBlock(
    arena: Allocator,
    content: []const u8,
    heading: []const u8,
    keys: []const u8,
) ![]const u8 {
    const line = try arena.print("{s}\n", .{heading});
    const block = try arena.print("{s}\n```toml\n{s}```\n", .{ heading, keys });
    return std.mem.replaceOwned(u8, arena, content, line, block);
}

// specrail: verifies specs/cli/claim.spec.md § 1.6 Conflicting claims
test "a claim that a hold refuses names the holder and the expiry, and changes nothing" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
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
    const holds = [_]struct { keys: []const u8, says: []const u8 }{
        .{
            .keys = "assigned = \"agent-3\"\nassigned-until = 2026-11-17T05:00:00Z\n",
            .says = "agent-3 until 2026-11-17T05:00:00Z",
        },
        .{ .keys = "assigned = \"Dana\"\n", .says = "Dana, with no expiry" },
    };
    // Above the section claimed, on it, and below it.
    const places = [_][]const u8{ "# § 1 Login", "## § 1.1 Google", "### § 1.1.1 Work accounts" };
    for (places) |place| for (holds) |h| {
        try pushSpec(&s, try withBlock(arena, free, place, h.keys));
        // Only the remote has the hold: the working tree's copy has none.
        try s.write(fixture.path, free);
        const tip = try fixture.remoteTip(&remote);
        const o = try claimTwoHours(&s, "specs/a.spec.md § 1.1 Google");
        try testing.expectEqual(@as(u8, 1), o.code);
        const name = std.mem.trimStart(u8, place, "# ");
        const says = try arena.print("specrail: {s} is held by {s}\n", .{ name, h.says });
        try testing.expectEqualStrings(says, o.stderr);
        try testing.expectEqualStrings("", o.stdout);
        try testing.expectEqualStrings(tip, try fixture.remoteTip(&remote));
        try testing.expectEqualStrings(free, try s.read(fixture.path));
    };
}

// specrail: verifies specs/cli/claim.spec.md § 1.6 Conflicting claims
test "what the claimant holds itself, above or below a section, does not refuse its claim" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    try pushSpec(&s,
        \\# § 1 Login
        \\```toml
        \\assigned = "agent-7"
        \\```
        \\
        \\## § 1.1 Google
        \\
        \\### § 1.1.1 Work accounts
        \\```toml
        \\assigned       = "agent-7"
        \\assigned-until = 2026-11-17T05:00:00Z
        \\```
        \\
        \\It MUST accept work accounts.
        \\
    );
    const o = try claimTwoHours(&s, "specs/a.spec.md § 1.1 Google");
    try testing.expectEqualStrings("", o.stderr);
    try testing.expectEqual(@as(u8, 0), o.code);
}

// specrail: verifies specs/cli/claim.spec.md § 1.7 Renewal
test "claiming again renews the claim" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    try succeed(&s, &.{ "claim", google, "--for", "3h" });
    const renewed = try googleClaimed(s.arena_state.allocator(), "agent-7", "2026-11-17T03:00:00Z");
    try testing.expectEqualStrings(renewed, try fixture.remoteSpec(&remote));
}

const platforms_toml = fixture.platforms_toml;
const mobile_login = fixture.mobile_login;

/// Sets up the fixture with `mobile_login` on the remote's main.
fn setUpMobile(s: *Sandbox, remote: *Sandbox, content: []const u8) !void {
    try fixture.setUp(s, remote, platforms_toml);
    try pushSpec(s, content);
}

// specrail: verifies specs/cli/claim.spec.md § 1.13 Claims on a platform
test "a claim on a platform sets that platform's keys alone, and renews them" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try setUpMobile(&s, &remote, mobile_login);
    try succeed(&s, &.{ "claim", google, "--for", "2h", "--platform", "ios" });
    try sandbox.expectContains(try fixture.remoteSpec(&remote),
        \\## § 1.2 Google
        \\```toml
        \\assigned_ios       = "agent-7"
        \\assigned-until_ios = 2026-11-17T02:00:00Z
        \\```
        \\
    );
    // Not the section's own assigned and assigned-until, on every platform.
    const claimed = try fixture.remoteSpec(&remote);
    try testing.expect(std.mem.find(u8, claimed, "\nassigned ") == null);
    try testing.expect(std.mem.find(u8, claimed, "\nassigned-until ") == null);
    const subject = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main" });
    try testing.expectEqualStrings("specrail claim " ++ google ++ " --platform ios", subject);
    try succeed(&s, &.{ "claim", google, "--for", "3h", "--platform=ios" });
    const renewed = try fixture.remoteSpec(&remote);
    try sandbox.expectContains(renewed, "assigned-until_ios = 2026-11-17T03:00:00Z\n");
    try testing.expect(std.mem.find(u8, renewed, "02:00:00Z") == null);
}

// specrail: verifies specs/cli/claim.spec.md § 1.14 Platforms on the fetched tip
test "a claim on a platform needs a platform in the section's scope, as the fetched tip says" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try setUpMobile(&s, &remote, mobile_login);
    const base = try fixture.remoteTip(&remote);
    const cases = [_]struct { section: []const u8, platform: []const u8, why: []const u8 }{
        .{
            .section = google,
            .platform = "windows",
            .why = "claims it on windows, which specrail.toml does not declare",
        },
        .{ .section = google, .platform = "mobile", .why = "claims it on mobile, a group" },
        .{
            .section = password,
            .platform = "android",
            .why = "claims it on android, which is not in its scope",
        },
    };
    for (cases) |c| {
        const args = [_][]const u8{ "claim", c.section, "--for", "2h", "--platform", c.platform };
        const o = try runClaim(&s, &args, "agent-7");
        try testing.expectEqual(@as(u8, 1), o.code);
        try sandbox.expectContains(o.stderr, c.why);
    }
    try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
    // The working tree's specrail.toml declares no platforms, but the
    // fetched tip's does.
    try s.write("specrail.toml", config_toml);
    try succeed(&s, &.{ "claim", google, "--for", "2h", "--platform", "ios" });
}

// specrail: verifies specs/cli/claim.spec.md § 1.14 Platforms on the fetched tip
test "what the working tree says of platforms and scopes does not decide a claim on a platform" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    // On the remote's main, windows is not declared, mobile is a group, and
    // the section is for iOS alone.
    try s.write("specrail.toml",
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
    try pushSpec(&s, "# § 1 Login\n```toml\nplatforms = [\"ios\"]\n```\n\nIt MUST log in.\n");
    const tip = try fixture.remoteTip(&remote);
    // In the working tree, android, mobile and windows are platforms that the
    // section is for, and ios is not declared.
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\
        \\[[platforms]]
        \\name    = "android"
        \\include = ["android/**"]
        \\
        \\[[platforms]]
        \\name    = "mobile"
        \\include = ["mobile/**"]
        \\
        \\[[platforms]]
        \\name    = "windows"
        \\include = ["windows/**"]
        \\
    );
    try s.write("specs/a.spec.md", "# § 1 Login\n```toml\n" ++
        "platforms = [\"android\", \"mobile\", \"windows\"]\n```\n\nIt MUST log in.\n");
    const section = "specs/a.spec.md § 1 Login";
    const refused = [_]struct { platform: []const u8, why: []const u8 }{
        .{ .platform = "windows", .why = "on windows, which specrail.toml does not declare" },
        .{ .platform = "mobile", .why = "on mobile, a group" },
        .{ .platform = "android", .why = "on android, which is not in its scope" },
    };
    for (refused) |r| {
        const args = [_][]const u8{ "claim", section, "--for", "2h", "--platform", r.platform };
        const o = try runClaim(&s, &args, "agent-7");
        try testing.expectEqual(@as(u8, 1), o.code);
        try sandbox.expectContains(o.stderr, r.why);
        try testing.expectEqualStrings("", o.stdout);
        try testing.expectEqualStrings(tip, try fixture.remoteTip(&remote));
    }
    try succeed(&s, &.{ "claim", section, "--for", "2h", "--platform", "ios" });
    try sandbox.expectContains(try fixture.remoteSpec(&remote), "assigned_ios       = \"agent-7\"");
}

// specrail: verifies specs/cli/claim.spec.md § 1.15 Conflicts between platforms
test "a claim on one platform leaves the others free, but not the whole section" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const held = try std.mem.replaceOwned(u8, arena, mobile_login,
        \\excluded_android = "No passwords on Android"
        \\
    ,
        \\excluded_android = "No passwords on Android"
        \\assigned         = "Dana"
        \\
    );
    const both = try std.mem.replaceOwned(u8, arena, held, "## § 1.2 Google\n",
        \\## § 1.2 Google
        \\```toml
        \\assigned_android       = "agent-3"
        \\assigned-until_android = 2026-11-17T05:00:00Z
        \\```
        \\
    );
    try setUpMobile(&s, &remote, both);
    try succeed(&s, &.{ "claim", google, "--for", "2h", "--platform", "ios" });
    const holder = "§ 1.2 Google is held by agent-3 on android until 2026-11-17T05:00:00Z";
    const whole = try runClaim(&s, &.{ "claim", google, "--for", "2h" }, "agent-7");
    try testing.expectEqual(@as(u8, 1), whole.code);
    try sandbox.expectContains(whole.stderr, holder);
    const args = [_][]const u8{ "claim", google, "--for", "2h", "--platform", "android" };
    const android = try runClaim(&s, &args, "agent-7");
    try testing.expectEqual(@as(u8, 1), android.code);
    try sandbox.expectContains(android.stderr, holder);
    // A hold on the whole of a section below keeps a claim on any platform
    // off its parent.
    const section = "specs/a.spec.md § 1 Login";
    const login = [_][]const u8{ "claim", section, "--for", "2h", "--platform", "ios" };
    const above = try runClaim(&s, &login, "agent-7");
    try testing.expectEqual(@as(u8, 1), above.code);
    try sandbox.expectContains(above.stderr, "§ 1.1 Password is held by Dana, with no expiry");
}

// specrail: verifies specs/cli/claim.spec.md § 1.15 Conflicts between platforms
test "a hold above, on or below a section refuses claims on its platform, and whole claims" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, platforms_toml);
    const free =
        \\# § 1 Clients
        \\```toml
        \\platforms = ["ios", "android"]
        \\```
        \\
        \\## § 1.1 Login
        \\
        \\### § 1.1.1 Google
        \\
        \\#### § 1.1.1.1 Work accounts
        \\
        \\It MUST accept work accounts.
        \\
    ;
    const whole = [_][]const u8{ "claim", "specs/a.spec.md § 1.1.1 Google", "--for", "2h" };
    const on_ios = whole ++ [_][]const u8{ "--platform", "ios" };
    // Above the section claimed, on it, and below it.
    const places = [_][]const u8{
        "## § 1.1 Login",
        "### § 1.1.1 Google",
        "#### § 1.1.1.1 Work accounts",
    };
    const android = "assigned_android = \"agent-3\"\n" ++
        "assigned-until_android = 2026-11-17T05:00:00Z\n";
    const Hold = struct { keys: []const u8, says: []const u8, refuses_ios: bool };
    const holds = [_]Hold{
        .{
            .keys = "assigned = \"agent-3\"\nassigned-until = 2026-11-17T05:00:00Z\n",
            .says = "agent-3 until 2026-11-17T05:00:00Z",
            .refuses_ios = true,
        },
        .{
            .keys = "assigned_ios = \"agent-3\"\nassigned-until_ios = 2026-11-17T05:00:00Z\n",
            .says = "agent-3 on ios until 2026-11-17T05:00:00Z",
            .refuses_ios = true,
        },
        .{
            .keys = android,
            .says = "agent-3 on android until 2026-11-17T05:00:00Z",
            .refuses_ios = false,
        },
    };
    for (places) |place| for (holds) |h| {
        try pushSpec(&s, try withBlock(arena, free, place, h.keys));
        const tip = try fixture.remoteTip(&remote);
        const name = std.mem.trimStart(u8, place, "# ");
        const says = try arena.print("specrail: {s} is held by {s}\n", .{ name, h.says });
        const all = try runClaim(&s, &whole, "agent-7");
        try testing.expectEqual(@as(u8, 1), all.code);
        try testing.expectEqualStrings(says, all.stderr);
        if (h.refuses_ios) {
            const ios = try runClaim(&s, &on_ios, "agent-7");
            try testing.expectEqual(@as(u8, 1), ios.code);
            try testing.expectEqualStrings(says, ios.stderr);
        }
        try testing.expectEqualStrings(tip, try fixture.remoteTip(&remote));
    };
    // With holds in all three places, but on Android alone, a claim on iOS
    // is free.
    var content: []const u8 = free;
    for (places) |place| content = try withBlock(arena, content, place, android);
    try pushSpec(&s, content);
    const ios = try runClaim(&s, &on_ios, "agent-7");
    try testing.expectEqualStrings("", ios.stderr);
    try testing.expectEqual(@as(u8, 0), ios.code);
}

// specrail: verifies specs/cli/claim.spec.md § 2.4 Releasing a platform
test "release gives up one platform's claim, or every claim the assignee holds on the section" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try setUpMobile(&s, &remote, mobile_login);
    try succeed(&s, &.{ "claim", google, "--for", "2h", "--platform", "ios" });
    try succeed(&s, &.{ "claim", google, "--for", "2h", "--platform", "android" });
    // With --platform ios, only the claim on iOS goes, both of its keys.
    try succeed(&s, &.{ "release", google, "--platform", "ios" });
    const one = try fixture.remoteSpec(&remote);
    try testing.expect(std.mem.find(u8, one, "assigned_ios") == null);
    try testing.expect(std.mem.find(u8, one, "assigned-until_ios") == null);
    try sandbox.expectContains(one, "assigned_android       = \"agent-7\"");
    try sandbox.expectContains(one, "assigned-until_android = 2026-11-17T02:00:00Z");
    const subject = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main" });
    try testing.expectEqualStrings("specrail release " ++ google ++ " --platform ios", subject);
    // agent-7 holds the whole section and both platforms at once, and one
    // release without --platform gives up all three.
    try succeed(&s, &.{ "claim", google, "--for", "2h", "--platform", "ios" });
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    const all = try fixture.remoteSpec(&remote);
    try sandbox.expectContains(all, "assigned               = \"agent-7\"");
    try sandbox.expectContains(all, "assigned_ios           = \"agent-7\"");
    try sandbox.expectContains(all, "assigned_android       = \"agent-7\"");
    try succeed(&s, &.{ "release", google });
    try testing.expectEqualStrings(mobile_login, try fixture.remoteSpec(&remote));
    // Without --platform, a claim another assignee holds on a platform stays.
    try succeed(&s, &.{ "claim", google, "--for", "2h", "--platform", "android" });
    const ios = [_][]const u8{ "claim", google, "--for", "2h", "--platform", "ios" };
    try testing.expectEqual(@as(u8, 0), (try runClaim(&s, &ios, "agent-3")).code);
    try succeed(&s, &.{ "release", google });
    const theirs = try fixture.remoteSpec(&remote);
    try testing.expect(std.mem.find(u8, theirs, "assigned_android") == null);
    try sandbox.expectContains(theirs, "assigned_ios       = \"agent-3\"");
}

// specrail: verifies specs/cli/claim.spec.md § 2.2 Only the holder
test "release changes nothing for claims on platforms that others hold, nor without a claim" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try setUpMobile(&s, &remote, mobile_login);
    try succeed(&s, &.{ "claim", google, "--for", "2h", "--platform", "android" });
    const base = try fixture.remoteTip(&remote);
    // agent-7's claim on Android is the only claim on the section.
    const other = try runClaim(&s, &.{ "release", google, "--as", "agent-3" }, null);
    try testing.expectEqual(@as(u8, 1), other.code);
    try sandbox.expectContains(other.stderr, "held by agent-7 on android until " ++
        "2026-11-17T02:00:00Z, not by agent-3");
    try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
    // The section has no claim on iOS to give up.
    const none = try runClaim(&s, &.{ "release", google, "--platform", "ios" }, "agent-7");
    try testing.expectEqual(@as(u8, 0), none.code);
    try sandbox.expectContains(none.stderr, "has no claim on ios; nothing to release");
    try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
}

/// A pre-push hook that moves the remote's main before the push lands, as
/// another agent's push would; once, or every time.
fn racingHook(s: *Sandbox, once: []const u8) !void {
    const script = try s.arena_state.allocator().print(
        \\#!/bin/sh
        \\cat >/dev/null
        \\{s}
        \\git fetch -q origin main
        \\race=$(git commit-tree "FETCH_HEAD^{{tree}}" -p FETCH_HEAD -m race)
        \\git push -q --no-verify origin "$race:refs/heads/main"
        \\
    , .{once});
    try s.write(".git/hooks/pre-push", script);
    try s.makeExecutable(".git/hooks/pre-push");
}

// specrail: verifies specs/cli/claim.spec.md § 1.8 Lost races
test "a claim that loses a race tries again on the new tip, five times at most" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    try racingHook(&s, "[ -e .git/raced ] && exit 0; touch .git/raced");
    const o = try runClaim(&s, &.{ "claim", google, "--for", "2h" }, "agent-7");
    try testing.expectEqual(@as(u8, 0), o.code);
    const parent = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main^" });
    try testing.expectEqualStrings("race", parent);
    try racingHook(&s, "");
    const base = try fixture.remoteTip(&remote);
    const lost = try runClaim(&s, &.{ "claim", password, "--for", "2h" }, "agent-7");
    try testing.expectEqual(@as(u8, 1), lost.code);
    try sandbox.expectContains(lost.stderr, "gave up after 5 attempts");
    const subject = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main" });
    try testing.expectEqualStrings("race", subject);
    // The hook lands one race before each push, so five races are five pushes.
    const since = try s.arena_state.allocator().print("{s}..main", .{base});
    const races = try fixture.remoteGit(&remote, &.{ "rev-list", "--count", since });
    try testing.expectEqualStrings("5", races);
}

// specrail: verifies specs/cli/claim.spec.md § 1.8 Lost races
test "a claim that loses a race to a claim on the same section backs off on the new tip" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    // Another agent's claim on § 1.2 Google, on the remote's tip, not pushed yet.
    const theirs = try fixture.commitSpec(&s, try std.mem.replaceOwned(
        u8,
        arena,
        try fixture.remoteSpec(&remote),
        "## § 1.2 Google\n",
        "## § 1.2 Google\n```toml\nassigned       = \"agent-3\"\n" ++
            "assigned-until = 2026-11-17T05:00:00Z\n```\n",
    ));
    // A pre-push hook that lands it just before this claim's push.
    const hook = "#!/bin/sh\ncat >/dev/null\ngit push -q --no-verify origin {s}:refs/heads/main\n";
    try s.write(".git/hooks/pre-push", try arena.print(hook, .{theirs}));
    try s.makeExecutable(".git/hooks/pre-push");
    const o = try runClaim(&s, &.{ "claim", google, "--for", "2h" }, "agent-7");
    try testing.expectEqual(@as(u8, 1), o.code);
    const holder = "§ 1.2 Google is held by agent-3 until 2026-11-17T05:00:00Z";
    try sandbox.expectContains(o.stderr, holder);
    try testing.expectEqualStrings(theirs, try fixture.remoteTip(&remote));
}

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "on Windows, claim takes a path written with backslashes" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    const args = [_][]const u8{ "claim", "specs\\a.spec.md § 1.2 Google", "--for", "2h" };
    const o = try s.runIn("", &args, .{ .assignee = "agent-7", .backslash_paths = true });
    try testing.expectEqual(@as(u8, 0), o.code);
    const subject = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main" });
    try testing.expectEqualStrings("specrail claim " ++ google, subject);
}

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "on Windows, release takes a path with either separator, and commits it with slashes" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    for ([_][]const u8{ "specs\\a.spec.md § 1.2 Google", google }) |section| {
        try succeed(&s, &.{ "claim", google, "--for", "2h" });
        const args = [_][]const u8{ "release", section };
        const o = try s.runIn("", &args, .{ .assignee = "agent-7", .backslash_paths = true });
        try testing.expectEqual(@as(u8, 0), o.code);
        const subject = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main" });
        try testing.expectEqualStrings("specrail release specs/a.spec.md § 1.2 Google", subject);
    }
}

// specrail: verifies specs/cli/claim.spec.md § 1.9 Maximum duration
test "a claim may not last longer than claim_max_hours" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, "spec_root = \"specs\"\nclaim_max_hours = 4\n");
    const base = try fixture.remoteTip(&remote);
    const long = try runClaim(&s, &.{ "claim", google, "--for", "5h" }, "agent-7");
    try testing.expectEqual(@as(u8, 2), long.code);
    try sandbox.expectContains(long.stderr, "at most 4 hours");
    try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
    try succeed(&s, &.{ "claim", google, "--for", "4h" });
}

// specrail: verifies specs/cli/claim.spec.md § 1.11 Identity and signing
test "claim commits are authored and signed as git commit would" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    try s.git(&.{ "git", "config", "user.name", "Agent Seven" });
    try s.git(&.{ "git", "config", "user.email", "agent7@example.invalid" });
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    const author = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%an <%ae>", "main" });
    try testing.expectEqualStrings("Agent Seven <agent7@example.invalid>", author);
    const unsigned = try fixture.remoteGit(&remote, &.{ "cat-file", "commit", "main" });
    try testing.expect(std.mem.find(u8, unsigned, "gpgsig") == null);
    // A stand-in for gpg: it signs anything, so that the test needs no keys.
    try remote.write("fake-gpg",
        \\#!/bin/sh
        \\cat >/dev/null
        \\echo "[GNUPG:] SIG_CREATED D 1 8 00 1 ABCD" >&2
        \\printf -- '-----BEGIN PGP SIGNATURE-----\nfake\n-----END PGP SIGNATURE-----\n'
        \\
    );
    try remote.makeExecutable("fake-gpg");
    const gpg = try std.Io.Dir.path.join(s.arena_state.allocator(), &.{ remote.root, "fake-gpg" });
    try s.git(&.{ "git", "config", "gpg.program", gpg });
    try s.git(&.{ "git", "config", "user.signingkey", "ABCD" });
    try s.git(&.{ "git", "config", "commit.gpgsign", "true" });
    try succeed(&s, &.{ "claim", password, "--for", "2h" });
    const signed = try fixture.remoteGit(&remote, &.{ "cat-file", "commit", "main" });
    try sandbox.expectContains(signed, "gpgsig -----BEGIN PGP SIGNATURE-----");
}

// specrail: verifies specs/cli/claim.spec.md § 2.1 Release commit
test "release pushes a commit that removes only the claim, and a block it leaves empty" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    try succeed(&s, &.{ "claim", password, "--for", "2h" });
    // § 1.2 Google's block holds only the claim, and goes with it.
    const claimed = try fixture.remoteTip(&remote);
    try succeed(&s, &.{ "release", google });
    const parent = try fixture.remoteGit(&remote, &.{ "rev-parse", "main^" });
    try testing.expectEqualStrings(claimed, parent);
    const diff_args = [_][]const u8{ "diff-tree", "--no-commit-id", "-r", "--name-only", "main" };
    try testing.expectEqualStrings(fixture.path, try fixture.remoteGit(&remote, &diff_args));
    const subject = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main" });
    try testing.expectEqualStrings("specrail release " ++ google, subject);
    const google_free = try fixture.remoteSpec(&remote);
    try sandbox.expectContains(google_free, "## § 1.2 Google\n\nIt MUST accept Google.\n");
    // § 1.1 Password's block keeps its status, and nothing else changes.
    try succeed(&s, &.{ "release", password });
    try testing.expectEqualStrings(fixture.login, try fixture.remoteSpec(&remote));
}

// specrail: verifies specs/cli/claim.spec.md § 2.1 Release commit
test "a release is built on the fetched tip, tried again after a lost race, and signed" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try fixture.setUp(&s, &remote, config_toml);
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    const head = try s.gitOutput(&.{ "git", "rev-parse", "HEAD" });
    // Every push loses a race: the hook lands a commit of its own before each.
    try racingHook(&s, "");
    const base = try fixture.remoteTip(&remote);
    const lost = try runClaim(&s, &.{ "release", google }, "agent-7");
    try testing.expectEqual(@as(u8, 1), lost.code);
    try sandbox.expectContains(lost.stderr, "gave up after 5 attempts");
    const since = try arena.print("{s}..main", .{base});
    const races = try fixture.remoteGit(&remote, &.{ "rev-list", "--count", since });
    try testing.expectEqualStrings("5", races);
    // A stand-in for gpg: it signs anything, so that the test needs no keys.
    try remote.write("fake-gpg",
        \\#!/bin/sh
        \\cat >/dev/null
        \\echo "[GNUPG:] SIG_CREATED D 1 8 00 1 ABCD" >&2
        \\printf -- '-----BEGIN PGP SIGNATURE-----\nfake\n-----END PGP SIGNATURE-----\n'
        \\
    );
    try remote.makeExecutable("fake-gpg");
    const gpg = try std.Io.Dir.path.join(arena, &.{ remote.root, "fake-gpg" });
    try s.git(&.{ "git", "config", "gpg.program", gpg });
    try s.git(&.{ "git", "config", "user.signingkey", "ABCD" });
    try s.git(&.{ "git", "config", "commit.gpgsign", "true" });
    // Now only the first push loses a race.
    try racingHook(&s, "[ -e .git/raced ] && exit 0; touch .git/raced");
    try succeed(&s, &.{ "release", google });
    const parent = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main^" });
    try testing.expectEqualStrings("race", parent);
    const subject = try fixture.remoteGit(&remote, &.{ "log", "-1", "--format=%s", "main" });
    try testing.expectEqualStrings("specrail release " ++ google, subject);
    try testing.expectEqualStrings(fixture.login, try fixture.remoteSpec(&remote));
    const signed = try fixture.remoteGit(&remote, &.{ "cat-file", "commit", "main" });
    try sandbox.expectContains(signed, "gpgsig -----BEGIN PGP SIGNATURE-----");
    // This repository is as it was.
    try testing.expectEqualStrings(head, try s.gitOutput(&.{ "git", "rev-parse", "HEAD" }));
    try testing.expectEqualStrings("", try s.gitOutput(&.{ "git", "status", "--porcelain" }));
}

// specrail: verifies specs/cli/claim.spec.md § 2.3 Output
test "release prints the pushed commit to stdout, and each of its errors to stderr" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    const Case = struct {
        args: []const []const u8,
        claimant: ?[]const u8,
        code: u8,
        says: []const u8,
    };
    const cases = [_]Case{
        .{
            .args = &.{ "release", google },
            .claimant = null,
            .code = 2,
            .says = "give --as <name> or set SPECRAIL_ASSIGNEE",
        },
        .{
            .args = &.{ "release", "specs/a.spec.md § 1.2 Gogle" },
            .claimant = "agent-7",
            .code = 1,
            .says = "stale section § 1.2 Gogle",
        },
        .{
            .args = &.{ "release", "specs/a.spec.md § 7 Nope" },
            .claimant = "agent-7",
            .code = 1,
            .says = "dangling section",
        },
        .{
            .args = &.{ "release", google },
            .claimant = "agent-3",
            .code = 1,
            .says = "held by agent-7 until 2026-11-17T02:00:00Z, not by agent-3",
        },
    };
    for (cases) |c| {
        const o = try runClaim(&s, c.args, c.claimant);
        try testing.expectEqual(c.code, o.code);
        try sandbox.expectContains(o.stderr, c.says);
        try testing.expectEqualStrings("", o.stdout);
    }
    // A release that succeeds prints its commit to stdout, and nothing to
    // stderr.
    const ok = try runClaim(&s, &.{ "release", google }, "agent-7");
    try testing.expectEqual(@as(u8, 0), ok.code);
    const tip = try fixture.remoteTip(&remote);
    try testing.expectEqualStrings(try s.arena_state.allocator().print("{s}\n", .{tip}), ok.stdout);
    try testing.expectEqualStrings("", ok.stderr);
}

// specrail: verifies specs/cli/claim.spec.md § 2.2 Only the holder
test "only the holder releases a claim, and an unclaimed section needs no release" {
    var remote = try Sandbox.init();
    defer remote.deinit();
    var s = try Sandbox.init();
    defer s.deinit();
    try fixture.setUp(&s, &remote, config_toml);
    try succeed(&s, &.{ "claim", google, "--for", "2h" });
    const base = try fixture.remoteTip(&remote);
    const other = try runClaim(&s, &.{ "release", google, "--as", "agent-3" }, null);
    try testing.expectEqual(@as(u8, 1), other.code);
    const not_theirs = "held by agent-7 until 2026-11-17T02:00:00Z, not by agent-3";
    try sandbox.expectContains(other.stderr, not_theirs);
    try testing.expectEqualStrings("", other.stdout);
    const unclaimed = try runClaim(&s, &.{ "release", password }, "agent-7");
    try testing.expectEqual(@as(u8, 0), unclaimed.code);
    try testing.expectEqualStrings("", unclaimed.stdout);
    try sandbox.expectContains(unclaimed.stderr, "has no claim");
    try testing.expectEqualStrings(base, try fixture.remoteTip(&remote));
}
